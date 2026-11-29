#!/usr/bin/env bash
# Integration test: runs the real playbooks against the machine it runs on and
# builds a single-node Ceph cluster there. The OSD is a logical volume on a
# loop device. Only for throwaway CI runners (see lib.sh).
#
# Covered: base, ceph_prereqs and ceph_cluster roles, a second run that must
# change nothing, check mode, and the health gate.
# Also covered: the Kubernetes tenants (pools, quotas, target sizes, subvolume
# groups, users), one with RBD only, refusing to take CephFS away from a tenant,
# tearing one down: the confirmation (refused before any change), deleting it
# with its volumes, creating it again; and resizing quotas: growing, shrinking,
# refusing to shrink below the stored data or to exceed the capacity.
# Also covered: the exporters for the external monitoring (and no on-cluster
# stack), the firewall rule for it, zram (if the runner's kernel has it), and the
# disabled Ubuntu services.
# Upgrades are covered by upgrade.sh.
# Not covered: firmware, network (netplan), reboots, more than one node.
set -euo pipefail
# shellcheck source=tests/integration/lib.sh
source "$(dirname "$0")/lib.sh"

prepare_runner 1

playbooks=(playbooks/10-base.yml playbooks/30-ceph-prereqs.yml playbooks/40-ceph-cluster.yml)

group "First run: install and bootstrap"
playbook "${playbooks[@]}"
endgroup

group "Health gate"
playbook tests/integration/health.yml
endgroup

# What the processes got from their containers, not only what the spec says.
oom_score_adj() { # $1: process name
  local pid
  for pid in $(pgrep -x "$1"); do cat "/proc/$pid/oom_score_adj"; done | sort -u | paste -sd, -
}

# Bootstrap starts the first MGR without the spec's container arguments. cephadm
# redeploys it in the background once the standby has taken over; wait for that
# before the second run, so it doesn't fail over in the middle of it.
group "Wait for the MGRs to run with their container arguments"
for _ in $(seq 60); do
  [[ $(pgrep -xc ceph-mgr) -eq 2 && $(oom_score_adj ceph-mgr) == 500 ]] && break
  sleep 10
done
ceph orch ps --daemon-type mgr
[[ $(pgrep -xc ceph-mgr) -eq 2 ]] || { echo "::error::Expected 2 MGRs, found $(pgrep -xc ceph-mgr)."; exit 1; }
endgroup

group "Second run: must change nothing"
plain_playbook "${playbooks[@]}" | tee "$work/second-run.log"
endgroup
assert_unchanged "$work/second-run.log" "The second run"

# The tenant tasks read `ceph auth ls`, which holds every key of the cluster.
if grep -Eq "AQ[A-Za-z0-9+/]{38}==" "$work/second-run.log"; then
  echo "::error::A Ceph key appears in the playbook output."
  exit 1
fi

group "Check mode on the live cluster"
playbook --check --diff "${playbooks[@]}"
endgroup

group "Verify the cluster"
ceph status
ceph orch ls
ceph orch ps
[[ $(ceph osd stat --format json | jq .num_up_osds) -eq 1 ]] || { echo "::error::Expected 1 OSD up."; exit 1; }
ceph osd pool ls detail --format json \
  | jq -e '.[] | select(.pool_name == "rbd") | .application_metadata | has("rbd")' >/dev/null \
  || { echo "::error::Pool rbd is missing or not initialized."; exit 1; }
ceph fs ls --format json | jq -e '.[] | select(.name == "cephfs")' >/dev/null \
  || { echo "::error::File system cephfs is missing."; exit 1; }
ceph orch ls --format json | jq -e '[.[].service_name] | index("osd.nvme") and index("mds.cephfs")' >/dev/null \
  || { echo "::error::Expected services osd.nvme and mds.cephfs."; exit 1; }
endgroup

group "Verify monitoring: exporters on the cluster, the stack elsewhere"
services=$(ceph orch ls --format json | jq -r '[.[].service_name] | join(" ")')
for service in node-exporter ceph-exporter; do
  [[ " $services " == *" $service "* ]] || { echo "::error::Service $service is missing."; exit 1; }
done
for service in prometheus grafana alertmanager; do
  [[ " $services " != *" $service "* ]] || { echo "::error::$service runs on the cluster."; exit 1; }
done
ceph mgr module ls --format json | jq -e '.enabled_modules | index("prometheus")' >/dev/null \
  || { echo "::error::The MGR prometheus module is off."; exit 1; }
# The orchestrator starts the exporters a little after the spec is applied.
for port in 9100 9283 9926; do
  for _ in $(seq 30); do curl -fsS -o /dev/null "http://$CI_NODE_IP:$port/metrics" && break; sleep 10; done
  # Read completely before searching: `curl | grep -q` fails under pipefail, because
  # grep stops reading at the first match while curl is still writing.
  metrics=$(curl -fsS "http://$CI_NODE_IP:$port/metrics") \
    || { echo "::error::Port $port doesn't answer."; exit 1; }
  grep -q '^[a-z_]' <<<"$metrics" || { echo "::error::No metrics on port $port."; exit 1; }
done
sudo ufw status | grep -qE '^9100,9283,9926/tcp +ALLOW +192\.168\.20\.0/24' \
  || { echo "::error::The firewall doesn't let the monitoring network reach the metrics ports."; sudo ufw status; exit 1; }
endgroup

group "Verify the memory settings"
if ((${#runner_args[@]} == 0)); then
  swapon --show | grep -q '^/dev/zram0' || { echo "::error::zram swap is not active."; swapon --show; exit 1; }
  [[ $(sysctl -n vm.swappiness) == 180 ]] || { echo "::error::vm.swappiness is not 180."; exit 1; }
  zramctl
fi
for unit in snapd.service snapd.socket multipathd.service; do
  ! systemctl is-enabled --quiet "$unit" 2>/dev/null || { echo "::error::$unit is still enabled."; exit 1; }
done
[[ -f /etc/cloud/cloud-init.disabled ]] || { echo "::error::cloud-init is not disabled."; exit 1; }
for expected in ceph-mon=-800 ceph-osd=-500 ceph-mds=-300 ceph-mgr=500; do
  actual=$(oom_score_adj "${expected%=*}")
  [[ $actual == "${expected#*=}" ]] \
    || { echo "::error::${expected%=*} runs with oom_score_adj '$actual', expected ${expected#*=}."; exit 1; }
done
# The limits sit on the container's cgroup, which may be a parent of the process's.
cgroup_value() { # $1: pid, $2: file, e.g. memory.max; prints the first limit up the tree
  local dir
  dir=/sys/fs/cgroup$(sed -n 's/^0:://p' "/proc/$1/cgroup")
  while [[ $dir != /sys/fs/cgroup ]]; do
    if [[ -f $dir/$2 && $(cat "$dir/$2") != max ]]; then cat "$dir/$2"; return; fi
    dir=$(dirname "$dir")
  done
  echo max
}
for mgr_pid in $(pgrep -x ceph-mgr); do
  [[ $(cgroup_value "$mgr_pid" memory.max) == $((1536 * 1024 * 1024)) ]] \
    || { echo "::error::MGR $mgr_pid has no 1536 MiB memory limit ($(cgroup_value "$mgr_pid" memory.max))."; exit 1; }
  [[ $(cgroup_value "$mgr_pid" memory.swap.max) == $((512 * 1024 * 1024)) ]] \
    || { echo "::error::MGR $mgr_pid has no 512 MiB swap limit ($(cgroup_value "$mgr_pid" memory.swap.max))."; exit 1; }
done
endgroup

group "Verify the Kubernetes tenants"
for cluster in production test; do
  ceph osd pool ls detail --format json \
    | jq -e --arg p "k8s-$cluster-rbd" '.[] | select(.pool_name == $p) | (.application_metadata | has("rbd")) and .quota_max_bytes > 0' >/dev/null \
    || { echo "::error::Pool k8s-$cluster-rbd is missing, not initialized or has no quota."; exit 1; }
  ceph fs subvolumegroup info cephfs "k8s-$cluster" \
    | jq -e --arg p "k8s-$cluster-cephfs-data" '.data_pool == $p and (.bytes_quota | type) == "number"' >/dev/null \
    || { echo "::error::Subvolume group k8s-$cluster has the wrong pool or no quota."; exit 1; }
  for role in rbd-provisioner rbd-node cephfs-provisioner cephfs-node; do
    ceph auth get "client.k8s-$cluster-$role" --format json | jq -e '.[0].caps | length > 0' >/dev/null \
      || { echo "::error::User client.k8s-$cluster-$role is missing."; exit 1; }
  done
done
# The CephFS data pools have a quota too, 1.1 times the subvolume group's, and
# every pool has its quota as the target size.
ceph osd pool ls detail --format json \
  | jq -e '[.[] | select(.pool_name | test("^k8s-(production|test)-cephfs-data$"))]
           | length == 2 and all(.quota_max_bytes == 1181116006 and .options.target_size_bytes == 1073741824)' >/dev/null \
  || { echo "::error::The CephFS data pools have the wrong quota or target size."; ceph osd pool ls detail; exit 1; }
ceph osd pool ls detail --format json \
  | jq -e '[.[] | select(.pool_name | test("^k8s-.*-rbd$"))] | length == 3 and all(.options.target_size_bytes == 1073741824)' >/dev/null \
  || { echo "::error::The RBD pools of the tenants have the wrong target size."; ceph osd pool ls detail; exit 1; }
# core-services has RBD only.
ceph osd pool ls detail --format json \
  | jq -e '.[] | select(.pool_name == "k8s-core-services-rbd") | (.application_metadata | has("rbd")) and .quota_max_bytes == 1073741824' >/dev/null \
  || { echo "::error::Pool k8s-core-services-rbd is missing, not initialized or has the wrong quota."; exit 1; }
for role in rbd-provisioner rbd-node; do
  ceph auth get "client.k8s-core-services-$role" >/dev/null 2>&1 \
    || { echo "::error::User client.k8s-core-services-$role is missing."; exit 1; }
done
for role in cephfs-provisioner cephfs-node; do
  ! ceph auth get "client.k8s-core-services-$role" >/dev/null 2>&1 \
    || { echo "::error::The RBD-only tenant core-services has the CephFS user $role."; exit 1; }
done
! ceph osd pool ls --format json | jq -e 'index("k8s-core-services-cephfs-data")' >/dev/null \
  || { echo "::error::The RBD-only tenant core-services has a CephFS data pool."; exit 1; }
! ceph fs subvolumegroup ls cephfs --format json | jq -e '.[] | select(.name == "k8s-core-services")' >/dev/null \
  || { echo "::error::The RBD-only tenant core-services has a subvolume group."; exit 1; }
endgroup

# --- Tearing down a Kubernetes tenant -------------------------------------------

# The tenants as extra vars for ceph_k8s_clusters, each given as <name> (1 GiB for
# RBD and for CephFS, as in vars.yml), <name>:rbd (RBD only, 1 GiB) or
# <name>:<RBD GiB>:<CephFS GiB>.
tenants() {
  local list=() spec name rbd cephfs
  for spec in "$@"; do
    IFS=: read -r name rbd cephfs <<<"$spec"
    if [[ $rbd == rbd ]]; then
      list+=("{\"name\": \"$name\", \"rbd_quota_gib\": 1}")
    else
      list+=("{\"name\": \"$name\", \"rbd_quota_gib\": ${rbd:-1}, \"cephfs_quota_gib\": ${cephfs:-1}}")
    fi
  done
  local IFS=,
  echo "{\"ceph_k8s_clusters\": [${list[*]}]}"
}
converge() { plain_playbook playbooks/40-ceph-cluster.yml "$@"; }
expect_refusal() { # $1: part of the expected message, the rest: playbook arguments
  local reason=$1
  shift
  if converge "$@" | tee "$work/refused.log"; then
    echo "::error::The run should have been refused: $reason"
    exit 1
  fi
  log_contains "$work/refused.log" "$reason" || { echo "::error::Refused, but not because: $reason"; exit 1; }
}
user_exists() { ceph auth get "$1" >/dev/null 2>&1; }
pool_exists() { ceph osd pool ls --format json | jq -e --arg p "$1" 'index($p)' >/dev/null; }
test_users() { for role in rbd-provisioner rbd-node cephfs-provisioner cephfs-node; do echo "client.k8s-test-$role"; done; }

group "Tearing down a tenant: refused without confirmation"
# Volumes as ceph-csi would create them, and a user an admin made by hand.
rbd create k8s-test-rbd/csi-vol-1 --size 16M
ceph fs subvolume create cephfs csi-vol-2 --group_name k8s-test
ceph fs subvolume snapshot create cephfs csi-vol-2 snap-1 --group_name k8s-test
ceph auth add client.admin-backup mon 'allow r'
# The refusal comes before the first change: the config option below must not be set.
canary='{"ceph_config_extra": [
  {"who": "global", "option": "osd_pool_default_size", "value": "1"},
  {"who": "global", "option": "mon_allow_pool_size_one", "value": "true"},
  {"who": "global", "option": "mon_warn_on_pool_no_redundancy", "value": "false"},
  {"who": "mgr", "option": "mgr_standby_modules", "value": "false"},
  {"who": "mgr", "option": "mgr_stats_period", "value": "7"}]}'
expect_refusal "make delete-k8s-cluster NAME=test" -e "$(tenants production core-services:rbd)" -e "$canary"
[[ $(ceph config get mgr mgr_stats_period) != 7 ]] \
  || { echo "::error::The refused run changed the configuration before refusing."; exit 1; }
expect_refusal "named tset, which is no such tenant" -e "$(tenants production core-services:rbd)" -e ceph_k8s_confirm_delete=tset
# As a list, it can only come from a vars file.
expect_refusal "must not be set in the inventory" -e "$(tenants production core-services:rbd)" -e '{"ceph_k8s_confirm_delete": ["test"]}'
# Taking CephFS away from a tenant would leave its CephFS resources behind.
expect_refusal "have no cephfs_quota_gib in ceph_k8s_clusters, but CephFS resources" \
  -e "$(tenants production test:rbd core-services:rbd)" -e "$canary"
[[ $(ceph config get mgr mgr_stats_period) != 7 ]] \
  || { echo "::error::The run refused for CephFS changed the configuration before refusing."; exit 1; }
for user in $(test_users); do
  user_exists "$user" || { echo "::error::A refused run removed $user."; exit 1; }
done
pool_exists k8s-test-rbd || { echo "::error::A refused run deleted k8s-test-rbd."; exit 1; }
endgroup

group "Tearing down a tenant: the skip switch lets a repair run past the pending deletion"
converge -e "$(tenants production core-services:rbd)" -e ceph_k8s_skip_tenants=true | tee "$work/skipped.log"
grep -qF "ceph_k8s_skip_tenants is set" "$work/skipped.log" \
  || { echo "::error::The skip switch was not reported."; exit 1; }
for user in $(test_users); do
  user_exists "$user" || { echo "::error::The skipped run removed $user."; exit 1; }
done
for pool in k8s-test-rbd k8s-test-cephfs-data; do
  pool_exists "$pool" || { echo "::error::The skipped run deleted $pool."; exit 1; }
done
endgroup

group "Tearing down a tenant: deleted with its volumes once confirmed"
converge -e "$(tenants production core-services:rbd)" -e ceph_k8s_confirm_delete=test
for user in $(test_users); do
  ! user_exists "$user" || { echo "::error::$user was not removed."; exit 1; }
done
for pool in k8s-test-rbd k8s-test-cephfs-data; do
  ! pool_exists "$pool" || { echo "::error::$pool was not deleted."; exit 1; }
done
! ceph fs subvolumegroup ls cephfs --format json | jq -e '.[] | select(.name == "k8s-test")' >/dev/null \
  || { echo "::error::The subvolume group k8s-test was not deleted."; exit 1; }
[[ $(ceph config get mon mon_allow_pool_delete) == false ]] \
  || { echo "::error::mon_allow_pool_delete was not set back."; exit 1; }
for pool in k8s-production-rbd k8s-production-cephfs-data k8s-core-services-rbd; do
  pool_exists "$pool" || { echo "::error::Deleting test deleted $pool."; exit 1; }
done
for user in client.admin client.admin-backup client.k8s-production-rbd-node client.k8s-production-cephfs-node \
  client.k8s-core-services-rbd-node; do
  user_exists "$user" || { echo "::error::Deleting test removed $user."; exit 1; }
done
endgroup

group "Tearing down a tenant: the next run changes nothing"
converge -e "$(tenants production core-services:rbd)" | tee "$work/after-delete.log"
assert_unchanged "$work/after-delete.log" "The run after deleting a tenant"
endgroup

group "Tearing down a tenant: created again when added back"
converge -e "$(tenants production test core-services:rbd)"
for user in $(test_users); do
  user_exists "$user" || { echo "::error::$user was not created again."; exit 1; }
done
ceph fs subvolume ls cephfs --group_name k8s-test --format json | jq -e 'length == 0' >/dev/null \
  || { echo "::error::The new k8s-test is not empty."; exit 1; }
endgroup

# --- Resizing a Kubernetes tenant's quotas ----------------------------------------

gib=1073741824
pool_field() { # $1: pool, $2: jq expression on its entry in `ceph osd pool ls detail`
  ceph osd pool ls detail --format json | jq -r --arg p "$1" ".[] | select(.pool_name == \$p) | $2"
}
group_quota() { ceph fs subvolumegroup info cephfs "$1" | jq -r .bytes_quota; }
expect_quotas() { # $1: RBD quota, $2: CephFS quota, both in GiB, of tenant production
  local rbd=$(($1 * gib)) cephfs=$(($2 * gib)) cephfs_pool
  cephfs_pool=$(jq -n "$cephfs * 1.1 | round")
  [[ $(pool_field k8s-production-rbd .quota_max_bytes) == "$rbd" ]] \
    || { echo "::error::k8s-production-rbd has quota $(pool_field k8s-production-rbd .quota_max_bytes), expected $rbd."; exit 1; }
  [[ $(pool_field k8s-production-rbd .options.target_size_bytes) == "$rbd" ]] \
    || { echo "::error::k8s-production-rbd has the wrong target size."; exit 1; }
  [[ $(group_quota k8s-production) == "$cephfs" ]] \
    || { echo "::error::k8s-production has quota $(group_quota k8s-production), expected $cephfs."; exit 1; }
  [[ $(pool_field k8s-production-cephfs-data .quota_max_bytes) == "$cephfs_pool" ]] \
    || { echo "::error::k8s-production-cephfs-data has quota $(pool_field k8s-production-cephfs-data .quota_max_bytes), expected $cephfs_pool."; exit 1; }
  [[ $(pool_field k8s-production-cephfs-data .options.target_size_bytes) == "$cephfs" ]] \
    || { echo "::error::k8s-production-cephfs-data has the wrong target size."; exit 1; }
}

group "Resizing quotas: growing"
converge -e "$(tenants production:3:2 test core-services:rbd)"
expect_quotas 3 2
endgroup

group "Resizing quotas: refused below the stored data"
# 1 GiB in the RBD pool, as volumes of a Kubernetes cluster would hold.
rbd create k8s-production-rbd/csi-vol-fill --size 2G
rbd bench --io-type write --io-pattern seq --io-size 4M --io-total 1G k8s-production-rbd/csi-vol-fill >/dev/null
# The pool statistics follow a few seconds later.
for _ in $(seq 30); do
  stored=$(ceph df detail --format json | jq '.pools[] | select(.name == "k8s-production-rbd") | .stats.stored')
  ((stored >= gib)) && break
  sleep 5
done
((stored >= gib)) || { echo "::error::k8s-production-rbd shows only $stored bytes stored after writing 1 GiB."; exit 1; }
# 1 GiB is below 1 GiB stored plus the headroom of 10 %. Refused before the first change.
expect_refusal "production: pool k8s-production-rbd from 3.00 GiB to 1.00 GiB" \
  -e "$(tenants production:1:2 test core-services:rbd)" -e "$canary"
[[ $(ceph config get mgr mgr_stats_period) != 7 ]] \
  || { echo "::error::The run refused for its quota changed the configuration before refusing."; exit 1; }
expect_quotas 3 2
endgroup

group "Resizing quotas: shrinking above the stored data"
converge -e "$(tenants production:2:1 test core-services:rbd)"
expect_quotas 2 1
endgroup

group "Resizing quotas: refused beyond the capacity"
# 20 GiB of quotas on a 12 GiB OSD.
expect_refusal "The quotas in ceph_k8s_clusters add up to" -e "$(tenants production:20:1 test core-services:rbd)"
expect_quotas 2 1
endgroup

group "Resizing quotas: the next run changes nothing"
converge -e "$(tenants production:2:1 test core-services:rbd)" | tee "$work/after-resize.log"
assert_unchanged "$work/after-resize.log" "The run after resizing quotas"
endgroup

echo "Integration test passed."
