# kube5: the NAS node

`kube5` is the sixth cluster node: a Raspberry Pi **Compute Module 4 (CM4)** on
an **Axzez Interceptor v1.0** carrier board, with five 4 TB SATA drives attached
directly, built to act as a NAS and, once the array is trusted, as the cluster's
Longhorn backup target.

It is deliberately **not** a Longhorn storage node. Its only Longhorn disk is
the USB boot flash, and both the node and that disk have scheduling disabled.
Longhorn replicas stay on the four Pi 4 nodes' SSDs; `md127` is reserved for
bulk NAS data and backups.

Status on 2026-12-07: joined as a k3s agent and `Ready`; the five-drive RAID5
rebuilt clean with all five members, mounted at `/srv/nas`, exported over
NFSv4.1, and configured as the cluster's only Longhorn backup target. The
rebuilt array has not yet had a full-surface `repair` pass — see
[Pending](#pending).

## Bill of materials

| Component | Detail |
|---|---|
| Board | Raspberry Pi Compute Module 4 Rev 1.0, 8 GB RAM |
| SoC | Broadcom BCM2711, 4 × Cortex-A72 @ 2000 MHz (`over_voltage=6`) |
| Carrier | **Axzez Interceptor v1.0** — 5 × SATA via onboard JMB585, 4 × GbE, 2 × HDMI |
| Boot disk | SanDisk 3.2Gen1 USB flash, 114.6 GB (`sdf`) — not a Longhorn disk |
| SATA controller | JMB585 (onboard the Interceptor), PCIe x1 |
| Data drives | 5 × Toshiba N300 4 TB (`HDWG440`), 6.0 Gbps, no hardware RAID |
| Power supply | Corsair RM750e (2025), 750 W, only Corsair Type 4 cables |
| Enclosure | Open-frame shelf; drives direct-connected, 3D-printed cage planned |
| Cooling | Two push-pull fans; target < 45 °C per drive |
| Network | Interceptor 4 × GbE (managed RTL8367RB switch); one port used, `192.168.0.65/24` |
| OS | Ubuntu Server 26.04.1 LTS (raspi), kernel `7.0.0-1024-raspi` |
| k3s | `v1.37.4+k3s1` agent |

### Why direct-connected drives, not a backplane

The original plan was a RackChoice R35-6GB trayless 6-bay enclosure. It was
rejected after CRC errors and drive-death reports, weak cooling, and wear from
the trayless connectors. The drives are now cabled straight to the JMB585 with
no backplane in the path. The conversion was verified before any array work:

- all five drives negotiated **6.0 Gbps**;
- SMART `PASSED`, with **0** reallocated, pending, offline-uncorrectable and
  UDMA CRC errors;
- a 50 s five-way concurrent `O_DIRECT` read soak sustained **85.6–85.9 MB/s
  per drive (~428 MB/s aggregate)** with zero ATA errors;
- idle temperatures 20–21 °C.

This is close to the practical ceiling of a PCIe x1 link shared by five SATA
ports, so expect NAS throughput in the hundreds of MB/s, not line-rate SATA.

### Drive mapping by serial

Device names move between boots, so map by serial. The array roles are fixed by
the superblocks.

| Device | Serial | `md127` role |
|---|---|---|
| `sda` | `12X0A02GFZ1G` | 4 |
| `sdb` | `12X0A0TDFZ1G` | 0 |
| `sdc` | `12J0A178FZ1G` | 3 |
| `sdd` | `12X0A0QJFZ1G` | 1 |
| `sde` | `12X0A0PXFZ1G` | 2 |
| `sdf` | SanDisk USB | boot flash (`/boot/firmware`, `/`) |

Label both ends of every SATA cable `ata1`…`ata5`; the cable order **is** the
drive order, and the controller does not tell you which port a disk is on.

## Boot configuration

The CM4 carrier needs a few overlays the Pi 4 nodes do not. Relevant
`/boot/firmware/config.txt` lines:

```ini
[cm4]
otg_mode=1
dtparam=spi=on
dtoverlay=audremap
dtoverlay=spi-gpio40-45

[all]
dtoverlay=disable-bt
dtoverlay=disable-wifi

over_voltage=6
arm_freq=2000
gpu_mem=16
dtparam=watchdog=on

# kube5: force 32-bit DMA for the JMB585 SATA controller
dtoverlay=pcie-32bit-dma
```

`dtoverlay=pcie-32bit-dma` is required for reliable PCIe DMA to the JMB585 on
this kernel; the original `config.txt` is saved as
`/boot/firmware/config.txt.bak.20261204-170142`. Do not remove it while
diagnosing disk errors — without it the controller can fail under load.

`cmdline.txt` is the stock Ubuntu one; no cgroup arguments are needed (cgroup
v2 is the default).

## Installed extras

The base Ubuntu image already carries `open-iscsi` and `nfs-common` on the Pi 4
nodes, but kube5 was checked and completed explicitly:

| Package | Why |
|---|---|
| `mdadm` | assemble, inspect and monitor `md127` |
| `smartmontools` | drive health, temperature and error counters |
| `nfs-common` | mount Longhorn RWX volumes (share-manager) |
| `open-iscsi` | Longhorn block devices; `iscsid` enabled |
| `lvm2` | `dmsetup`, required by Longhorn |
| `cryptsetup` | `dm_crypt`, required by the Longhorn node check |

Longhorn's node conditions require `[dmsetup nfs-common open-iscsi cryptsetup]`;
all report `True` on kube5. `iscsid` is `enabled` and active. The
`md-array-health` service is also installed (see [Monitoring](#monitoring)).

**Disabled services.** The image enables `ModemManager` even though this CM4 has
no WWAN hardware. It was stopped, disabled and masked on 2026-12-06
(`systemctl disable --now ModemManager.service; systemctl mask
ModemManager.service`); masking also blocks its D-Bus activation file. The same
was done on `kube1`–`kube4`. See
[hardware.md](hardware.md#boot-configuration).

## Joining the cluster

kube5 joins exactly like the Pi 4 agents, using
[`scripts/install-agent.sh`](../scripts/install-agent.sh) with
`K3S_URL=https://192.168.0.44:6443` and the current agent token. Before joining:

1. set the hostname to `kube5` and add the cluster `/etc/hosts` mapping
   (including `192.168.0.65 kube5 kube5.devinflake.com`);
2. set the static address `192.168.0.65/24` in netplan;
3. apply the boot configuration above and reboot;
4. confirm `stat -fc %T /sys/fs/cgroup` is `cgroup2fs`.

After it is `Ready`, keep Longhorn off the USB boot flash:

```bash
kubectl -n longhorn-system patch node.longhorn.io kube5 --type merge -p \
  '{"spec":{"allowScheduling":false}}'

# The auto-created disk is /var/lib/longhorn on the USB flash.
DISK=$(kubectl -n longhorn-system get node.longhorn.io kube5 \
  -o jsonpath='{.spec.disks}' | jq -r 'keys[0]')
kubectl -n longhorn-system patch node.longhorn.io kube5 --type json -p \
  "[{\"op\":\"replace\",\"path\":\"/spec/disks/$DISK/allowScheduling\",\"value\":false},
    {\"op\":\"add\",\"path\":\"/spec/disks/$DISK/tags\",\"value\":[\"usb-boot\"]}]"
```

Verify **0 replicas** land on kube5 and all five volumes stay healthy:

```bash
kubectl -n longhorn-system get replicas.longhorn.io \
  -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeID,RUNNING:.status.currentState
kubectl -n longhorn-system get volumes.longhorn.io
```

This is why kube5 can run Longhorn's instance-manager and CSI components while
holding no volume data: it is a client of the storage layer, not a member of it.

## `md127`: the five-drive RAID5

The array predates the cluster. It was created on 2022-05-21 as `rpi-nas:0`
with five 4 TB disks, a 512 KiB chunk and an internal write-intent bitmap, and
carries an ext4 filesystem (`a4978cd8-4bc4-4bab-8f9a-81ca586ae636`). It was
inactive in the old hardware — all five members showed as spares, and
`mdadm.conf` had no `ARRAY` line, so nothing assembled or mounted it at boot.

Metadata read read-only with `mdadm --examine` (2026-12-06):

| Role | Device (current) | Events | Update time | Array state |
|---|---|---|---|---|
| 4 | `sda1` | 7757 | 2022-09-07 | `AA.AA` |
| 3 | `sdc1` | 7757 | 2022-09-07 | `AA.AA` |
| 1 | `sdd1` | 7757 | 2022-09-07 | `AA.AA` |
| 0 | `sdb1` | **7648** | 2022-08-07 | `AA.AA` |
| 2 | `sde1` | 7641 | 2022-06-05 | `AAAAA` |

The newest coherent state is **4 of 5 members at events 7757, with role 2
missing** (`AA.AA`). Role 0 is one event generation behind the others; role 2
is older still.

### Read-only recovery

The first pass never wrote to the array:

```bash
sudo mdadm --stop /dev/md127                    # it was inactive anyway
sudo mdadm --examine /dev/sd{a,b,c,d,e}1 > /tmp/md127-examine.txt

# Keep the first 16 MiB of each member as metadata insurance.
for d in sda sdb sdc sdd sde; do
  sudo dd if=/dev/$d of=/tmp/md127-head-$d.bin bs=1M count=16 status=none
done

# Assemble the four members that share the newest state, read-only.
sudo mdadm --assemble --readonly --force --run /dev/md127 \
  /dev/sdb1 /dev/sdd1 /dev/sdc1 /dev/sda1

sudo mount -o ro,noload /dev/md127 /mnt/recovery
```

It came up degraded 4/5 (`[UU_UU]`) with **no resync**, and the filesystem
mounted. `/sys/block/md127/ro` was `1`; `du` and a full directory traversal
produced **zero read errors**. The `noload` option is important: it skips ext4
journal replay, so mounting cannot write.

Contents (336 GB used of 15 TB):

| Path | Size | Notes |
|---|---:|---|
| `Ubuntu/Downloads` | 106 G | likely re-fetchable |
| `Ubuntu/Google_Drive` | 96 G | looks like a synced mirror |
| `RetroPie` | 52 G | includes `Don roms` and `Devin roms` |
| `Ethan_backup/ethanflakeiscool` | 27 G | |
| `Amazon Music` | 14 G | 124 artist folders, 2015-era library |
| `Ubuntu/adobe`, `Pictures`, `Music`, `github.com`, `Documents` | ~15 G | |
| `crontab` | 4 K | old Leela/MySQL cron entries |

### The consistency caveat

`sdb1` (role 0) is at event **7648** while the array is at **7757**, and the
kernel said so on assembly:

```
md127: bitmap file is out of date (7648 < 7757) -- forcing full recovery
```

The data is **best-effort, not bit-perfect**. Chunks written between those
events that live on role 0 may be stale, and a read error will not announce it.
A resync would not fix this: it would recompute parity around the stale data.
Only a copy compared against a known-good source proves the bytes.

### Read-write full recovery (chosen 2026-12-06)

Rather than copy off the personal set and recreate the array, the decision was
to keep the existing array, complete it, and let a full rebuild make it
redundant again:

```bash
# Allow the rebuild to use the link, then assemble read-write.
echo 500000 | sudo tee /proc/sys/dev/raid/speed_limit_max
sudo mdadm --assemble --force --run /dev/md127 \
  /dev/sdb1 /dev/sdd1 /dev/sdc1 /dev/sda1
sudo mdadm --readwrite /dev/md127     # it comes up auto-read-only

# `repair` is a no-op on a degraded array; add role 2 as a spare to rebuild.
sudo mdadm --add /dev/md127 /dev/sde1
```

**Use `--add`, not `--re-add`.** `--re-add` would trust role 2's 2022 bitmap and
could expose stale chunks; `--add` forces a full rebuild from the four current
members.

The rebuild was CPU-bound at first — one `md127_raid5` thread at 100% — so the
small-system defaults were raised:

```bash
echo 8192 | sudo tee /sys/block/md127/md/stripe_cache_size
echo 3    | sudo tee /sys/block/md127/md/group_thread_cnt
```

Speed went from ~67 MB/s to ~74–77 MB/s, which is I/O-bound near the JMB585's
practical limit. Expected duration is **~14 hours for the ~16 TB read / 4 TB
written** rebuild. Do not mount the array while it rebuilds; the monitor and
`cat /proc/mdstat` are enough.

After the rebuild:

1. run a full 5-device `repair`/`check` (the true surface scan);
2. `fsck -f /dev/md127` — the ext4 journal from 2022 has still not been replayed;
3. mount read-write, verify the 336 GB, and only then export it.

### 2026-12-07 completion record

The rebuild finished inside the estimate and the array came back clean:

```
md127 : active raid5 sde1[6] sdb1[0] sda1[5] sdc1[3] sdd1[1]
      15627540480 blocks super 1.2 level 5, 512k chunk, algorithm 2 [5/5] [UUUUU]
      bitmap: 0/30 pages [0KB], 65536KB chunk
     State : clean
     Active Devices : 5
```

`md-array-health` logged `md127 recover complete` and then
`RESOLVED array:md127:degraded`, so the recovery did not end silently.

`fsck` was run twice. The read-only pass (`fsck -n -f`) was clean — 731,124
files, 118,943,044 of 3,906,885,120 blocks in use, zero errors — and the
checking pass (`fsck -f -y`) replayed the 2022 journal and finished clean. The
filesystem then mounted read-write at `/srv/nas`, and the 336 GB was confirmed
in place (`Ubuntu` 244 G, `RetroPie` 52 G, `Ethan_backup` 27 G, `Amazon Music`
14 G).

The rebuild is a **best-effort** recovery, not a repair: role 0's stale blocks
were still stale, as explained above. On 2026-12-07 that made the array
consistent enough to serve, not proof that every byte was current. The reference
comparison below closes that question for the user data.

### Verification against the 2022 reference

`md` cannot report a stale block that still reads cleanly, so the recovered data
was compared against an independent copy. `/dev/sdb2` — the old
`dflake-nettop` root disk — holds a read-only `/backup` of the same NAS, with
mtimes intact.

A path is usable as an oracle only when it exists on both sides with the same
**size and mtime**, which `rsync -a` preserves. A content difference there is
corruption, not a later edit; anything edited after the copy has a newer mtime
and is excluded. `scripts/verify-nas-backup.py --run` (PR #110) builds that set
from NUL-delimited manifests and compares it with `rsync -aHn -c -i`, which
reads and checksums both sides and writes nothing:

| Set | Files | Bytes |
|---|---:|---:|
| must-match (checked) | 607,805 | 350.5 GB |
| reference-only (post-2022 additions) | 544,028 | 90.1 GB |
| NAS-only (caches, partial downloads) | 41,754 | 6.1 GB |
| same size, mtime differs | 4,627 | — |
| size differs (edited after 2022) | 6,467 | — |

**0 content mismatches** across the 607,805 oracle files — about 98% of the
NAS user data. `Amazon Music`, `RetroPie` and `Ethan_backup` are byte-identical
in full, and the 433 filenames that the first, tab-based manifest had dropped
also matched. The pass read the whole oracle from both sides and held
`state=clean`, 5/5 members at 24–28 °C, with every drive still reporting SMART
`PASSED`.

What this proves, and what it does not:

- The recovered data is free of stale chunks under the verified paths. That is
  the role-0 caveat this check exists to close.
- The 41,754 NAS-only files and the post-2022 edits have no reference to compare
  against, so they remain outside the oracle. They are caches, partial
  downloads and newer home content, not the 2022 archive.
- Parity is still what was computed from role 0's blocks — and the question is
  now closed. Ubuntu's automatic `mdcheck` scrub covered the full surface in
  three bursts (2026-12-09 06:40 → 2026-12-11 09:50) and finished with
  `mismatch_cnt` 0: the recomputed parity agrees with the reference-verified
  data everywhere. The cycle repeats monthly (first-Sunday start, daily
  six-hour continuations), so this stays proven without a manual step.

### Merging the 2026 reference onto the NAS

The verification above proved the 2022 archive, but the reference disk held
four more years of the same home: 544,028 files / 90.1 GB existed only there.
On 2026-12-08 that content was merged onto `/srv/nas`, so the NAS now holds
everything the disk holds, not just its 2022 state.

The rules were deliberate:

- `rsync -aHu --numeric-ids --rsync-path="sudo rsync"` from the read-only
  mount; **no `--delete`**, so the 41,754 NAS-only files stay and the NAS is a
  superset, not a strict mirror.
- `-u` keeps the 30 files where the NAS itself was newer than the backup —
  writes that happened after the last copy and before the 2022 crash. The
  pre-merge manifests were re-checked first: none of the 30 appear in the
  transfer list.
- No `--checksum` on the bulk: the 350.5 GB identical set had been proven
  byte-identical that afternoon, so the size+mtime quick check skips it and
  only real differences move.

The run created 544,028 files, updated 11,064, and transferred
93,345,241,254 bytes (93.3 GB) in under an hour, with zero deletions and zero
errors, plus 100,756 directories, 256 symlinks and 31 special files. The array
stayed `clean` 5/5 at 26–27 °C — its first sustained write — and `/srv/nas`
rose from 341 G to 428 G used.

The disk's only other non-system data, the old nettop's own home
(`/home/dflake`: 2022-era dotfiles, `.bash_history` and SSH keys, 29 files /
108 KB), was copied to `/srv/nas/nettop-home/dflake/`. The keys are mode 600
owned by uid 1000, so only uid-1000 NFS clients can read them.

Verified the same evening:

- reference-only files: **0** — the same dry run now reports nothing left to
  transfer.
- The oracle grows to 1,162,897 files / 443.8 GB. Outside it remain only the
  30 deliberately kept NAS-newer files and the 41,783 NAS-only files.
- Spot `sha256` on both sides matched for `Win10.vdi` (22 GB), three Takeout
  zips (11/11/10 GB), the updated `.bash_history`, and the nettop SSH key.

Re-confirmed 2026-12-14: reference-only still 0, the same dry run still
reports nothing left to transfer, and the nettop home still matches.

### 2026-12-28 dflake-ryzen backup

`dflake-ryzen` (`192.168.0.58`, `dflake` uid 1000) is backed up into the same
`/srv/nas/Ubuntu/` tree (merge, no `--delete`, so NAS-only history stays).
Before the first run, kube5 got a local `dflake` account mapped to uid/gid
1000 (`gpio`, nologin password, no sudo role) so the existing 1.37M NAS files
resolve as `dflake:gpio` without a mass `chown`, and `/srv/nas/Ubuntu` was set
to `0750` so `pi` (member of `gpio`) can read it. `longhorn-backups` remains
`root:root` with its `no_root_squash` bind export.

Verification before the merge: 375,737 same-size/same-mtime oracle files
(42.9 GB) checksum-compared with 0 content mismatches, plus 437
special-character filenames SHA-256 matched. Initial rsync (2026-12-28)
transferred 89.0 GB / 932,987 regular files, created 1,424,515 entries, 0
deletions; the post-run dry run reported only 100 live-churn files.

Recurring job: `/home/dflake/backup-ryzen.sh` via `backup-ryzen.timer` at 04:00
and 16:00 local (`RandomizedDelaySec=15m`, `Persistent=true`). The source is not
always on, so an unreachable `dflake-ryzen` is a clean skip (exit 0, logged to
`/home/dflake/logs/backup-ryzen.log` and `backup-ryzen.state`); a mid-transfer
connection loss (`rc=255`) defers with `--partial` preserved. Hard local faults
(md127 not clean `5/5` or `/srv/nas` not mounted rw) abort loudly.

### Persistence

The array was inactive in the old hardware because nothing assembled it at boot.
Three files fix that, each with a specific failure mode in mind:

```bash
# /etc/mdadm/mdadm.conf - assemble by UUID, not by device name.
ARRAY /dev/md127 metadata=1.2 UUID=64888d95:0c2122f9:66cead57:6df0ace6
sudo update-initramfs -u

# /etc/fstab - nofail keeps a missing or degraded array from blocking boot.
UUID=a4978cd8-4bc4-4bab-8f9a-81ca586ae636  /srv/nas  ext4  defaults,nofail,x-systemd.device-timeout=30s  0  2
/srv/nas/longhorn-backups  /srv/nas/longhorn-backups  none  bind,nofail,x-systemd.requires-mounts-for=/srv/nas  0  0
```

The second fstab line is the bind mount described below; it is not for
convenience but to make the sub-export a separate filesystem. A systemd drop-in
makes `nfs-server` wait for it:

```bash
# /etc/systemd/system/nfs-server.service.d/require-kube5-nas.conf
[Unit]
RequiresMountsFor=/srv/nas/longhorn-backups
```

Without the drop-in, a boot that races the bind mount would export the parent
`root_squash` rules in place of `no_root_squash`, and Longhorn's first backup
write would fail with a permission error rather than anything obvious.

The stripe-cache and thread tunables are **not** persisted: they are only worth
setting during a rebuild, and at idle the defaults are cheaper.

## NFS export

The export is NFSv4.1 only. `/etc/nfs.conf` disables 2, 3 and 4.2; there is no
reason to expose three protocol generations and the 4.2 readdir/flexfile paths
were never tested here.

`/srv/nas` is the pseudo-root. The export is limited to the LAN and the pod
network — `192.168.0.0/24` and `10.42.0.0/16` — because Longhorn's backup pods
source either a node's LAN address (masqueraded) or a `10.42.x.x` pod address:

```
/srv/nas                  192.168.0.0/24(rw,sync,no_subtree_check,fsid=0,crossmnt,nohide) 10.42.0.0/16(rw,sync,no_subtree_check,fsid=0,crossmnt,nohide)
/srv/nas/longhorn-backups 192.168.0.0/24(rw,sync,no_subtree_check,no_root_squash,fsid=1) 10.42.0.0/16(rw,sync,no_subtree_check,no_root_squash,fsid=1)
```

The general share stays `root_squash`: it is a NAS share, not a root workspace,
and nothing on the LAN needs to write to the old home directories as root.
`longhorn-backups` is the exception because Longhorn's backupstore is written by
root; `no_root_squash` is scoped to that one path and nothing under `/srv/nas`.

**The bind mount is the whole trick.** A subdirectory export on the *same*
filesystem as its parent inherits the parent's export options, so
`no_root_squash` on `/srv/nas/longhorn-backups` was silently ignored — the mount
succeeded, the write test failed, and `exportfs -v` still showed `hide` on the
sub-export. Bind-mounting the directory onto itself gives the kernel a second
superblock to export from, and the options then apply. Verified from `kube1`:

```bash
sudo mount -t nfs -o vers=4.1 192.168.0.65:/longhorn-backups /mnt/nfs-test
# write succeeds
```

Note that `192.168.0.65:/longhorn-backups` is the **NFSv4 pseudo-root path**,
not the server's filesystem path; mounting `192.168.0.65:/srv/nas/...` over v4
does not work. On this kernel `/proc/fs/nfsd/exports` stays empty even while
`nfsd` serves; check with `rpcinfo -p` (NFS v4, TCP 2049) and an actual client
mount instead.

## Longhorn backup target

[`cluster/longhorn/backup/`](../cluster/longhorn/backup/) holds one
`BackupTarget` and two `RecurringJob`s. Argo applies them with the rest of
Longhorn once merged (`recurse: true` on the Application, because a plain
directory source does not descend into subdirectories).

| Resource | Setting |
|---|---|
| `BackupTarget/default` | `nfs://192.168.0.65:/longhorn-backups`, no credential secret (NFSv4.1 + `sec=sys`), poll 5m |
| `RecurringJob/backup-daily` | 03:00, task `backup`, group `default`, retain 7 |
| `RecurringJob/snapshot-daily` | 02:00, task `snapshot`, group `default`, retain 3 |

All five volumes already carry `recurring-job-group.longhorn.io/default:
enabled`, and new volumes inherit the group from the StorageClass, so the jobs
cover the cluster without per-volume annotation.

The first pass, 2026-12-07, took a snapshot and backup of every volume:

| Volume | Size | Backup |
|---|---:|---:|
| `prometheus-server` | 10 GiB | 455 MB |
| `mysite-content` (RWX) | 1 GiB | 82 MB |
| `prometheus-alertmanager` | 2 GiB | 132 MB |
| `grafana` | 10 GiB | 8.2 GB |
| `traefik` | 128 MiB | 36 MB |

All reached `Completed` with `Available: true` on the target, and the files are
in `/srv/nas/longhorn-backups/backupstore/`. Longhorn backups are incremental at
the block level, so later runs store only changed blocks; the daily size is not
the full table above.

The restore path was tested, not assumed. A volume was created from the
`traefik` backup, attached to `kube1`, mounted read-only, and
`sha256sum acme.json` matched the live volume byte for byte; the test volume was
then detached and deleted. A backup that lists as `Completed` but cannot be
mounted is not a backup.

**This is not an offsite copy.** The target is on the same RAID5 as the NAS
data, in the same room as the cluster. It protects against deleting a PVC,
losing a Pi's SSD, or a bad upgrade — not against losing the array, the shelf,
or the house.

## Monitoring

[`scripts/md-array-health.sh`](../scripts/md-array-health.sh) runs as
`md-array-health.service` and checks `/dev/md127` every 5 minutes. It covers
more than rebuild progress:

- rebuild, resync, reshape, check and repair progress, speed and ETA, with a
  stall warning after three checks (~15 min) without movement;
- a degraded array, missing members, and members marked `faulty` or `removed`;
- SMART overall health, `Current_Pending_Sector`, `Offline_Uncorrectable`,
  `Reallocated_Sector_Ct` and `UDMA_CRC_Error_Count` on every member drive;
- drive temperature, warning at **45 °C** and clearing at 42 °C, so a drive
  hovering at the limit does not flap.

Alerts go to ntfy, the same topic Alertmanager uses. Each problem is sent once,
re-sent only after six hours or when its detail changes, and followed by a
single "alert cleared" notification when it resolves. The topic URL is read
from `/etc/md-array-health/ntfy-url` (`root:root 0600`), copied from the
`alertmanager-ntfy` secret in `monitoring`; the script never logs it. If the
topic is ever rotated, update both the secret and this file.

The service starts at boot and keeps watching after the rebuild. That is the
point: a drive that fails a month later should page, not wait for someone to
read `/proc/mdstat`.

```bash
systemctl status md-array-health
tail -f /var/log/md-array-health.log
sudo md-array-health --once /dev/md127   # one check; exit 1 if anything is active
```

Install or update it from the repo:

```bash
sudo install -m 0755 scripts/md-array-health.sh /usr/local/bin/md-array-health
sudo install -m 0644 scripts/md-array-health.service /etc/systemd/system/
sudo install -d -m 0700 /etc/md-array-health
kubectl -n monitoring get secret alertmanager-ntfy \
  -o go-template='{{.data.url | base64decode}}' \
  | sudo tee /etc/md-array-health/ntfy-url >/dev/null
sudo chmod 600 /etc/md-array-health/ntfy-url
sudo systemctl daemon-reload && sudo systemctl enable --now md-array-health
```

Tuning is by environment variable: `TEMP_LIMIT`, `TEMP_CLEAR`, `STALL_LIMIT`,
`RENOTIFY`, `PENDING_LIMIT`, `REALLOC_LIMIT`, `CRC_LIMIT`, `SMART=0`, and
`WATCH_DISKS` for drives outside the array. Runtime state and the last rebuild
position live in `/var/lib/md-array-health/`, so a restart neither re-alerts nor
loses its place. The log rotates itself at 5 MB.

[`scripts/kube5-drive-health.sh`](../scripts/kube5-drive-health.sh) prints the
serial map, SMART health, temperatures, non-zero error counters and md state in
one read-only pass.

Prometheus node-exporter still provides CPU, memory and block-device metrics;
the monitor is the paging path for the array itself.

## Pending

- **An offsite copy of anything irreplaceable.** The Longhorn target is on the
  same array as the NAS data; it is a rollback point, not disaster recovery.
  The `/dev/sdb2` reference disk now duplicates what `/srv/nas` holds — keep it
  shelved until an offsite copy exists; it is the only independent second copy.

- **Drive temperatures under sustained NAS load.** The idle baselines are in
  [hardware.md](hardware.md). The two long passes so far — the three-hour
  verification read (24–28 °C) and the 93 GB merge write (26–27 °C) — stayed
  far below the 45 °C warning threshold; a full backup-day write cycle has not
  been watched yet.

- **kube5 drive and array health in Prometheus** (tracked in
  [action-items.md](action-items.md)). The ntfy monitor is the paging path; the
  dashboards still do not show this node's SMART or `md` state.

## Safety rules

- Never give `md127` or the HDDs to Longhorn. Keep `allowScheduling: false` on
  the kube5 node and its `usb-boot` disk.
- Keep Longhorn off the USB boot flash; it is not a data disk.
- Do not blindly `mdadm --assemble` or recreate the array. Read the metadata,
  back up the superblock heads, and keep the first pass read-only.
- Keep drives below 45 °C. PLA printed parts soften around 55–60 °C, and the
  drive's own reliability falls off well before that.
- Keep an offsite copy of anything irreplaceable. RAID5 tolerates one drive, not
  a house.
