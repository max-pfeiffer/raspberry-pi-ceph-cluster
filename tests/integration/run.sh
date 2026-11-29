#!/usr/bin/env bash
# Integration test: runs the real playbooks against the machine it runs on and
# builds a single-node Ceph cluster there. The OSD is a logical volume on a
# loop device.
#
# Only for throwaway CI runners: it renames the host, enables the firewall,
# installs packages and bootstraps Ceph. Refuses to run unless CI=true.
#
# Covered: base, ceph_prereqs and ceph_cluster roles, a second run that must
# change nothing, check mode, and the health gate.
# Also covered: the Kubernetes tenants (pools, quotas, subvolume groups, users),
# and tearing one down: the confirmation (refused before any change), deleting it
# with its volumes, creating it again.
# Not covered: firmware, network (netplan), reboots, upgrades, more than one node.
set -euo pipefail

[[ ${CI:-} == true ]] || { echo "Refusing to run outside CI (it reconfigures this machine)." >&2; exit 1; }
cd "$(dirname "$0")/../.."

work=build/integration
node=ceph1
osd_vg=ci-osd

group() { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }
playbook() {
  uv run --no-sync ansible-playbook -i "$work/inventory/hosts.yml" -e @tests/integration/vars.yml "$@"
}
ceph() { sudo /usr/local/sbin/cephadm shell -- ceph "$@"; }
rbd() { sudo /usr/local/sbin/cephadm shell -- rbd "$@"; }

CI_NODE_IP=$(ip -4 route get 1.1.1.1 | awk '{ for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1) }')
export CI_NODE_IP
export ANSIBLE_FORCE_COLOR=true

group "Prepare the runner (node IP $CI_NODE_IP)"
sudo apt-get update -qq
sudo apt-get install -y -qq lvm2 openssh-server
# The base role sets the hostname; sudo must be able to resolve it right away.
echo "$CI_NODE_IP $node.internal $node" | sudo tee -a /etc/hosts
# cephadm manages the node over SSH as root, with its own key.
echo "PermitRootLogin prohibit-password" | sudo tee /etc/ssh/sshd_config.d/00-integration.conf
sudo systemctl restart ssh
# The OSD "disk".
sudo truncate -s 12G /var/tmp/ci-osd.img
loop=$(sudo losetup --find --show /var/tmp/ci-osd.img)
sudo pvcreate "$loop"
sudo vgcreate "$osd_vg" "$loop"
sudo lvcreate --extents 100%FREE --name data "$osd_vg"
# The real group_vars with the test's own hosts.
rm -rf "$work"
mkdir -p "$work"
cp -R inventory "$work/inventory"
rm -rf "$work/inventory/host_vars" "$work/inventory/group_vars/all/vault.yml"
cp tests/integration/hosts.yml "$work/inventory/hosts.yml"
endgroup

playbooks=(playbooks/10-base.yml playbooks/30-ceph-prereqs.yml playbooks/40-ceph-cluster.yml)

group "First run: install and bootstrap"
playbook "${playbooks[@]}"
endgroup

group "Health gate"
playbook tests/integration/health.yml
endgroup

group "Second run: must change nothing"
# Without colors, so the recap line can be matched.
ANSIBLE_FORCE_COLOR=false ANSIBLE_NOCOLOR=true playbook "${playbooks[@]}" | tee "$work/second-run.log"
endgroup
assert_unchanged() {
  if ! grep -Eq "^$node +: ok=[0-9]+ +changed=0 +unreachable=0 +failed=0 " "$1"; then
    echo "::error::$2 was not idempotent (see the changed tasks above)."
    exit 1
  fi
}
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
endgroup

# --- Tearing down a Kubernetes tenant -------------------------------------------

tenants() { # The inventory's tenants, limited to the names given.
  local list=() name
  for name in "$@"; do list+=("{\"name\": \"$name\", \"rbd_quota_gib\": 200, \"cephfs_quota_gib\": 100}"); done
  local IFS=,
  echo "{\"ceph_k8s_clusters\": [${list[*]}]}"
}
plain_playbook() { ANSIBLE_FORCE_COLOR=false ANSIBLE_NOCOLOR=true playbook playbooks/40-ceph-cluster.yml "$@"; }
expect_refusal() { # $1: part of the expected message, the rest: playbook arguments
  local reason=$1
  shift
  if plain_playbook "$@" | tee "$work/refused.log"; then
    echo "::error::The run should have been refused: $reason"
    exit 1
  fi
  # The output wraps long messages.
  tr -s ' \n' '  ' <"$work/refused.log" | grep -qF "$reason" \
    || { echo "::error::Refused, but not because: $reason"; exit 1; }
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
  {"who": "mgr", "option": "mgr_stats_period", "value": "7"}]}'
expect_refusal "make delete-k8s-cluster NAME=test" -e "$(tenants production)" -e "$canary"
[[ $(ceph config get mgr mgr_stats_period) != 7 ]] \
  || { echo "::error::The refused run changed the configuration before refusing."; exit 1; }
expect_refusal "named tset, which is no such tenant" -e "$(tenants production)" -e ceph_k8s_confirm_delete=tset
# As a list, it can only come from a vars file.
expect_refusal "must not be set in the inventory" -e "$(tenants production)" -e '{"ceph_k8s_confirm_delete": ["test"]}'
for user in $(test_users); do
  user_exists "$user" || { echo "::error::A refused run removed $user."; exit 1; }
done
pool_exists k8s-test-rbd || { echo "::error::A refused run deleted k8s-test-rbd."; exit 1; }
endgroup

group "Tearing down a tenant: the skip switch lets a repair run past the pending deletion"
plain_playbook -e "$(tenants production)" -e ceph_k8s_skip_tenants=true | tee "$work/skipped.log"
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
plain_playbook -e "$(tenants production)" -e ceph_k8s_confirm_delete=test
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
for pool in k8s-production-rbd k8s-production-cephfs-data; do
  pool_exists "$pool" || { echo "::error::Deleting test deleted $pool."; exit 1; }
done
for user in client.admin client.admin-backup client.k8s-production-rbd-node client.k8s-production-cephfs-node; do
  user_exists "$user" || { echo "::error::Deleting test removed $user."; exit 1; }
done
endgroup

group "Tearing down a tenant: the next run changes nothing"
plain_playbook -e "$(tenants production)" | tee "$work/after-delete.log"
assert_unchanged "$work/after-delete.log" "The run after deleting a tenant"
endgroup

group "Tearing down a tenant: created again when added back"
plain_playbook -e "$(tenants production test)"
for user in $(test_users); do
  user_exists "$user" || { echo "::error::$user was not created again."; exit 1; }
done
ceph fs subvolume ls cephfs --group_name k8s-test --format json | jq -e 'length == 0' >/dev/null \
  || { echo "::error::The new k8s-test is not empty."; exit 1; }
endgroup

echo "Integration test passed."
