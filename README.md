# raspberry-pi-ceph-cluster

A three-node [Ceph](https://ceph.io) cluster on Raspberry Pi 5, set up entirely as code:
cloud-init for first boot, Ansible for host configuration, and
[cephadm](https://docs.ceph.com/en/latest/cephadm/) service specs for the cluster
layout. Provides **RBD** (block devices) and **CephFS** (shared file system).

## Hardware
Three Raspberry Pi 5 with:
* 8GB Ram
* [Waveshare PCIe To 2-Ch M.2 Adapter Type B](https://www.waveshare.com/pcie-to-2-ch-m.2-hat-plus-b.htm)
* [Transcend 110S NVMe SSD](https://www.transcend-info.com/product/internal-ssd/mte110s-112s)
* [Kingston NV3 NVMe SSD 1000GB](https://www.kingston.com/en/ssd/nv3-nvme-pcie-ssd)
* [UGREEN 2.5G USB LAN Adapter Ethernet Adapter USB to RJ45 Network Adapter](https://www.amazon.de/dp/B0CWV2Q6HJ)

Also needed: the official 27 W USB-C power supply and the Active Cooler for each Pi,
plus a switch with 2.5 GbE ports.

| Component            | Role                                                           |
|----------------------|----------------------------------------------------------------|
| Transcend 110S       | Boot / OS disk (Ubuntu Server LTS)                             |
| Kingston NV3 1 TB    | Ceph OSD (BlueStore, data + DB + WAL on the same disk)         |
| UGREEN 2.5 GbE USB   | The only network: Ceph clients, MON, replication, SSH, updates |
| Onboard 1 GbE `eth0` | Not used (left unconfigured)                                   |

## Ceph nodes
IP and hostnames for nodes:
* ceph1.internal, IP 192.168.30.10
* ceph2.internal, IP 192.168.30.11
* ceph3.internal, IP 192.168.30.12

Gateway: 192.168.30.1
DNS: 192.168.30.1

All addresses are on the 2.5 GbE adapter. Ceph uses one network for everything; there's
no separate cluster (replication) network.

## Cluster design

* 3 MONs (one per node, quorum survives one node failure), 2 MGRs (active/standby)
* 3 OSDs, one per node, CRUSH failure domain `host`
* Replicated pools with `size=3`, `min_size=2`. There are too few hosts for erasure coding.
* Capacity: about 2.7 TiB raw (3 × 1 TB), about 0.9 TiB usable; plan for about 780 GiB because of the 85 % nearfull limit
* CephFS `cephfs` with 2 MDS (active + standby) on `ceph2` and `ceph3`, and an RBD pool `rbd`
* Kubernetes clusters `production`, `test` and `core-services` are tenants: each has its
  own RBD pool and (except `core-services`, which uses only RBD) CephFS data pool with
  subvolume group, a quota on each, and its own Ceph users that can only reach these.
  Their keys exist only in Ceph and are never stored in a repo: copy them into your own
  secret store (see "Kubernetes clusters")
* Monitoring (Prometheus, Grafana, Alertmanager) runs on a Kubernetes cluster, not on the
  Pis. The nodes run only the exporters: node-exporter, ceph-exporter and the MGR's
  prometheus module (see "Monitoring")
* Memory budget per 8 GB node: OSD 2.5 GiB, MON 1 GiB, MDS cache 1 GiB (see
  `ceph_config` in `roles/ceph_cluster/defaults/main.yml`), with the MDS daemons only on
  `ceph2` and `ceph3`. Compressed swap in RAM (zram) holds rarely used pages, and the
  Ubuntu services a Ceph node doesn't need are off.
* All three nodes have the `_admin` label, so `ceph` commands work on any node. If `ceph1`
  is down (or was re-flashed and is empty), playbooks automatically use another node
  that runs the cluster for cluster-wide commands.

## Repository layout

```
ansible.cfg, Makefile           Entry points (`make help`)
inventory/
  hosts.yml                     Nodes, IPs, preferred admin/bootstrap node
  group_vars/all/main.yml       Networks, firewall, admin user, timezone
  group_vars/all/vault.yml      Secrets, encrypted with ansible-vault (you create it, git-ignored)
  group_vars/ceph/main.yml      Ceph version + checksums, OSD disk models, placement labels,
                                Kubernetes clusters and their quotas
  host_vars/cephN.yml           Per node labels (ceph1: monitoring, ceph2/3: mds)
playbooks/
  render-cloud-init.yml         Renders first-boot files into build/cloud-init/<host>/
  render-specs.yml              Renders the cephadm service specs into build/specs/ for review
  site.yml                      Runs 00 → 40 in order
  select-admin.yml              Checks all nodes for an existing cluster, picks the node for cluster-wide commands
  00-firmware.yml               EEPROM boot order, optional config.txt lines (one node at a time, reboots health-gated)
  10-base.yml                   Hostname, /etc/hosts, chrony, packages, firewall, unattended-upgrades
  20-network.yml                Netplan for the 2.5 GbE adapter (one node at a time, changes health-gated)
  30-ceph-prereqs.yml           Podman, pinned cephadm, image pre-pull, optional OSD disk wipe
  40-ceph-cluster.yml           Bootstrap, add hosts, config, services, pools, CephFS, Kubernetes tenants
  upgrade-ceph.yml              Rolling Ceph upgrade to `ceph_version`
  rolling-reboot.yml            Reboot nodes one by one, waiting for health
roles/                          rpi_firmware, base, network, ceph_prereqs, ceph_cluster,
                                ceph_maintenance (health gating, rolling reboots)
roles/ceph_cluster/templates/   cephadm service specs (cluster.yml, cephfs.yml)
scripts/flash-os-disk.sh        Writes Ubuntu + cloud-init onto the OS disk
scripts/copy-cloud-init.sh      Copies cloud-init onto a disk flashed on macOS (`make cloud-init-copy`)
scripts/ceph-release-pins.sh    Prints the version pins for a Ceph release
scripts/check-vault-encrypted.sh  Fails on a plain-text vault.yml (pre-commit, `make lint`)
monitoring/prometheus-rules.yml  Memory alert rules for the external Prometheus
tests/                          Template rendering for `make test`, CI integration and upgrade tests
```

Principles:

* **Git is the source of truth.** Every change is made in the repo and applied with
  `make site`. Don't use `ceph config set` by hand for anything that should persist.
  Removals are manual: something that is just deleted from the repo stays on the
  cluster (see "Remove something" under Day-2 operations).
* **Idempotent.** Running `make site` again changes nothing on a converged cluster.
* **Declarative Ceph.** Daemons and OSDs are described in cephadm service specs and
  the orchestrator converges to them.
* **Pinned versions.** The Ceph release is pinned in `inventory/group_vars/ceph/main.yml`,
  with the cephadm checksum and the container image digest. Ansible, the linters,
  collections and CI actions are pinned to exact versions; Dependabot proposes updates.
* **Safe to rerun on a live cluster.** Playbooks that can disrupt a node (firmware,
  network, reboots) change one node at a time. Before a node is rebooted or its network
  is reconfigured they wait for a healthy cluster, and wait again for recovery before
  moving to the next node. A node without pending changes is not gated, so `make site`
  also works on a degraded cluster. A cluster is only bootstrapped when no node runs
  Ceph daemons, so an empty (re-flashed) node never starts a second cluster. This needs
  at least one node that still runs the cluster: if all nodes are re-flashed, the old
  cluster is gone and a new one is bootstrapped (see step 9 for its OSD disks).
* **Secrets encrypted and local.** They're kept in `vault.yml` with ansible-vault. The
  file is git-ignored, so not even its ciphertext is published; should it be committed
  anyway, pre-commit and `make lint` refuse a plain-text `vault.yml`. Rendered cloud-init
  files and specs are written to `build/`, which is git-ignored.

## Setup

### 1. Prepare your workstation

Requires [uv](https://docs.astral.sh/uv/getting-started/installation/), GNU Make (the
macOS default 3.81 works) and an SSH key (`~/.ssh/id_ed25519.pub` by default, see
`admin_ssh_public_keys` in `inventory/group_vars/all/main.yml`).

```shell
make deps     # Python (from .python-version), locked packages into .venv, collections into ./collections
make hooks    # optional: lint on each commit with pre-commit
```

You don't need to run `make deps` yourself: every target installs whatever is missing
or outdated first, and is a no-op when nothing changed. There's no virtualenv to
activate. For ad-hoc commands, prefix them with `uv run`, e.g. `uv run ansible-vault view …`.

The Python toolchain is defined in `pyproject.toml`. `uv.lock` pins every package,
including transitive dependencies, with hashes. Ansible collections are pinned in
`requirements.yml` and installed into the git-ignored `./collections`, so they're
isolated from `~/.ansible`. To update:

```shell
uv lock --upgrade                 # or: uv lock --upgrade-package ansible-lint
make lint                         # re-syncs automatically because uv.lock changed
```

Dependabot proposes these updates monthly.

### 2. Create the secrets

```shell
cp inventory/group_vars/all/vault.yml.example inventory/group_vars/all/vault.yml
uv run ansible-vault encrypt inventory/group_vars/all/vault.yml   # choose the vault password
uv run ansible-vault edit inventory/group_vars/all/vault.yml      # set the dashboard password (≥ 12 chars)
```

The file is encrypted before it holds a real secret and only ever edited with
`ansible-vault edit`, so no secret is written to disk in plain text.

Generate the vault password (e.g. 24+ random characters from a password manager) and
store it there: it's the only protection of the file, and without it `vault.yml` can't
be read. To avoid typing it each time, put it in `.vault-pass` (git-ignored) and run
`chmod 600 .vault-pass`. The Makefile picks it up automatically.

`vault.yml` is git-ignored. Don't commit it to a public repo: ansible-vault derives its
key with a fast KDF, so published ciphertext can be brute-forced offline, and it can't
be taken back once it's pushed. Back it up with the vault password in your password
manager. If you want it versioned, do that in a private repo (`git add -f`); pre-commit
and `make lint` then check that it's encrypted.

`vault_ceph_grafana_password` is optional and only used with `ceph_monitoring_enabled: true`.
If set, that Grafana gets an admin user when it's first deployed; otherwise it's read-only.

### 3. Review the inventory

Check `inventory/hosts.yml` and `inventory/group_vars/`, in particular `public_network`,
`firewall_allowed_networks`, `ceph_version` and `ceph_osd_services`.

**Workstation access:** the firewall only lets the networks in `firewall_allowed_networks`
(`inventory/group_vars/all/main.yml`) reach the dashboard, Grafana and the other Ceph
ports; SSH is open to all. If your workstation isn't on `public_network`, add its network
to the list, e.g. `192.168.1.0/24`. The list replaces the role default, so keep
`"{{ public_network }}"` in it, or the nodes can't reach each other. Networks of Ceph
clients such as Kubernetes nodes go into `firewall_ceph_client_networks` instead: they
only reach the Ceph ports (3300, 6789, 6800-7300), not the dashboard or monitoring. The
network of the external Prometheus goes into `firewall_monitoring_networks`: it only
reaches the metrics ports (9100, 9283, 9926).

**OSD disks from other vendors:** each entry in `ceph_osd_services` becomes one cephadm
OSD service that picks up empty disks whose model contains its `model` string
(case-sensitive). The nodes can use different SSDs: add one entry per model, e.g.
Kingston on ceph1 and ceph2, Samsung on ceph3. Every node must have exactly one
matching disk, which `make ceph-prereqs` checks. Keep the `service_id` of entries that
already have OSDs; renaming one creates a new service, and the old one has to be removed
by hand.

### 4. Assemble the hardware

1. Mount the HAT and both SSDs, attach the Active Cooler, plug the 2.5 GbE adapter into a
   **blue USB 3** port. Put the Transcend (OS disk) in the HAT's **NVME1** slot: the
   bootloader tries NVME1 first, and Waveshare recommends it for the boot disk.
2. Connect the 2.5 GbE adapter to the 2.5 GbE switch on the 192.168.30.0/24 network.
   The onboard `eth0` port stays unused once Ubuntu is installed.

### 5. Configure the bootloader (one time per Pi)

The Pi must be able to boot from NVMe behind the HAT's PCIe switch. This is the one step
that can't be automated, because no OS is installed yet.

1. Flash **Raspberry Pi OS Lite (64-bit)** onto an SD card and boot the Pi from it.
2. Update the bootloader and set the boot order:

   ```shell
   sudo rpi-eeprom-update -a
   sudo reboot
   sudo rpi-eeprom-config --edit
   ```

   Set or add:

   ```
   BOOT_ORDER=0xf461
   ```

   `0xf461` is read right to left: SD first, then NVMe, then USB. Without an SD card
   the Pi boots from NVMe. To recover a node, insert a Pi OS SD card and power on;
   don't leave a card in otherwise. `PCIE_PROBE=1` isn't needed: the updated bootloader
   finds the NVMe behind the HAT without it. After you save, run `sudo reboot` to apply
   the change.
3. Check that both SSDs are visible: `lsblk -d -o NAME,MODEL,SIZE`. Note the model string
   of the OSD drive (the Kingston). It must be listed in `ceph_osd_services`.

From now on, `playbooks/00-firmware.yml` enforces these settings, so any drift gets
corrected.

### 6. Render the cloud-init files

```shell
make cloud-init           # → build/cloud-init/ceph1/, ceph2/, ceph3/
```

Each directory contains `user-data` (hostname, admin user `ansible`, your SSH key),
`network-config` (static IP on the 2.5 GbE adapter) and `meta-data`.

### 7. Flash Ubuntu onto the Transcend SSD

Download the **Ubuntu Server 24.04 LTS** *preinstalled server image for Raspberry Pi*
(`ubuntu-24.04.…-preinstalled-server-arm64+raspi.img.xz`) from
<https://ubuntu.com/download/raspberry-pi>, and verify its checksum.

Use a release that Ceph tests as a container host for the pinned `ceph_version` (see the
[OS recommendations](https://docs.ceph.com/en/latest/start/os-recommendations/)).
`make ceph-prereqs` refuses any other release; the list is `ceph_prereqs_supported_ubuntu`
in `roles/ceph_prereqs/defaults/main.yml` (currently 22.04 and 24.04). Check it again
before upgrading Ceph or Ubuntu.

**Option A: on the Pi, still booted from the SD card (no extra hardware):**

```shell
# on your workstation
scp ubuntu-*-raspi.img.xz scripts/flash-os-disk.sh pi@<pi-ip>:
scp -r build/cloud-init/ceph1 pi@<pi-ip>:

# on the Pi: identify the Transcend disk (NOT the OSD disk!)
ls -l /dev/disk/by-id/ | grep nvme
sudo ./flash-os-disk.sh ubuntu-*-raspi.img.xz /dev/disk/by-id/nvme-<Transcend…> ./ceph1 <sha256>
sudo poweroff
```

The script refuses to overwrite the running system's disk, a disk that holds Ceph OSD
data (from any vendor), or a Kingston disk, which protects the still empty OSD disk of a
new node (set `OSD_DISK_MODEL` for an OSD disk from another vendor). It asks for
confirmation, and verifies the image if you pass its SHA256 (from Ubuntu's `SHA256SUMS`)
as the fourth argument.

**Option B: on your Mac with a USB NVMe enclosure:** flash the image with
[Raspberry Pi Imager](https://www.raspberrypi.com/software/) ("Use custom", **no** OS customisation). The Imager ejects
the disk when it's done, so unplug and replug the enclosure. Then run:

```shell
make cloud-init-copy HOST=ceph1
```

It renders the cloud-init files, overwrites `user-data`, `network-config` and `meta-data`
on the `system-boot` volume with those from `build/cloud-init/ceph1/`, and ejects the disk.

Remove the SD card and power on. cloud-init sets up the node on first boot, which
takes a few minutes because it upgrades packages. Repeat for all three Pis.

### 8. Check connectivity

```shell
ssh-keygen -R 192.168.30.10 -R 192.168.30.11 -R 192.168.30.12   # after re-flashing
ssh-keyscan 192.168.30.1{0,1,2} >> ~/.ssh/known_hosts
make ping
```

### 9. Run the setup

Run everything at once:

```shell
make site
# first install on OSD disks that aren't empty (see below):
make site ANSIBLE_ARGS="-e wipe_osd_disks=true"
```

Or run it step by step:

```shell
make firmware        # may reboot nodes, one at a time
make base
make network         # re-applies netplan; the node keeps its IP
make ceph-prereqs ANSIBLE_ARGS="-e wipe_osd_disks=true"   # wipes the OSD SSDs (first install only)
make ceph
```

On a first install, `make firmware` only verifies step 5: the EEPROM settings are
already in place, so it reports no change and doesn't reboot. If it does report a
change, step 5 wasn't completed on that node. Later runs correct any drift, e.g. after
an EEPROM update or on a replacement Pi.

Once the cluster exists, `make firmware` and `make network` gate their disruptive step
(the reboot, `netplan apply`) on cluster health: no health checks and all placement
groups `active+clean`, before and after each node. PGs that are being scrubbed or
snapshot-trimmed count as clean, and `PG_NOT_SCRUBBED` / `PG_NOT_DEEP_SCRUBBED` never
block (`ceph_maintenance_ignored_checks`): scrubs run all the time and may lag on these nodes. Nodes without a pending change are
not gated. If the cluster has a known, harmless warning, add its check name to
`ceph_health_allowed_checks` in `inventory/group_vars/ceph/main.yml`, or a run with
pending changes stops after about 30 minutes of waiting. A change that couldn't be
applied is remembered on the node and applied by the next run.

Use `wipe_osd_disks=true` only if the OSD disks have old partitions. Without it,
cephadm ignores disks that aren't empty: the cluster is bootstrapped without OSDs, and
`make site` fails after 20 minutes at "Wait for all OSDs to be up" (see
Troubleshooting). The wipe only selects disks whose model matches
one in `ceph_osd_services`, never touches the root disk, and is refused on a node that runs
Ceph daemons or has a `ceph.conf`, so it only works before the first bootstrap. A disk
that holds Ceph OSD data (for example after re-flashing all nodes of an earlier cluster)
additionally needs `-e wipe_osd_disks_force=true`. Never use that on a
re-flashed node of a cluster that still exists: its disk is a live OSD (see "Replace a
node" under Day-2 operations).

`make ceph` checks all nodes for an existing cluster and bootstraps one on `ceph1` only
if no node runs Ceph daemons and every node could be checked. It then authorizes the
cephadm SSH key on all nodes, applies the configuration,
applies the service specs (hosts, MON, MGR, OSD, monitoring), waits until all 3 OSDs are
up, then creates the `rbd` pool and the `cephfs` file system.

The bootstrap output is hidden because it contains the dashboard password. If bootstrap
fails, rerun with `make ceph ANSIBLE_ARGS="-e ceph_debug=true"` to see it. If a failed bootstrap
leaves a half-built cluster behind, the playbook stops and prints the cleanup commands.

### 10. Verify

```shell
ssh ansible@ceph1
sudo cephadm shell -- ceph -s            # expect HEALTH_OK, 3 mons, 3 osds up/in
sudo cephadm shell -- ceph orch ps       # all daemons and where they run
sudo cephadm shell -- ceph fs status
```

* Dashboard: <https://ceph1.internal:8443> (user `admin`, password from the vault). It
  runs on the active MGR; after a failover, `ceph mgr services` shows its current URL.
* Grafana: on your external monitoring (see "Monitoring").

The dashboard uses a self-signed certificate, so the browser shows a warning. It's only
reachable from the networks in `firewall_allowed_networks` (step 3).

Run `make site` a second time. It should finish with `changed=0` on all hosts.

## Using the cluster

The clients of this cluster are the Kubernetes clusters in `ceph_k8s_clusters`. Their Ceph
users, pools and subvolume groups are created, updated and deleted by the playbooks only
(see "Kubernetes clusters" below). The names `client.k8s-<name>-...`, `k8s-<name>-rbd`,
`k8s-<name>-cephfs-data` and the subvolume group `k8s-<name>` belong to them; don't use
these names for anything else.

Admin access is unchanged: `sudo cephadm shell` on any node gives full control, and
anything you create there under other names is left alone by the playbooks.

To make additional pools or file systems part of the code, add them to `ceph_rbd_pools`
or `ceph_filesystems` in the inventory.

## Kubernetes clusters

The Kubernetes clusters are listed in `ceph_k8s_clusters`
(`inventory/group_vars/ceph/main.yml`). `make ceph` creates for each cluster `<name>`
the RBD resources, and the CephFS resources only if it has a `cephfs_quota_gib`:

| Ceph resource | Name | Purpose |
|---|---|---|
| RBD pool | `k8s-<name>-rbd` | Block volumes (RWO), pool quota `rbd_quota_gib` |
| CephFS data pool | `k8s-<name>-cephfs-data` | File data of the cluster's CephFS volumes, pool quota 1.1 × `cephfs_quota_gib` (`ceph_k8s_cephfs_pool_quota_ratio`) |
| CephFS subvolume group | `k8s-<name>` | Parent of all CephFS volumes (RWX), quota `cephfs_quota_gib`, data in the pool above |
| RADOS namespace | `k8s-<name>` in the metadata pool | ceph-csi's CephFS volume journal |
| Ceph users | `client.k8s-<name>-rbd-{provisioner,node}`, `client.k8s-<name>-cephfs-{provisioner,node}` | Caps limited to the pools, namespace and path above |

A cluster without `cephfs_quota_gib` (like `core-services`) gets only the RBD pool and the
two RBD users. Adding `cephfs_quota_gib` later adds its CephFS resources. Taking it away
again is refused while the CephFS resources exist: remove them by hand first.

The caps are in `roles/ceph_cluster/templates/k8s-tenants.yml.j2`, and `make ceph` corrects
any drift. A key of one cluster can't read or change the volumes of another. Exception:
the CephFS users need `mgr "allow rw"` for ceph-csi, which can't be narrowed to a tenant,
so treat the CephFS keys like admin credentials. The sum of all quotas must stay below
the usable capacity (about 780 GiB): a full pool stops only its own tenant, but a full
cluster stops all of them. `make ceph` refuses quotas that don't fit (see below).

### Resizing a Kubernetes cluster's storage

Quotas reserve nothing: all pools share the cluster's capacity, and no data moves when a
quota changes. Change `rbd_quota_gib` or `cephfs_quota_gib` and run `make ceph`; it sets
the pool quotas, the subvolume group's quota and the pools' `target_size_bytes` (the
quota, so the autoscaler sizes the PGs for the data to come instead of splitting them
under load). `make ceph ANSIBLE_ARGS="--check"` lists the changes under `change_quotas`.

Before changing anything, the run refuses:

* **A quota that shrinks below the data stored under it** plus 10 %
  (`ceph_k8s_quota_headroom`). Ceph would accept it and then block every write of that
  tenant. RBD volumes keep the space of deleted files until it's discarded, so run
  `fstrim` in the pods or ceph-csi's ReclaimSpace first; snapshots and the RBD trash
  count too. `ceph df detail` (column STORED) and `ceph fs subvolumegroup info cephfs
  k8s-<name>` (`bytes_used`) show the usage. The subvolume group is also resized with
  `--no_shrink`, so Ceph refuses on its own should the data grow in the meantime.
* **Quotas that add up to more than the cluster holds**: all quotas with their replicas
  must fit into the raw capacity of all OSDs (down ones included) up to the nearfull
  ratio. To overcommit knowingly, raise `ceph_k8s_quota_overcommit` above 1. The `rbd`
  pool and the `cephfs` file system's own pools have no quota and aren't counted.

The CephFS data pool's quota sits 10 % above the subvolume group's: clients hit the
group's quota first, and the pool's stops a client that writes into the pool directly,
past CephFS. Ceph doesn't tell Kubernetes about either: ceph-csi provisions volumes
beyond a quota (they're thin), which only fail once the data really fills it. A
`ResourceQuota` on `<storageclass>.storageclass.storage.k8s.io/requests.storage` keeps
Kubernetes within the same limits.

### Handing the keys to a Kubernetes cluster

The repo and the playbooks never contain or store a key: Ceph creates the keys, and you
copy them into the secret store your Kubernetes clusters use (OpenBao, Vault, a cloud
secret manager, SOPS, Sealed Secrets, ...). Read a key on any node, ideally piped straight
into that store so it's never written to a file:

```shell
ssh ansible@ceph1 sudo cephadm shell -- ceph auth print-key client.k8s-production-rbd-node
```

ceph-csi expects four Secrets per Kubernetes cluster (only the two RBD ones for a
cluster without CephFS):

| Kubernetes Secret (suggested name) | Fields | Ceph user | Used for |
|---|---|---|---|
| `csi-rbd-provisioner` | `userID`, `userKey` | `k8s-<name>-rbd-provisioner` | RBD provisioner and controller-expand secret |
| `csi-rbd-node` | `userID`, `userKey` | `k8s-<name>-rbd-node` | RBD node-stage secret |
| `csi-cephfs-provisioner` | `adminID`, `adminKey` | `k8s-<name>-cephfs-provisioner` | CephFS provisioner and controller-expand secret |
| `csi-cephfs-node` | `userID`, `userKey` | `k8s-<name>-cephfs-node` | CephFS node-stage secret |

The ID is the user name without `client.`, the key is the output of `ceph auth
print-key`. Deploy the ceph-csi Helm charts with `secret.create: false`, so the keys
don't end up in Helm values either.

The rest of ceph-csi's configuration isn't secret:

* `csiConfig`: `clusterID` from `ceph fsid`, `monitors` from `ceph mon dump` (the msgr1
  addresses, `192.168.30.10:6789,...`, which kernel clients use without extra mount
  options).
* RBD StorageClass: `pool: k8s-<name>-rbd`.
* CephFS: `fsName: cephfs`, and in `csiConfig` `cephFS.subvolumeGroup: k8s-<name>` and
  `cephFS.radosNamespace: k8s-<name>`. The CephFS users can only write ceph-csi's
  journal in that namespace, so the ceph-csi release must support
  `cephFS.radosNamespace`.
* `clusterName: <name>`, so ceph-csi tags every image and subvolume with the cluster
  that owns it.

#### Example: OpenBao and the External Secrets Operator

Store the keys in OpenBao (KV v2 at `secret/`), one path per Ceph user. `userKey=-`
reads the key from stdin, so it's never in a file, the shell history or the process
list:

```shell
for role in rbd-provisioner rbd-node cephfs-node; do
  ssh ansible@ceph1 sudo cephadm shell -- ceph auth print-key "client.k8s-production-$role" \
    | bao kv put -mount=secret "ceph-csi/production/$role" userID="k8s-production-$role" userKey=-
done
ssh ansible@ceph1 sudo cephadm shell -- ceph auth print-key client.k8s-production-cephfs-provisioner \
  | bao kv put -mount=secret ceph-csi/production/cephfs-provisioner \
      adminID=k8s-production-cephfs-provisioner adminKey=-
```

Give each Kubernetes cluster its own policy and auth mount, so `production` and `test`
can only read their own keys (the same for `test`):

```shell
bao policy write ceph-csi-production - <<'HCL'
path "secret/data/ceph-csi/production/*" { capabilities = ["read"] }
HCL
bao auth enable -path=kubernetes-production kubernetes
bao write auth/kubernetes-production/config \
  kubernetes_host=https://<production-api>:6443 kubernetes_ca_cert=@production-ca.crt
bao write auth/kubernetes-production/role/ceph-csi \
  bound_service_account_names=ceph-csi-openbao \
  bound_service_account_namespaces=ceph-csi-rbd,ceph-csi-cephfs \
  token_policies=ceph-csi-production token_ttl=15m
```

The auth method calls the cluster's TokenReview API, so the service account needs the
`system:auth-delegator` ClusterRole (or set `token_reviewer_jwt`). In the Kubernetes
cluster, the External Secrets Operator then creates the Secrets, e.g. in namespace
`ceph-csi-rbd`:

```yaml
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: openbao
  namespace: ceph-csi-rbd
spec:
  provider:
    vault:
      server: https://openbao.example:8200
      path: secret
      version: v2
      auth:
        kubernetes:
          mountPath: kubernetes-production
          role: ceph-csi
          serviceAccountRef:
            name: ceph-csi-openbao
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: csi-rbd-provisioner
  namespace: ceph-csi-rbd
spec:
  refreshInterval: 1h
  secretStoreRef:
    name: openbao
    kind: SecretStore
  target:
    name: csi-rbd-provisioner
  dataFrom:
    - extract:
        key: ceph-csi/production/rbd-provisioner
# ... and csi-rbd-node; the same for CephFS in namespace ceph-csi-cephfs
```

### Removing a Kubernetes cluster

Delete its entry from `ceph_k8s_clusters` and run `make ceph`. The run stops before
changing anything and shows what would be deleted, e.g.
`test (12 RBD images, 3 CephFS volumes, 41.20 GB stored, 4 users)`. Confirm the
deletion for that one run:

```shell
make delete-k8s-cluster NAME=test
```

This deletes, for good: the cluster's four Ceph users, its CephFS volumes with their
snapshots, its subvolume group, ceph-csi's journal in the metadata pool, and both pools
with all RBD images. Its CephFS mounts are evicted first, so open files don't block the
purge. Nothing needs to happen in Kubernetes first: shut the cluster down or let its
volumes fail. Afterwards, delete its keys from your secret store.

To bring it back, add the entry again and run `make ceph`: it starts empty, with new keys.

Safeguards:

| Safeguard | Protects against |
|---|---|
| Deleting needs `make delete-k8s-cluster NAME=<name>` for each cluster: the confirmation exists for that one run, `make lint` fails if any file sets it, and the playbook refuses it from a vars file | A deleted or renamed entry, a bad merge, a typo in a name deleting a cluster unnoticed |
| Without it, `make ceph` and `make site` stop before their first change (for `make site` also before firmware, packages, network and reboots) and show what each deletion would destroy, and a name that matches no tenant to delete | Deleting more than you expect |
| `make ceph ANSIBLE_ARGS="--check"` shows the plan (`create_users`, `update_caps`, `delete_tenants`) without changing anything | Surprises |
| Only resources with exactly the names above are deleted; anything else, including `client.k8s-*` users that don't fit the pattern, gets a warning and is left alone | Deleting things an admin made by hand |
| `mon_allow_pool_delete` is only `true` while the pools are deleted, then set back | Leaving pool deletion open |
| Every step skips what's already gone, so running the same command again completes a deletion that failed halfway | A half-deleted cluster |
| Waits up to `ceph_k8s_purge_timeout` (30 min) for Ceph to purge the CephFS volumes before their pool leaves the file system, and says so when it runs out: run the same command again | Deleting a data pool that files still use |

## Monitoring

Prometheus, Grafana and Alertmanager don't run on the Pis (`ceph_monitoring_enabled:
false`): they would take memory from the Ceph daemons, and monitoring that runs on the
cluster it watches fails together with it. The nodes only run the exporters, which an
external Prometheus scrapes. Here that's a Kubernetes cluster in `192.168.20.0/24`
(`firewall_monitoring_networks`), which may reach exactly these ports:

| Port | Exporter | Runs on |
|---|---|---|
| 9100 | node-exporter (memory, CPU, disks, network of the node) | every node |
| 9926 | ceph-exporter (counters of the Ceph daemons on the node) | every node |
| 9283 | MGR prometheus module (cluster health, pools, PGs, OSDs) | the 2 MGR nodes; the standby answers with no metrics |

A scrape configuration for it, with the labels cephadm's own Prometheus sets, which the
dashboards and rules of the ceph-mixin expect: `cluster` is the fsid (`ceph fsid`),
`instance` the hostname, and the MGR module is the job `ceph`:

```yaml
scrape_configs:
  - job_name: ceph-node
    static_configs:
      - targets: [192.168.30.10:9100]
        labels: {cluster: <fsid>, instance: ceph1}
      - targets: [192.168.30.11:9100]
        labels: {cluster: <fsid>, instance: ceph2}
      - targets: [192.168.30.12:9100]
        labels: {cluster: <fsid>, instance: ceph3}
  - job_name: ceph-exporter
    honor_labels: true
    static_configs:   # the same three targets and labels on port 9926
  # All three nodes: the MGRs move between them. A node without a MGR refuses the
  # connection, so its target is down. Every scrape makes the active MGR collect
  # the whole cluster state, which costs it memory and CPU (see the 21.2.0 MGR leak
  # under "Known Ceph bugs"), so not more often than every 30 s. The module caches the
  # metrics for mgr/prometheus/scrape_interval, which is set to the same 30 s.
  - job_name: ceph
    scrape_interval: 30s
    honor_labels: true
    static_configs:   # the same three targets and labels on port 9283
```

`make ceph` sets two options of the MGR's prometheus module (`ceph_config` in
`roles/ceph_cluster/defaults/main.yml`):

* `mgr/prometheus/scrape_interval` = 30: the module caches the metrics for this long, it
  must match the scrape interval of the Prometheus (the module's default is 15 s).
* `mgr/prometheus/rbd_stats_pools`: the RBD pools of the Kubernetes tenants, so the RBD
  dashboards of the ceph-mixin show per-image statistics. They are off by default
  because of their cardinality.

The module reads both only on start: after changing them, fail over the MGR with
`ceph mgr fail`.

Points to keep in mind:

* **Ceph's dashboards and alerts:** the [ceph-mixin](https://github.com/ceph/ceph/tree/main/monitoring/ceph-mixin)
  has the Grafana dashboards (`dashboards_out/`) and the alert rules
  (`prometheus_alerts.yml`). Take them from the tag of `ceph_version` (e.g. `v20.2.5`),
  and update them after `make upgrade`.
* **Memory alerts:** load `monitoring/prometheus-rules.yml` as well. It warns about low
  memory, memory that is steadily running out (a leak), out-of-memory kills, full zram
  swap, and exporters that can't be scraped. Its expressions select the node-exporters
  by `job="ceph-node"`, as in the configuration above.
* **The `nodes` alerts of the ceph-mixin** select all node-exporter metrics without a
  job. If the Prometheus also scrapes other machines, e.g. Kubernetes nodes, leave the
  group out, the memory alerts cover the Ceph nodes.
* **Notifications:** configure the receivers (e.g. ntfy) in your Alertmanager.
  `ceph_alertmanager_webhook_urls` only applies to the on-cluster Alertmanager.
* **Don't store the monitoring on Ceph:** with its data on a Ceph RBD or CephFS volume,
  Prometheus fails together with Ceph, exactly when you need it. Give it local storage.
* **The Ceph dashboard** shows alerts and embedded Grafana panels only if it knows the
  URLs: set `ceph_dashboard_prometheus_url`, `ceph_dashboard_alertmanager_url` and
  `ceph_dashboard_grafana_url` (in `inventory/group_vars/ceph/main.yml`), then `make ceph`.
  Your browser must be able to reach the Grafana URL.

To run the stack on the Pis again, set `ceph_monitoring_enabled: true`; it then runs on
`ceph1` (label `monitoring`).

## Day-2 operations

| Task                        | How                                                                                                  |
|-----------------------------|------------------------------------------------------------------------------------------------------|
| Change configuration        | Edit the inventory / role defaults, run `make site`                                                  |
| Add a Kubernetes cluster    | Add it to `ceph_k8s_clusters`, `make ceph`, then copy its keys into your secret store (see "Kubernetes clusters") |
| Change a Kubernetes quota   | Change `rbd_quota_gib` / `cephfs_quota_gib`, `make ceph`. Refused when it shrinks below the stored data or the quotas exceed the capacity (see "Resizing a Kubernetes cluster's storage") |
| Rotate a Kubernetes key     | `ceph auth rm client.k8s-<name>-<role>`, `make ceph` (creates it with a new key), copy the new key into your secret store, update the Kubernetes Secret, restart the ceph-csi pods. Mounts using the old key stop working once it's removed, so do this in a maintenance window |
| Remove a Kubernetes cluster | Delete it from `ceph_k8s_clusters`, `make delete-k8s-cluster NAME=<name>`. Deletes its users and all its data (see "Removing a Kubernetes cluster"). No other cluster is affected |
| Lock a Kubernetes cluster out, keep its data | `ceph auth rm` its four `client.k8s-<name>-*` users. The next `make ceph` creates them again with new keys, unless you remove the cluster |
| Remove something            | Delete it from the repo, then remove it on the cluster by hand: `ceph config rm <who> <option>` for a config option, `ceph orch rm <service>` for a service (e.g. the monitoring stack after setting `ceph_monitoring_enabled: false`), `sudo ufw delete allow proto tcp from <network> to any` on every node for a network removed from `firewall_allowed_networks` |
| Change the dashboard password | In the dashboard, or `ceph dashboard ac-user-set-password admin -i <file>`. The vault value is only used at bootstrap |
| Review the service specs    | `make specs` renders them into `build/specs/` without touching the cluster                           |
| Preview a spec change       | `sudo cephadm shell --mount /etc/ceph/specs:/specs -- ceph orch apply -i /specs/cluster.yml --dry-run` |
| Upgrade Ceph                | Check "Known Ceph bugs" under "Notes and pitfalls" first. `scripts/ceph-release-pins.sh <version>`, copy the three values into `group_vars/ceph/main.yml`, open a pull request and wait for the upgrade workflow, then `make upgrade`. There's no way back: a cluster can't be downgraded once all daemons run the new version, and `make upgrade` refuses an older `ceph_version` |
| Reboot a single node        | `make reboot ANSIBLE_ARGS="--limit ceph2"`                                                            |
| Reboot after kernel updates | `make reboot`: requires a healthy cluster, sets `noout`, asks the orchestrator whether each node is safe to stop, reboots one node at a time, waits for recovery, always unsets `noout` |
| Replace a failed OSD        | `ceph orch osd rm <id> --replace --zap`, swap disk; the OSD spec redeploys it                        |
| Replace a node (new OS disk) | Flash it as in steps 6 to 8, run `make site` **without** `wipe_osd_disks`. The node rejoins the existing cluster. If its OSD disk still holds the OSD, bring it back with `ceph cephadm osd activate <host>` |
| Check memory headroom       | `ceph orch ps` (column `MEM USE`) and `free -h` on each node, after a few days of real load           |
| Dry run of all changes      | `make check` (`--check --diff`, changes nothing; reads the live cluster state, so it needs an installed cluster) |
| Lint and test               | `make lint` (yamllint, ansible-lint, shellcheck, actionlint, vault check) and `make test` (syntax check; renders cloud-init files, netplan and specs with dummy secrets and validates them, runs the quota guards on sample cluster states and checks the health gate's PG states; needs no vault password); CI runs both |
| Check the release pins      | `make check-pins`: the cephadm checksum and image digest in the inventory must belong to `ceph_version` |

Unattended-upgrades installs security updates but never reboots a node on its own.
Upgrades run at staggered times (ceph1 03:00, ceph2 04:00, ceph3 05:00), and
needrestart is configured never to restart Ceph daemons. Use `make reboot` to pick up
kernel and library updates with only one node down at a time.

## Continuous integration

Two workflows run on every push to `main` and every pull request, a third one when
the upgrade could be affected:

* **lint:** `make lint`, `make test`, `make check-pins`, and a secret scan of the whole
  git history (gitleaks).
* **integration:** `tests/integration/run.sh` runs the real `base`, `ceph_prereqs` and
  `ceph_cluster` playbooks against an arm64 runner and builds a single-node Ceph cluster
  on it, with the OSD on a logical volume. It then waits for a healthy cluster, runs
  everything a second time (which must change nothing, and must not print a key) and
  once more in check mode, and verifies the OSD, the `rbd` pool, the `cephfs` file
  system and the Kubernetes tenants, then resizes a tenant's quotas: growing, shrinking,
  and refusing to shrink below the stored data or beyond the capacity. The test's
  overrides are in `tests/integration/vars.yml`, with 1 GiB quotas that fit the
  runner's 12 GiB OSD.

* **upgrade:** `tests/integration/upgrade.sh` rehearses `make upgrade` on a single-node
  cluster with three OSDs and a standby MGR (`tests/integration/upgrade-vars.yml`). It
  installs an older release, writes an RBD image with a snapshot and a CephFS
  subvolume, runs `playbooks/upgrade-ceph.yml` to the release in the inventory, then
  checks that every daemon runs it, the cluster is healthy, `require_osd_release` was
  raised, the data reads back unchanged and the Kubernetes users still exist. It
  converges the upgraded cluster (a second run must change nothing) and checks that a
  downgrade is refused before anything is installed. It upgrades from the base branch's
  release in a pull request that changes `ceph_version`, otherwise from the previous
  patch release (20.2.5: 20.2.4). It runs when the pins or the upgrade code change,
  every Monday, and by hand (Actions → upgrade → Run workflow) with any release to
  upgrade from, e.g. to rehearse a jump to a new major release.

CI can't cover the Raspberry Pi firmware, the netplan change on the USB adapter,
reboots, or anything that needs more than one node, such as the order in which the
upgrade moves through the nodes.

## Troubleshooting

Run the `ceph` commands in `sudo cephadm shell` on any node.

| Symptom | Cause and fix |
|---------|---------------|
| `make site` fails at "Wait for all OSDs to be up", `ceph osd stat` shows `num_osds: 0` | The OSD disks aren't empty. `ceph orch device ls --wide` shows why under REJECT REASONS, e.g. `LVM detected` or `Has a FileSystem`. `sudo lvs -o lv_name,lv_tags` on a node shows whether the disk holds an OSD and of which cluster (`ceph.cluster_fsid`). If that cluster no longer exists, zap the disks through the orchestrator (destroys their data): `ceph orch device zap <host> /dev/nvme0n1 --force` for each node. The OSD spec creates the OSDs within a few minutes; then rerun `make site`. `wipe_osd_disks` doesn't help here, because it's refused once a cluster exists |
| An OSD disk is missing from `ceph orch device ls` | Its model doesn't match `ceph_osd_services`, or the HAT doesn't detect it: check `lsblk -d -o NAME,MODEL,SIZE` on the node |
| Dashboard or Grafana don't load, SSH works | The firewall: your workstation's network isn't in `firewall_allowed_networks` (step 3). Check with `sudo ufw status` on the node and `nc -z ceph1.internal 8443` on the workstation |
| Dashboard doesn't load, port is open | The MGR failed over and the dashboard moved to another node: `ceph mgr services` shows the current URL |
| `HEALTH_WARN` with `MON_CLOCK_SKEW` | chrony isn't synced: `chronyc tracking` on each node; the nodes need outbound NTP |
| `make firmware`, `make network` or `make reboot` wait for 30 minutes and fail | The cluster isn't healthy, or not all placement groups are `active+clean`. Check `ceph health detail`. For a known, harmless warning, add its check name to `ceph_health_allowed_checks` |
| `make site` stops at "Refuse to continue on a half-bootstrapped node" | A failed bootstrap left a partial cluster. Follow the cleanup commands in the error message, then rerun. For the bootstrap output, rerun with `ANSIBLE_ARGS="-e ceph_debug=true"` |
| SSH fails with `REMOTE HOST IDENTIFICATION HAS CHANGED` | The node was re-flashed and has new host keys: run the commands in step 8 |
| `RECENT_CRASH` for an OSD, `ceph crash info` shows `HeartbeatMap::_check` in the backtrace | The node ran out of memory and the OSD stalled. `journalctl -k \| grep "Out of memory"` on the node shows which process was killed. If it was `ceph-mgr` on Ceph 21.2.0, see "Known Ceph bugs" under "Notes and pitfalls". Clear the warning with `ceph crash archive-all` |
| `make ceph` or `make site` fails early at a Kubernetes tenant task with `Timed out after 120 second(s)` | The tenant plan runs before any change and reads from the MDS and the mgr volumes module, which hang when those daemons are unhealthy. Check `ceph health detail` and `ceph fs status`. To converge everything else anyway, e.g. to repair the configuration or the service specs, skip the tenants for that run: `make ceph ANSIBLE_ARGS="-e ceph_k8s_skip_tenants=true"` (or `make site ...`). For a slow but healthy cluster, raise `ceph_k8s_read_timeout` |
| A node is unreachable after `make network` | Netplan didn't come up on the USB adapter. Log in through a keyboard and micro-HDMI console and check `ip link` and `netplan get` |

## Notes and pitfalls

* **PCIe bandwidth:** both SSDs share one PCIe Gen2 x1 link through the HAT's ASM1182e
  switch (~450 MB/s total). Forcing Gen3 brings no benefit with this HAT.
* **Kingston NV3** is a DRAM-less consumer SSD without power-loss protection. It's fine
  for a homelab, but sync-write latency (e.g. databases on RBD) will be modest.
* **Mixed OSD disks:** with `size=3` on three hosts every object has a copy on every
  node, so usable capacity is set by the smallest OSD, and the slowest SSD sets write
  latency. Mix vendors freely, but keep capacities equal.
* **USB NIC:** the 2.5 GbE adapter is each node's only network link. It's matched by
  the name pattern `enx*` (Ubuntu's name for USB NICs), so don't plug a second USB network
  adapter into a node; the `network` role refuses to continue if more than one matches.
  USB autosuspend is disabled for the RTL8156B via a udev rule to prevent link flaps.
  Use a blue USB 3 port. If the adapter fails, the node is offline: Ceph keeps serving
  from the other two nodes. Repair it through a keyboard and micro-HDMI console.
* **Memory is tight.** The budget leaves little headroom on 8 GB, and `osd_memory_target`
  is a target rather than a hard limit. Three things help without more RAM: the
  monitoring runs elsewhere, the Ubuntu services a Ceph node doesn't need are off
  (`base_disabled_units`, and cloud-init after the first boot), and rarely used pages
  are compressed in RAM by zram (`base_zram_*` in `roles/base/defaults/main.yml`). zram
  is swap without a disk: a page costs microseconds to read back and nothing is written
  to the SSD, unlike swap on flash, which hurts Ceph more than it helps. `zramctl` shows
  how much it holds (DATA) and the RAM that takes (COMPR); a changed zram configuration
  takes effect with the next reboot (`make reboot`). If a node still runs out, the kernel
  kills the MGR first and the MON and OSD last (`ceph_oom_score_adj`), and a MGR that
  grows past `ceph_mgr_memory_limit` (1.5 GiB) is restarted on its own while the standby
  takes over. Watch `ceph orch ps` and `free -h`
  after a few days of real load, and let the alerts in `monitoring/prometheus-rules.yml`
  warn you; if a node still gets close to the limit, lower `osd_memory_target` or
  `mds_cache_memory_limit`.
* **Known Ceph bugs.** Check these before choosing a version to install or upgrade to:
  * **Ceph 21.2.0: the active ceph-mgr leaks memory**
    ([tracker 81794](https://tracker.ceph.com/issues/81794)). Its map cache never frees
    replaced Python objects, and the `prometheus` module refreshes `pg_dump` on every
    scrape. Here it grew by about 10 MiB/min until the kernel OOM-killed it after one to
    two days, which stalled the OSD on the same node so it aborted as well. The 21.0 and
    21.1 development and release-candidate builds have the same code. The fix
    ([ceph/ceph#73338](https://github.com/ceph/ceph/pull/73338)) is merged for 21.2.1:
    only upgrade to a 21.x release whose release notes list it. On an affected version,
    `ceph config set mgr mgr_map_cache_enabled false` stops the leak, and `ceph mgr fail`
    frees what has already leaked.
* **CephX cipher warnings after upgrading from before 20.2.5.** Since 20.2.4, Ceph warns
  about keys that use the old `aes` cipher. An upgrade rotates the daemon keys to
  `aes256k`, but leaves `aes` allowed for the client keys (`client.admin`, the
  Kubernetes users), so the cluster reports `AUTH_INSECURE_KEYS_ALLOWED` and
  `AUTH_INSECURE_KEYS_CREATABLE` afterwards. They clear once all client keys are rotated
  and only `aes256k` is allowed (`ceph mon set auth_allowed_ciphers aes256k`); see
  [Health checks](https://docs.ceph.com/en/latest/rados/operations/health-checks/) for
  the order. Rotating a Kubernetes key means handing the new key to its cluster (see
  "Day-2 operations"), so plan it as its own maintenance step. Whether a fresh install
  of the pinned release has them shows in the integration workflow, whose health gate
  fails on them. The upgrade test in CI accepts these two warnings and reports them.
* **Alerts only reach you through your Alertmanager.** Configure its receivers (see
  "Monitoring"); without them, alerts only show in its UI.
* **Firewall:** nodes accept TCP on every port from the networks in
  `firewall_allowed_networks` (`public_network` and the workstation LAN), the Ceph ports
  from `firewall_ceph_client_networks` (the Kubernetes nodes), the metrics ports from
  `firewall_monitoring_networks` (the external Prometheus), and SSH from anywhere;
  everything else is denied. The networks are the trust boundary: every
  device on them can reach all Ceph and monitoring ports.
* **SSH is open to every network** that can route to the nodes (key-only logins). To
  restrict it, set `firewall_ssh_allowed_networks`; include your workstation's network
  and the cluster network, or you lock yourself and cephadm out.
* **Time sync matters.** MONs warn about clock skew above 0.05 s. The `base` role installs chrony
  with Ubuntu's default configuration (Ubuntu's NTP pools, clock stepped at boot).
* **Ubuntu rather than Raspberry Pi OS:** Pi OS uses a 16K page kernel on the Pi 5, which
  can break some arm64 container images. Ubuntu uses 4K pages and is a supported cephadm
  platform.
* **Tear down** (destroys all data): `sudo cephadm rm-cluster --fsid <fsid> --zap-osds --force`
  on every node.
