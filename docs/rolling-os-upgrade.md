# Rolling OS upgrade: kube1–kube4 and dflake-nettop

**Status: executed 2026-12-01/02 — every node is on `7.0.0-1024-raspi`
(`dflake-nettop` on its own x86_64 kernel), k3s `v1.36.6+k3s1` throughout.**
This is the procedure to follow for the next patch cycle. It is written to be
run one node at a time, with a hard gate between nodes, and it includes the two
traps that bit us the first time: the Longhorn replica rebuild storm and the
missing NFS NetworkPolicy.

Nothing here changes the cluster's shape. Only the OS packages and kernel move;
Longhorn volume data, k3s objects, and the `192.168.0.201` VIP stay put.

## 1. Scope and order

| # | Node | Role | Why this position |
|---|---|---|---|
| 1 | `kube4` | worker, no attached volumes at the start | least storage to move |
| 2 | `kube2` | worker | no ingress; RWO volumes detach cleanly |
| 3 | `kube3` | worker; hosts the `share-manager` when present | exercises the RWX move mid-run |
| 4 | `kube1` | worker; **Traefik ingress + four attached volumes** | its reboot is the only worker ingress blip, so it goes last |
| 5 | `dflake-nettop` | **only control plane** (kine/SQLite) | reboot takes the API down ~2–3 min; do it with no other changes in flight |

Workers first, control plane last. Within the workers, start with the node
holding the least attached storage and finish with the one holding ingress.
Do not reorder `kube1` earlier to "get it over with": Traefik lives there and
the VIP will be dark until it reschedules.

Expected time per Pi: drain ~30 s, `apt upgrade` ~40–60 s, reboot ~2–3 min.
Keep each node down for **less than 10 minutes**, because Longhorn's
`replica-replenishment-wait-interval` is 600 s: after that it may delete the
down node's replicas and rebuild from scratch.

## 2. Invariants

- **One node at a time.** The next drain waits for the gate in §4.
- **Never** use `kubectl drain --force`, `--disable-eviction`, or delete an
  `instance-manager` PDB. The drain legitimately retries on that PDB while the
  attached volumes detach; let it.
- **Do not wait for a full replica rebuild before rebooting the node you just
  drained.** Wait for pods and the site to be back, then reboot. "All volumes
  `healthy`" is the gate before the *next node*, not before this reboot.
- **Land GitOps changes in `dev` before they are needed.** Argo CD tracks `dev`
  with `selfHeal` and `prune`; a live `kubectl apply` is reverted at the next
  sync, and an unmanaged object can be pruned. The NFS policy in §3.3 is the
  example.

## 3. Pre-flight (once, before the first node)

### 3.1 Cluster settings and DNS

```bash
export KUBECONFIG=~/.kube/config-dramble-k3s
kubectl config current-context

kubectl -n longhorn-system get settings.longhorn.io \
  node-drain-policy \
  node-down-pod-deletion-policy \
  replica-replenishment-wait-interval \
  concurrent-replica-rebuild-per-node-limit
```

Expected values:

```
node-drain-policy=block-if-contains-last-replica
node-down-pod-deletion-policy=do-nothing
replica-replenishment-wait-interval=600
concurrent-replica-rebuild-per-node-limit=5
```

CoreDNS should have two replicas during the window so a node drain cannot take
DNS down:

```bash
kubectl -n kube-system get deploy coredns
kubectl -n kube-system scale deploy coredns --replicas=2   # if it is 1
```

### 3.2 Datastore snapshot and off-host copy

The five Longhorn volumes have no off-cluster backup. The kine datastore is the
only record that binds them to the cluster, so take a fresh snapshot even though
the daily cron already ran. **Run these on `dflake-nettop`**:

```bash
cd /home/dflake/github.com/raspberry-pi-dramble
sudo ./scripts/stage-k3s-snapshot.sh --dry-run
sudo ./scripts/stage-k3s-snapshot.sh

./scripts/backup-nettop.sh --preflight
./scripts/backup-nettop.sh
```

`stage-k3s-snapshot.sh` uses SQLite's online backup API, so k3s keeps running.
`backup-nettop.sh` ships the staged tree to the workstation and verifies the
hash before clearing the `READY` marker.

Verify the newest archive on the **workstation** before touching nettop:

```bash
ls -lt ~/.kube/dramble-backup/nettop/ | head
A=$(ls -t ~/.kube/dramble-backup/nettop/k3s-*.tar.gz | head -1)
mkdir -p /tmp/k3s-check && tar -xzf "$A" -C /tmp/k3s-check ./db/state.db
sqlite3 /tmp/k3s-check/db/state.db 'pragma integrity_check;'
sqlite3 /tmp/k3s-check/db/state.db 'select count(*) from kine;'
```

`integrity_check` must print `ok` and the row count must be non-zero. Keep the
archive path handy; it is the rollback for the nettop step.

### 3.3 RWX / NFS NetworkPolicy check

This is the one that caused a 20-minute `devinflake.com` outage. Longhorn's
`nsmounter` performs an RWX mount **inside the host network namespace**, so the
NFS client sources from the node's flannel.1 address (`10.42.<node>.0`), not its
LAN IP, and cross-namespace consumers connect from arbitrary pod IPs. The
namespace-wide allow-list admits neither.

The cluster should carry a scoped, additive policy:

```bash
kubectl -n longhorn-system get networkpolicy allow-share-manager-nfs -o yaml
```

It must allow TCP/2049 to `longhorn.io/component=share-manager` from
`10.42.0.0/16`. If it is missing, apply the git version of
`cluster/networkpolicies/share-manager-nfs.yaml` (PR #103) and let Argo sync
**before** draining any node that hosts a share-manager. The manifest, if it
must be restored by hand in an emergency:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-share-manager-nfs
  namespace: longhorn-system
spec:
  podSelector:
    matchLabels:
      longhorn.io/component: share-manager
  policyTypes: [Ingress]
  ingress:
    - from:
        - ipBlock: {cidr: 10.42.0.0/16}
        - ipBlock: {cidr: 192.168.0.0/24}
      ports:
        - {protocol: TCP, port: 2049}
```

> Testing NFS from the share-manager's **own** node proves nothing: kube-router
> accepts `--src-type LOCAL` before the policy chain, so a same-node mount
> succeeds even while every other node is reset. Test from a different node, or
> simply confirm that an RWX consumer reschedules and mounts.

Also confirm the current share-manager and its consumer are healthy:

```bash
kubectl -n longhorn-system get pods -o wide | grep share-manager
kubectl -n mysite-nginx get pods -o wide
```

### 3.4 Per-node apt preflight

For each Pi before its turn:

```bash
NODE=kube4
ssh "$NODE" '
  echo "running:   $(uname -r)"
  echo "installed: $(dpkg -l linux-image-raspi | awk "/^ii/{print \$3}")"
  echo "holds:     $(apt-mark showhold | tr "\n" " ")"
  sudo dpkg --audit
  df -h /
  systemctl is-active unattended-upgrades
  systemctl list-timers "apt-daily*"
  grep -R "^[^#]*Automatic-Reboot" /etc/apt/apt.conf.d/
'
```

Requirements: the new kernel is already installed (or will be by `apt upgrade`),
no apt holds, `dpkg --audit` silent, root filesystem with plenty of free space,
and unattended-upgrades not configured to reboot under you.

## 4. The gate (run before every node)

All four checks must pass. The first two exit non-zero on failure.

```bash
export KUBECONFIG=~/.kube/config-dramble-k3s

kubectl -n longhorn-system get volumes.longhorn.io -o json \
  | jq -e 'all(.items[]; .status.robustness=="healthy")' >/dev/null \
  && echo VOLUMES_OK

kubectl -n argocd get applications -o json \
  | jq -e 'all(.items[]; .status.sync.status=="Synced"
                    and .status.health.status=="Healthy")' >/dev/null \
  && echo ARGO_OK

kubectl get nodes
kubectl get pods -A --no-headers \
  | awk '{split($3,a,"/"); if (a[1]!=a[2] && $4!="Completed") print}'

for h in devinflake.com blog.devinflake.com grafana.devinflake.com; do
  printf '%-28s ' "$h"
  curl -s -o /dev/null -w '%{http_code}\n' --max-time 8 \
    --resolve "$h:443:192.168.0.201" "https://$h/"
done
```

Expected HTTP: `200`, `200`, `302`. A `000` means the VIP has no ready
endpoints — stop and fix that before draining anything else.

## 5. Worker procedure (kube1–kube4)

### 5.1 Drain

```bash
NODE=kube4

kubectl cordon "$NODE"
kubectl drain "$NODE" \
  --ignore-daemonsets --delete-emptydir-data --timeout=900s
```

Two things are normal and must not be "fixed":

- `Cannot evict pod ... instance-manager-...: would violate the pod's
  disruption budget (will retry after 5s)`. The drain is waiting for the
  attached volumes to detach. It clears in seconds to a couple of minutes.
- Volumes report `degraded` while the node is drained. That is one replica
  offline; Longhorn rebuilds when a node with no replicas (or a returning node)
  has capacity.

Before rebooting, confirm the workloads that must serve have moved and the site
is up:

```bash
kubectl get pods -A -o wide | grep -v Running
kubectl -n traefik get pods          # 1/1 somewhere other than $NODE
curl -s -o /dev/null -w '%{http_code}\n' \
  --resolve devinflake.com:443:192.168.0.201 https://devinflake.com/
```

### 5.2 Upgrade

```bash
ssh "$NODE" '
  set -e
  sudo apt update
  sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt upgrade -y
  sudo dpkg --audit
  echo "installed: $(dpkg -l linux-image-raspi | awk "/^ii/{print \$3}")"
  echo "running:   $(uname -r)"
'
```

`NEEDRESTART_MODE=a` restarts services whose libraries changed without a prompt;
the reboot handles the kernel.

### 5.3 Reboot and verify

```bash
ssh "$NODE" 'sudo reboot'
# wait for SSH to drop and return (usually 2–3 min)
kubectl wait --for=condition=Ready "node/$NODE" --timeout=300s
kubectl uncordon "$NODE"

ssh "$NODE" 'uname -r; systemctl is-active k3s-agent iscsid'
kubectl get node "$NODE"
kubectl -n longhorn-system get nodes.longhorn.io "$NODE"
kubectl -n longhorn-system get volumes.longhorn.io
```

The node is done when the kernel is the new one, `k3s-agent` and `iscsid` are
`active`, the Longhorn node reports `Ready=True/Schedulable=True`, and volumes
return to `healthy`. Run §4 again before the next node.

## 6. Control plane (`dflake-nettop`), run locally

There is no SSH or SCP path to nettop from the workstation; run these on the
machine itself. This is the only step where the Kubernetes API goes away.

1. **Snapshot and ship** — §3.2, and verify the archive. This is the rollback.
2. **Preflight** — `df -h /`, `sudo dpkg --audit`, `apt-mark showhold`.
3. **Announce the window.** Pods keep serving; the API is down ~2–3 min and
   Argo pauses. MetalLB may move the VIP briefly.
4. **Upgrade and reboot:**

   ```bash
   sudo apt update
   sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt upgrade -y
   sudo dpkg --audit
   sudo reboot
   ```

5. **Wait for the API from the workstation:**

   ```bash
   until kubectl get --raw='/readyz' >/dev/null 2>&1; do
     printf '.'; sleep 5
   done
   echo ' API ready'
   kubectl get nodes
   ```

6. **Verify** — kernel on nettop, all five nodes `Ready`, every volume
   `healthy`, Argo all `Synced/Healthy`, the HTTP matrix in §4, and CoreDNS
   still has two replicas.

If nettop does not return within ~10 minutes, use its console. The datastore
snapshot is the recovery set; restoring it is the procedure in
[control-plane-migration-nettop.md](control-plane-migration-nettop.md)
(`SKIP_START`/`SKIP_ENABLE`, restore `server/` before first boot). Do not wipe
`/var/lib/rancher/k3s` on a hunch.

## 7. Exit criteria

- Five nodes `Ready`, none cordoned; all Pis on the expected kernel, nettop on
  its expected kernel.
- Every Longhorn node `Ready/Schedulable`; all volumes `healthy`.
- Argo CD: every Application `Synced/Healthy`.
- No pod is unready except completed Job pods.
- HTTP: `devinflake.com` 200, `www.devinflake.com` 200, `flakeman2.com` 200,
  `blog.devinflake.com` 200, `grafana.devinflake.com` 302,
  `argocd.devinflake.com` 200, `blog.devinflake.com/post/api/healthz` 200.
  `prometheus`, `longhorn`, and `traefik` hostnames return 401 (basic auth).
- 24-hour soak: no node blips, no volume leaves `healthy`, no unexpected pod
  restarts, `kubectl top nodes` sane.

## 8. Troubleshooting

### 8.1 A node does not return after reboot

Check, in order:

```bash
ping -c2 "$NODE"
ip neigh show <node-ip>            # INCOMPLETE/FAILED = not on the network
ssh -o ConnectTimeout=5 "$NODE" 'uname -r'
```

If ping fails and ARP is incomplete, the node is not booting; nothing on the
network can fix it. **Power-cycle it** (unplug, wait 10 s, replug) and wait three
minutes. In this cluster that was the fix once: `kube3` rebooted into the new
kernel and simply did not come back until the power was cycled.

If it still does not return, attach HDMI + keyboard and read the console. Check
for a kernel panic, a missing initramfs, or an `fsck` prompt. Ubuntu on the Pi
boots through GRUB: if the new kernel is the problem, select the previous
`7.0.0-*-raspi` entry at the GRUB menu and boot that, then report the
regression. Do not drain another node while one is down — you are already at
reduced capacity.

### 8.2 Longhorn I/O storm after a node leaves

Symptom set seen on 2026-12-01, most of a minute after a node dropped:

```
load average 20+ with most tasks in D state, kubelet stops posting status
EXT4-fs error (device sdX): Detected aborted journal
I/O error, dev sdX, sector ...            # sdX = a Longhorn virtual device
Buffer I/O error on dev sdX, lost sync page write
instance-manager-... recreated, volumes detach and re-attach
pods restart; Traefik and the VIP go dark for a few minutes
```

`sdX` here is the Longhorn block device, not the physical disk. Confirm the root
disk is clean before worrying:

```bash
ssh "$NODE" 'sudo dmesg -T | grep -iE "I/O error|EXT4-fs error" | tail'
ssh "$NODE" 'lsblk -o NAME,SIZE,TYPE,MOUNTPOINT'
```

What to do: **wait.** Do not delete instance-manager pods, do not force-detach
volumes, do not delete PDBs. When the rebuild I/O subsides the instance-manager
restarts, the volumes re-attach, and the filesystems replay their journals. Then
verify data at the application level (Prometheus starts and scrapes, Grafana
logs in, the RWX site returns 200).

What prevents it next time: drain the node first so its disk is idle before the
reboot, keep rebuilds off the node being worked on, wait for `healthy` before the
next node, and leave the busiest node (`kube1`: ingress + four volumes) last.

### 8.3 RWX mounts fail after a drain

A pod stuck in `ContainerCreating` with
`mount.nfs: Connection refused for 10.43.x.x:2049` is the §3.3 policy gap, not a
dead share-manager. Confirm the share-manager pod is `Running` and the volume is
`attached`, then apply/verify `allow-share-manager-nfs`. Re-check from a
different node, not the share-manager's own node.

### 8.4 A volume is `degraded` while it rebuilds

Expected. `degraded` with a rebuild in progress is healthy data at lower
redundancy. Watch it with:

```bash
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n longhorn-system get engines.longhorn.io -o json \
  | jq -r '.items[] | "\(.metadata.name) \(.status.replicaModeMap)"'
```

`WO` (write-only) on the new replica means the rebuild is running. Intervene only
if it is stuck for tens of minutes with no progress.

## 9. What the 2026-12-01 run taught us

- A node that leaves for more than a few minutes turns into a rebuild storm on
  the survivors. That is what stalled `kube1` and aborted its volume journals;
  it was not a bad disk and it recovered once the rebuild finished.
- The kernel boot failure was per-node, not per-kernel: `kube2` and `kube4`
  booted the same `7.0.0-1024-raspi` fine. `kube3` needed a physical power
  cycle. Always have physical access before starting.
- Argo `Progressing` on `prometheus` while a node is down is only the
  node-exporter DaemonSet: a stale pod on the NotReady node. It clears when the
  node returns; do not chase it.
- The NFS NetworkPolicy gap was invisible for nine days because the existing NFS
  session predated the policy. It only appeared when a drain forced a new mount.
  Check it before every drain, not just when the site breaks.

## Appendix A — command summary

```bash
# Gate
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n argocd get applications
kubectl get nodes

# Per Pi
NODE=kube4
kubectl cordon "$NODE"
kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout=900s
ssh "$NODE" 'sudo apt update && sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt upgrade -y'
ssh "$NODE" 'sudo reboot'
kubectl wait --for=condition=Ready "node/$NODE" --timeout=300s
kubectl uncordon "$NODE"

# Nettop (on the machine)
sudo ./scripts/stage-k3s-snapshot.sh
./scripts/backup-nettop.sh
sudo apt update && sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt upgrade -y
sudo reboot
```

## Appendix B — related runbooks

- [control-plane-migration-nettop.md](control-plane-migration-nettop.md) —
  datastore restore, nettop topology, rollback.
- [upgrade.md](upgrade.md) — component/Kubernetes version upgrades and rebuild.
- [redeploy.md](redeploy.md) — bare-metal rebuild and post-install verification.
- [architecture.md](architecture.md) — node roles, storage, taints, add-ons.
- [action-items.md](action-items.md) — known single points of failure.
