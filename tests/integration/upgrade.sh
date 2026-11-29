#!/usr/bin/env bash
# Upgrade test: installs a single-node cluster with an older Ceph release, writes
# data, then upgrades it with playbooks/upgrade-ceph.yml to the release pinned in
# the inventory, the same way `make upgrade` does. Only for throwaway CI runners
# (see lib.sh).
#
# The release to upgrade from:
#   FROM_VERSION                  if set (e.g. a manual run of the workflow)
#   the base branch's ceph_version  in a pull request that changes it
#   the previous patch release    otherwise (20.2.5: 20.2.4)
#
# Covered: the upgrade itself, every daemon on the new release, health, data and
# snapshots kept, require_osd_release, the Kubernetes tenants, converging the
# upgraded cluster (and again: must change nothing), and that a downgrade is
# refused before anything is installed.
# Not covered: the order across several nodes, firmware, network, reboots.
set -euo pipefail
# shellcheck source=tests/integration/lib.sh
source "$(dirname "$0")/lib.sh"

pinned() { sed -n "s/^ceph_version: \"\(.*\)\"$/\1/p"; }
target=$(pinned <inventory/group_vars/ceph/main.yml)
from=${FROM_VERSION:-}
if [[ -z $from && -n ${GITHUB_BASE_REF:-} ]]; then
  base=$(git show "origin/$GITHUB_BASE_REF:inventory/group_vars/ceph/main.yml" | pinned)
  [[ $base == "$target" ]] || from=$base
fi
if [[ -z $from ]]; then
  IFS=. read -r major minor patch <<<"$target"
  ((patch > 0)) || { echo "::error::$target has no previous patch release: set FROM_VERSION."; exit 1; }
  from="$major.$minor.$((patch - 1))"
fi
[[ $from != "$target" && $(printf '%s\n%s\n' "$from" "$target" | sort -V | tail -1) == "$target" ]] \
  || { echo "::error::Can only upgrade to a newer release: $from -> $target."; exit 1; }
echo "Upgrade test: Ceph $from -> $target"

prepare_runner 3
playbook_args=(-e @tests/integration/upgrade-vars.yml)

group "Pins of Ceph $from"
scripts/ceph-release-pins.sh "$from" | tee "$work/from-pins.yml"
endgroup
from_pins=(-e "@$work/from-pins.yml")
playbooks=(playbooks/10-base.yml playbooks/30-ceph-prereqs.yml playbooks/40-ceph-cluster.yml)

versions() { ceph versions --format json | jq -r '.overall | keys[]'; }
assert_all_on() { # $1: release
  local others
  others=$(versions | grep -vF "ceph version $1 " || true)
  [[ -z $others ]] || { echo "::error::Not every daemon runs $1: $others"; versions; exit 1; }
}

group "Install Ceph $from"
playbook "${from_pins[@]}" "${playbooks[@]}"
playbook "${from_pins[@]}" tests/integration/health.yml
assert_all_on "$from"
[[ $(ceph osd stat --format json | jq .num_up_osds) -eq 3 ]] || { echo "::error::Expected 3 OSDs up."; exit 1; }
ceph orch ps --daemon-type mgr
endgroup

# Data written before the upgrade must read back the same afterwards.
data=$PWD/$work/data
group "Write data on Ceph $from"
mkdir -p "$data"
head -c 64M /dev/urandom >"$data/before.bin"
sudo /usr/local/sbin/cephadm shell --mount "$data:/data" -- rbd import /data/before.bin rbd/upgrade-check
rbd snap create rbd/upgrade-check@before-upgrade
ceph fs subvolume create cephfs upgrade-check
endgroup

group "Upgrade to Ceph $target"
playbook playbooks/upgrade-ceph.yml
endgroup

group "Verify the upgraded cluster"
assert_all_on "$target"
# Since 20.2.4, Ceph warns about CephX keys with the old aes cipher. The upgrade
# rotates the daemon keys to aes256k, but the old cipher stays allowed for the
# client keys (admin, Kubernetes) until they're migrated by hand, see the README.
cipher_checks='"AUTH_INSECURE_KEYS_ALLOWED", "AUTH_INSECURE_KEYS_CREATABLE"'
playbook -e "{\"ceph_health_allowed_checks\": [\"MDS_INSUFFICIENT_STANDBY\", \"MON_DISK_LOW\", $cipher_checks]}" \
  tests/integration/health.yml
reported=$(ceph health detail --format json | jq -r '.checks | keys[]' | paste -sd, -)
[[ -z $reported ]] || echo "::warning::Health checks after the upgrade to $target: $reported"
ceph orch upgrade status
# The codename follows the commit hash: "ceph version 20.2.5 (<hash>) tentacle (stable - ...)".
release=$(versions | sed -n 's/^ceph version [^ ]* ([^)]*) \([a-z]*\) .*/\1/p' | sort -u)
[[ -n $release ]] || { echo "::error::Can't read the release name from: $(versions)"; exit 1; }
[[ $(ceph osd dump --format json | jq -r .require_osd_release) == "$release" ]] \
  || { echo "::error::require_osd_release is not $release."; ceph osd dump | grep require; exit 1; }
sudo /usr/local/sbin/cephadm shell --mount "$data:/data" -- rbd export rbd/upgrade-check /data/after.bin
sudo cmp "$data/before.bin" "$data/after.bin" || { echo "::error::The RBD image changed during the upgrade."; exit 1; }
rbd snap ls rbd/upgrade-check --format json | jq -e '.[] | select(.name == "before-upgrade")' >/dev/null \
  || { echo "::error::The snapshot is gone."; exit 1; }
ceph fs subvolume info cephfs upgrade-check >/dev/null || { echo "::error::The CephFS subvolume is gone."; exit 1; }
for user in client.k8s-production-rbd-node client.k8s-test-cephfs-node; do
  ceph auth get "$user" >/dev/null || { echo "::error::$user is gone."; exit 1; }
done
endgroup

group "Converge the upgraded cluster"
plain_playbook "${playbooks[@]}" | tee "$work/after-upgrade.log"
if ! grep -Eq "^$node +: ok=[0-9]+ +changed=0 " "$work/after-upgrade.log"; then
  echo "::warning::The first run after the upgrade changed something (see above): defaults of Ceph $target may differ from the code."
fi
plain_playbook "${playbooks[@]}" | tee "$work/after-upgrade-2.log"
endgroup
assert_unchanged "$work/after-upgrade-2.log" "Converging the upgraded cluster"

group "A downgrade to Ceph $from is refused before anything is installed"
cephadm_before=$(sha256sum /usr/local/sbin/cephadm)
if plain_playbook "${from_pins[@]}" playbooks/upgrade-ceph.yml | tee "$work/downgrade.log"; then
  echo "::error::The downgrade to $from was not refused."
  exit 1
fi
tr -s ' \n' '  ' <"$work/downgrade.log" | grep -qF "be downgraded. Set ceph_version" \
  || { echo "::error::The downgrade failed, but not because it was refused."; exit 1; }
[[ $(sha256sum /usr/local/sbin/cephadm) == "$cephadm_before" ]] \
  || { echo "::error::The refused downgrade replaced cephadm."; exit 1; }
assert_all_on "$target"
endgroup

echo "Upgrade test passed: Ceph $from -> $target."
