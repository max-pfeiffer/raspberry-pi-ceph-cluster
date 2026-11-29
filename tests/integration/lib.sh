#!/usr/bin/env bash
# Shared by the integration tests (run.sh, upgrade.sh): preparing the runner and
# helpers. Sourced, not run.
#
# Only for throwaway CI runners: the tests rename the host, enable the firewall,
# install packages and bootstrap Ceph. Refuses to run unless CI=true.

[[ ${CI:-} == true ]] || { echo "Refusing to run outside CI (it reconfigures this machine)." >&2; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1

work=build/integration
node=ceph1
osd_vg=ci-osd
# Extra arguments for every playbook run, e.g. -e @tests/integration/upgrade-vars.yml.
playbook_args=()

group() { echo "::group::$*"; }
endgroup() { echo "::endgroup::"; }
# The base role refuses zram without kernel support; GitHub's runner kernels may
# not have the module.
runner_args=()
if ! modinfo zram >/dev/null 2>&1; then
  echo "::notice::This runner's kernel has no zram module: zram is not tested."
  runner_args=(-e base_zram_enabled=false)
fi
playbook() {
  uv run --no-sync ansible-playbook -i "$work/inventory/hosts.yml" -e @tests/integration/vars.yml \
    "${runner_args[@]}" "${playbook_args[@]}" "$@"
}
# Without colors, so the recap line can be matched.
plain_playbook() { ANSIBLE_FORCE_COLOR=false ANSIBLE_NOCOLOR=true playbook "$@"; }
ceph() { sudo /usr/local/sbin/cephadm shell -- ceph "$@"; }
rbd() { sudo /usr/local/sbin/cephadm shell -- rbd "$@"; }

# Whether a playbook log contains a message. Long messages wrap in the output, so
# whitespace is collapsed first. Not with `| grep -q`: grep stops reading at the
# first match, and under pipefail the writer then fails.
log_contains() { # $1: log file, $2: text
  local text
  text=$(tr -s ' \n' '  ' <"$1")
  [[ $text == *"$2"* ]]
}

assert_unchanged() { # $1: log of a playbook run, $2: what to call it in the error
  if ! grep -Eq "^$node +: ok=[0-9]+ +changed=0 +unreachable=0 +failed=0 " "$1"; then
    echo "::error::$2 was not idempotent (see the changed tasks above)."
    exit 1
  fi
}

CI_NODE_IP=$(ip -4 route get 1.1.1.1 | awk '{ for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1) }')
export CI_NODE_IP
export ANSIBLE_FORCE_COLOR=true

# Installs what the playbooks expect on a node, creates OSD "disks" as logical
# volumes data0, data1, ... on a loop device, and copies the real group_vars with
# the test's own hosts to $work/inventory.
prepare_runner() { # $1: number of OSD volumes
  local osds=$1 loop i
  group "Prepare the runner (node IP $CI_NODE_IP, $osds OSD volumes)"
  sudo apt-get update -qq
  sudo apt-get install -y -qq lvm2 openssh-server
  # The base role sets the hostname; sudo must be able to resolve it right away.
  echo "$CI_NODE_IP $node.internal $node" | sudo tee -a /etc/hosts
  # cephadm manages the node over SSH as root, with its own key.
  echo "PermitRootLogin prohibit-password" | sudo tee /etc/ssh/sshd_config.d/00-integration.conf
  sudo systemctl restart ssh
  # Sparse: only what the OSDs write takes up space on the runner.
  sudo truncate -s 12G /var/tmp/ci-osd.img
  loop=$(sudo losetup --find --show /var/tmp/ci-osd.img)
  sudo pvcreate "$loop"
  sudo vgcreate "$osd_vg" "$loop"
  for ((i = 0; i < osds; i++)); do
    sudo lvcreate --yes --extents "$((100 / osds))%VG" --name "data$i" "$osd_vg"
  done
  rm -rf "$work"
  mkdir -p "$work"
  cp -R inventory "$work/inventory"
  rm -rf "$work/inventory/host_vars" "$work/inventory/group_vars/all/vault.yml"
  cp tests/integration/hosts.yml "$work/inventory/hosts.yml"
  endgroup
}
