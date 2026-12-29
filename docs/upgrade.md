# Upgrade plan

**Status (2026-11-16): DONE — the rebuild path was executed and A4 met.**

| Phase | When | Result |
|---|---|---|
| **A0** preserve + gate | 2026-11-14 | mysite tarball byte-identical to git, `acme.json`, rotated `authsecret`/`grafana` off-repo at `0600`, host state, tools — gate passed **before** the wipe, which mattered because there was no rollback |
| **A1** retarget the repo | 2026-11-14 | PRs #8/#9/#12; `pluto` (no APIs removed by 1.36) and `kubeconform` clean |
| **A2** reimage + rebuild | 2026-11-15 | all four disks wiped → Ubuntu Server 26.04.1 LTS, then k3s `v1.36.6+k3s1`, MetalLB `0.16.2`, Longhorn `1.13.0`, Traefik `42.4.0`, Prometheus `29.47.2`, Grafana `14.4.1` |
| **A3** restore + verify | 2026-11-16 | content restored byte-identical; certificates re-issued for all 11 hostnames then in service once the router returned to `.201` (14 today) |
| **A4** exit criteria | 2026-11-16 | all six criteria met — see [cluster-status.md](cluster-status.md) for the post-rebuild snapshot **and the rebuild history**, including the five defects the rebuild surfaced |

Version data was checked on 2026-11-14; the pins above are what the rebuild
installed, and Traefik (`42.4.1`) and Grafana (`14.5.0`) were bumped again on
2026-11-18 — [cluster-status.md](cluster-status.md) is the current inventory.
All follow-ups are now complete: the Park-Your-Domain rotation
([secrets.md](secrets.md#rotation-decisions-2026-11-14)) and host tuning
([action-items.md](action-items.md) item 16) landed on 2026-11-16, and Argo CD
phases 1–4 ([gitops.md](gitops.md)) were finished on 2026-11-21.

This page covers every component, the order, the gates between steps, and the
choice between upgrading in place and rebuilding. Argo CD adoption is sequenced
after this work; see [gitops.md](gitops.md).

The rebuild below is history. The hop it was gating — k3s `v1.37.3+k3s1`,
needed for kagent 1.0's Agent Substrate — was **executed 2026-12-15**:
Longhorn 1.13.1 first, then the server and five agents one at a time, all five
volumes healthy throughout. The record is in
[Next hop: Kubernetes 1.37](#next-hop-kubernetes-137-executed-2026-12-15) at
the bottom of this page.

## Target versions

| Component | Live | Target | Constraint |
|---|---|---|---|
| k3s / Kubernetes | `v1.22.5+k3s1` | `v1.36.6+k3s1` | Newest minor tested by both Longhorn 1.13 (`1.33–1.36`) and Argo CD 3.6 (`1.34–1.37`); `1.36.6` was current on 2026-11-14 |
| Longhorn | `1.2.3` | `1.13.0` | Tested on k8s 1.33–1.36 |
| MetalLB | `0.11.0` | `0.16.2` (vendored native manifest) | CRD-based configuration since 0.13; no Helm chart needed |
| Traefik | `2.5.6`, chart `10.9.1` | `3.7.19`, chart `42.4.1` | Chart requires k8s ≥ 1.30; its values schema rejects unknown keys |
| Prometheus | `2.31.1`, chart `15.1.3` | `3.16.0`, chart `29.47.2` | Chart requires a current k8s minor |
| Grafana | `8.3.5`, chart `6.21.4` | `13.3.1`, chart `14.5.0` | Chart moved to the `grafana-community` Helm repo after 2026-01-30; `grafana.github.io` serves a frozen, deprecated 10.5.x line |
| metrics-server | `0.5.0` | k3s-bundled | Nothing to install; confirm `kubectl top` afterwards |
| CoreDNS | `1.8.4` | k3s bundled | Do not manage separately |
| Argo CD | — | `3.6.x` | Install after k8s reaches ≥ 1.34 |

These are the exact versions pinned in `scripts/install-server.sh` and
`scripts/install-addons.sh`; bump them together, re-running `pluto` and
`kubeconform` and re-rendering the charts, so the next rebuild stays
reproducible.

## Decision: in place or rebuild

**In place** means 14 Kubernetes minor hops (1.22 → 1.36), and Longhorn documents
one-minor-at-a-time upgrades, so 11 more hops (1.2 → 1.13) — roughly 25 upgrade
events, each with a drain, a replica rebuild, and a verification gate.

**Rebuild** means fresh installs on the target versions and restoring the small
amount of state that matters. The cluster's persistent state is mostly
disposable:

| Volume | Size | Contents | Keep? |
|---|---|---|---|
| `mysite-nginx/mysite-content` | 1 GiB | Website content | **Yes — back up** |
| `traefik/traefik` | 128 MiB | `acme.json` | Optional — re-issuing is safe |
| `monitoring/grafana` | 10 GiB | Grafana DB | No — dashboards now provisioned from git (item 7) |
| `monitoring/prometheus-server` | 8 GiB | 15 days of metrics | No |
| `monitoring/prometheus-alertmanager` | 2 GiB | Silences | No |

**Recommendation: rebuild.** The only irreplaceable data is one gigabyte of
website content, the stack had no backup target at the time (kube5 provides one
since 2026-12-07, which removes this argument's edge for any future hop), and
in-place Longhorn had no
rollback path anyway — and a rebuild exercises
[redeploy.md](redeploy.md) end to end. In-place only wins if you need to keep the
Prometheus history and the current control-plane state. Roughly: one day of work
for the rebuild versus several supervised sessions plus replica rebuilds for the
in-place path.

The rest of this page gives both paths. Use the same verification gates either
way; the rebuild is Path A because it is the recommendation.

## Path A — rebuild (recommended)

### A0. Preserve what exists

```bash
export KUBECONFIG=~/.kube/config-dramble-k3s
umask 077

# Website content — the only irreplaceable data. It is already byte-identical
# to cluster/workloads/mysite/content/, but keep a tarball anyway.
kubectl -n mysite-nginx exec deploy/mysite-nginx -- \
  tar czf - -C /usr/share/nginx/html . > "mysite-content-$(date +%F).tgz"
ls -lh mysite-content-*.tgz
diff <(kubectl -n mysite-nginx exec deploy/mysite-nginx -- ls -1 /usr/share/nginx/html | sort) \
     <(ls -1 cluster/workloads/mysite/content | sort)

# ACME state (optional; re-issuing 6 certificates is within Let's Encrypt limits)
kubectl -n traefik exec deploy/traefik -- cat /data/acme.json > acme.json
```

**Secrets — rotated, not restored.** `authsecret` and `grafana` were
regenerated on 2026-11-14; the new values exist only in the off-repo export
directory (`0600`), alongside `acme.json`. The Park-Your-Domain passwords were
rotated at the provider on 2026-11-16, and the live CronJobs read
`dyn-dns-credentials` via `secretKeyRef` — no password appears in a command.
The k3s join token and the kubeconfig regenerate themselves during the rebuild.

**Gate: there is no rollback.** All four disks are wiped, so the moment A2
starts the old cluster is gone for good. Do not start it until every one of
these is true:

- the `mysite-content` tarball exists, is over 0 bytes, and its file list
  matches `cluster/workloads/mysite/content/`
- the rotated `authsecret` and `grafana` values are recorded somewhere you can
  read them afterwards — they exist nowhere else
- the DDNS rotation is sequenced: rotate at Park-Your-Domain **immediately
  after the reimage**, before `dyn-dns-credentials` is created — with **one
  password per domain** (Namecheap enforces unique passwords, so the Secret
  carries two keys) — see
  [secrets.md](secrets.md#rotation-decisions-2026-11-14)
- `acme.json` is saved, or you have accepted re-issuing all six certificates
- host state is written down in [hardware.md](hardware.md): node addresses,
  `/etc/hosts`, and the router's reserved `192.168.0.201–.250` range
- `kubectl`, `helm`, `kubeconform` and `pluto` are installed on this workstation

Nothing in that list goes into the repository.

### A1. Prepare the target state in git — **done, 2026-11-14**

All five items landed on `dev` and were validated with
`pluto detect-files -d cluster/ --target-versions k8s=v1.36.0` (no deprecated
APIs) and `kubeconform` (0 invalid, 0 errors, on both the manifests and the
`helm template` output for all three charts):

1. `K3S_VERSION` → `v1.36.6+k3s1` in `scripts/install-server.sh` and
   `scripts/install-agent.sh`.
2. `cluster/metallb/metallb-v0.11.0.yaml` replaced by `metallb-v0.16.2.yaml`;
   `cluster/metallb/config.yaml` converted from the `ConfigMap` to
   `IPAddressPool` + `L2Advertisement` (see below).
3. `cluster/traefik/values.yaml` rewritten for chart `42.4.0` — the chart's
   `values.schema.json` sets `additionalProperties: false`, so `logs:` became
   `log:`/`accessLog:` and `service.type` became `service.spec.type` — and the
   CRs changed from `traefik.containo.us/v1alpha1` to `traefik.io/v1alpha1`.
4. Grafana values updated for chart `14.4.1` (app `13.3.1`) from the
   `grafana-community` repo, and the Prometheus chart to `29.47.2`. There is no
   metrics-server manifest: k3s bundles it.
5. `pluto` and `kubeconform` run over `cluster/` and over the rendered Helm
   output.

### A2. Rebuild the nodes — done, 2026-11-15

Follow [redeploy.md](redeploy.md). The additions specific to this upgrade:

```bash
# on each node, as root, if it is not being reimaged
/usr/local/bin/k3s-uninstall.sh        # server (kube1)
/usr/local/bin/k3s-agent-uninstall.sh  # agents

# always, before the node joins the new cluster
sudo rm -rf /var/lib/longhorn
```

Do not reuse Longhorn disks written by `1.2.3`; a fresh install with a clean
`/var/lib/longhorn` avoids mixing volume formats.

### A3. Restore and verify — done, 2026-11-16

- Create namespaces, Secrets (rotated), Longhorn, MetalLB, Traefik, monitoring.
- Restore the website content once the `mysite-content` PVC is bound and the pod
  is running:

  ```bash
  kubectl -n mysite-nginx exec -i deploy/mysite-nginx -- \
    tar xzf - -C /usr/share/nginx/html < mysite-content-2026-11-14.tgz
  ```

- Prefer letting Traefik re-issue certificates over restoring `acme.json`; keep
  the file as a fallback until HTTPS is confirmed.
- **There is no rollback.** The four disks were wiped in A2, so if the new
  cluster fails you fix forward from the A0 artifacts — there is no old cluster
  to boot back into.

### A4. Exit criteria — met, 2026-11-16

- 4/4 nodes `Ready`; the server reports `v1.36.6+k3s1` and your `kubectl` is
  within one minor of it.
- All five PVCs `Bound`, all Longhorn volumes `healthy`, 3 replicas each.
- `devinflake.com`, `blog.devinflake.com`, `grafana.devinflake.com` return valid
  certificates; `whoami` reachable at `192.168.0.201`.
- Prometheus has targets and no down endpoints; DNS CronJobs complete.
- Docs and manifests updated to the new versions; `docs/cluster-status.md`
  re-snapshotted.

## Path B — in place

Only if the Prometheus history or control-plane state must survive. Every gate
below is mandatory; do not batch hops.

### B0. Safety net

- Confirm the Longhorn backup target is configured and take one backup of every
  volume. Since 2026-12-07 `BackupTarget/default` is kube5's NFS export and
  `backup-daily` runs at 03:00; the check is that the latest backup of every
  volume is `Completed`. Longhorn cannot be downgraded, so this is the only
  storage rollback.
- Copy `/var/lib/rancher/k3s/server/db/` and the join token off kube1.
- Take the same artifact backups as A0.
- Schedule maintenance: one minor per session, ~30–60 minutes per hop plus
  replica rebuild time. Do not start a hop without time to finish it.

### B1. Preflight (before every hop)

```bash
kubectl get nodes
kubectl -n longhorn-system get volumes.longhorn.io \
  -o custom-columns='NAME:.metadata.name,STATE:.status.state,ROBUSTNESS:.status.robustness'
pluto detect-all-in-cluster -o wide     # removed APIs before the next minor
kubectl -n longhorn-system get nodes.longhorn.io -o wide
```

Every volume must be `attached`/`healthy` and every node `Ready` before starting.

### B2. Longhorn and Kubernetes, in lockstep

Longhorn has documented one-minor-at-a-time upgrades since 1.5; apply the same
rule below 1.5. The rule for the whole path: **the next k3s minor must be inside
the tested range of the Longhorn version currently installed.** If it is not,
upgrade Longhorn first.

Verified anchors (not the full path):

| Longhorn | Tested k8s |
|---|---|
| 1.9.2 | 1.31–1.33 |
| 1.10.2 | 1.30–1.33 |
| 1.11.3 | 1.34–1.36 |
| 1.12.x, 1.13.x | 1.33–1.36 |
| 1.13.1 | 1.34–1.37 |

The `1.13.1` row is derived from its own release notes, which publish no
matrix: the floor is the notes' bold warning ("Ensure that your cluster is
running Kubernetes v1.34 or later before upgrading"), and the ceiling is the
explicit Kubernetes v1.37 handling in the #14216 backport. If Longhorn later
publishes a narrower statement, fix this row before the k3s hop —
`max_k8s_for_longhorn` parses it, and this edit is what unblocks the k3s pin.

Check the archived support matrix for 1.2–1.8 before each early hop. Upgrade
Longhorn with the manifest method it was installed with — do not switch to Helm
mid-upgrade. Current versions are vendored in `cluster/longhorn/`; for a new
one, fetch it there, review the `kubectl diff`, and open that diff as the
upgrade PR.

```bash
# historical example: an early 1.3.x hop, when the manifest was fetched live
kubectl apply -f https://raw.githubusercontent.com/longhorn/longhorn/v1.3.x/deploy/longhorn.yaml
kubectl -n longhorn-system rollout status ds/longhorn-manager --timeout=15m
kubectl -n longhorn-system get volumes.longhorn.io   # wait for healthy
```

Then the Kubernetes hop, server first:

```bash
# dflake-nettop, during a window: the API is unavailable while the server restarts
curl -sfL https://get.k3s.io | \
  INSTALL_K3S_VERSION=v1.23.x+k3s1 \
  INSTALL_K3S_EXEC="server --disable servicelb --disable local-storage --disable traefik" \
  sh -

# each agent, one at a time
kubectl drain kube2 --ignore-daemonsets --delete-emptydir-data --timeout=10m
# on kube2:
curl -sfL https://get.k3s.io | \
  INSTALL_K3S_VERSION=v1.23.x+k3s1 \
  K3S_URL=https://192.168.0.44:6443 K3S_TOKEN=... \
  INSTALL_K3S_EXEC="agent" sh -
kubectl uncordon kube2
kubectl -n longhorn-system get volumes.longhorn.io   # healthy before the next node
```

Expect Longhorn replica rebuilds after each drain; on SD-card/USB storage this is
the slow part. Never drain a second node until replicas are `running` again.

### B3. Component migrations, in this order

**MetalLB — before k8s 1.25.** The vendored 0.11 manifest contains
`policy/v1beta1` PodSecurityPolicy objects, removed in 1.25. Upgrade to 0.13+
while the cluster is still on 1.24 or earlier, convert the ConfigMap to CRDs,
then move to 0.16.2:

```yaml
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata: { name: default, namespace: metallb-system }
spec:
  addresses: ["192.168.0.201-192.168.0.250"]
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata: { name: default, namespace: metallb-system }
spec:
  ipAddressPools: ["default"]
```

Pin the Traefik Service to `192.168.0.201` with the
`metallb.universe.tf/loadBalancerIPs` annotation so a reinstall cannot take a
different address. Delete the old `config` ConfigMap after the CRDs are serving.

**Traefik — staged, last.** 2.5.6 → 2.10 (the first 2.x release that serves both
API groups) → 2.11 → 3.7. Rewrite the CRs to `traefik.io/v1alpha1` while on 2.10,
then install chart `42.x` once k8s is ≥ 1.30. Chart 10 and chart 42 share almost
no values schema: render the new values from scratch, update CRDs with
`helm show crds`, and expect a brief ingress outage during the swap.

**Prometheus and Grafana — after k8s is current.** The Grafana database has no
dashboards, so delete the PVC and let a fresh 13.x create a clean database
instead of migrating 8.x SQLite. For Prometheus, upgrading the chart is fine;
wiping the 8 GiB PVC and starting a new 15-day retention window is simpler than
carrying 2.x TSDB blocks forward.

**metrics-server — last.** Redeploy the current release; confirm
`kubectl top nodes` works and keep `--kubelet-insecure-tls` if the kubelet
certificates are still self-signed.

### B4. Exit criteria

Same as A4. Additionally: every Longhorn volume has been healthy after each hop,
and no `pluto` finding remains for APIs removed in the new minor.

## Host prerequisites

Modern Kubernetes expects cgroup v2. Check each node before starting either path:

```bash
stat -fc %T /sys/fs/cgroup        # cgroup2fs is required for a clean upgrade
uname -m                          # aarch64
```

If that prints `tmpfs`, the nodes are on cgroup v1 and need a boot-argument or OS
change. This alone can force a reimage, which is another argument for Path A.

## Post-upgrade

1. Bump the version pins in `scripts/install-server.sh`,
   `scripts/install-agent.sh`, `scripts/install-addons.sh`, and the target table
   above.
2. Update `docs/cluster-status.md`, `docs/hardware.md`, `README.md`, and the
   component READMEs with the new versions.
3. Re-run the verification steps and compare against the current snapshot in
   [cluster-status.md](cluster-status.md).
4. Then start the Argo CD rollout in [gitops.md](gitops.md), phase 1.

## Next hop: Kubernetes 1.37 (executed 2026-12-15)

**Status (2026-12-06): blocked on Longhorn 1.13.1. Nothing below has been
applied, and no pin in `scripts/` has moved.** This is one minor hop on a
healthy cluster, not another rebuild — Path B's discipline, with the version
table replaced by the two rows that matter.

### Why 1.37

kagent 1.0 runs its agents on **Agent Substrate**, whose charts project
`podCertificate` and `clusterTrustBundle` volume sources and create
`PodCertificateRequest` / `ClusterTrustBundle` objects. Those are the
`certificates.k8s.io/v1` APIs, GA in **Kubernetes 1.37**; kagent's own install
precondition is 1.37+. On 1.36 the API server rejects the pod spec outright
(`unknown field "podCertificate"`), so this is a hard floor, not a preference —
there was no way to run Substrate 1.0.0 on `v1.36.6+k3s1` — which is why
this hop happened; the cluster has run `v1.37.3+k3s1` since 2026-12-15.

### Target versions for this hop

| Component | Live (2026-12-06) | Target | Constraint |
|---|---|---|---|
| k3s / Kubernetes | `v1.36.6+k3s1` | `v1.37.3+k3s1` | `v1.37.3+k3s1` is the stable channel, published 2026-12-02 (1.37.0 on 2026-09-14). One minor only — never skip |
| Longhorn | `1.13.0` | `1.13.1` | **The blocker.** 1.13.0 is tested on `>=1.34 <1.37`; 1.13.1 also carries the fix for volumes multi-attaching after a node dies on Kubernetes 1.37 (shipped in 1.12.2 for the older line) |
| Argo CD | `3.6.1` | unchanged | Tested against Kubernetes 1.34–1.37, so 1.37 is the top of its range — after this hop **Argo CD becomes the binding ceiling** in `scripts/check-updates.sh`, and 1.38 waits on an Argo CD bump |
| MetalLB, Traefik, Prometheus, Grafana | as installed | unchanged | Traefik is the chart we install, not k3s's bundled one (disabled), so k3s's own Traefik bump is irrelevant here |

k3s 1.37 bundles containerd `2.3.7`, runc `1.5.3` and kine `0.17.8`. The etcd
`3.7.1` it carries is unused here: this cluster's datastore is kine/SQLite at
`/var/lib/rancher/k3s/server/db/state.db` on `dflake-nettop`.

### Order: Longhorn first, then Kubernetes

This is the same rule as B2 — *the next k3s minor must be inside the tested
range of the Longhorn version currently installed* — and it is why the hop is
two changes, in this order, not one:

1. **Longhorn 1.13.0 → 1.13.1, while the cluster is still on 1.36.6.** A patch
   upgrade inside the tested range; no drain needed, volumes stay attached.
2. **k3s 1.36.6 → 1.37.3**, server first, then the agents one at a time.

Reversing them puts the storage layer outside its tested range *and* reopens
the multi-attach bug on exactly the minor that triggers it.

As of 2026-12-06 the newest Longhorn release is still `v1.13.0`; the 1.13.1
milestone is due 2026-12-09 and `v1.13.1-rc1`…`-rc3` are tagged. **Do not
substitute a release candidate, and do not "fix" this by moving to 1.12.2** —
that is a downgrade, which Longhorn does not support. Wait for the release.
`scripts/check-updates.sh` already enforces the block: it reads the B2 table,
sees Longhorn tested only to 1.36, and reports the k3s update as `blocked`.

### Step 1 — Longhorn 1.13.1 (on 1.36.6)

The release shipped 2026-12-15 (tag `v1.13.1`, commit `2a05e2f11860`). The
commands below are the executed record of this upgrade:

Preflight on 2026-12-14: 6/6 nodes `Ready`, all five volumes `attached` and
`healthy`. The `kubectl diff` against the live 1.13.0 cluster showed 57 version
label bumps, the Longhorn component image bumps, six CSI sidecar bumps,
`support-bundle-kit` `v0.0.98 → v1.1.5`, and two additive CRD schema fields —
the same 62 resources, nothing removed.

```bash
export KUBECONFIG=~/.kube/config-dramble-k3s
NEW=1.13.1

# Preflight: every volume healthy before touching the storage layer.
kubectl get nodes
kubectl -n longhorn-system get volumes.longhorn.io \
  -o custom-columns='NAME:.metadata.name,STATE:.status.state,ROBUSTNESS:.status.robustness'

# Vendor it, exactly as cluster/longhorn/README.md describes.
curl -sSL -o "cluster/longhorn/longhorn-v${NEW}.yaml" \
  "https://raw.githubusercontent.com/longhorn/longhorn/v${NEW}/deploy/longhorn.yaml"
sha256sum "cluster/longhorn/longhorn-v${NEW}.yaml"
git rm cluster/longhorn/longhorn-v1.13.0.yaml

# The diff is the upgrade plan. Read it before applying anything.
kubectl diff -f "cluster/longhorn/longhorn-v${NEW}.yaml"
```

Then, in the same commit:

- `LONGHORN_VERSION` → `1.13.1` in `scripts/install-addons.sh` (CI reads the
  pin from there, and `check_filename` ties it to the vendored filename).
- `cluster/longhorn/README.md`: version, byte/line/resource counts, provenance
  tag and commit, and the new sha256.
- `docs/upgrade.md` §B2: split the `1.12.x, 1.13.x` row so `1.13.1` carries its
  **own** tested range, copied from the 1.13.1 release notes — do not assume it
  is `1.34–1.37` without checking. `max_k8s_for_longhorn` parses that row, and
  this edit is what unblocks the k3s pin. The historical
  `| 1.12.x, 1.13.x | 1.33–1.36 |` line must keep matching 1.13.0.
- `docs/architecture.md`, `docs/cluster-status.md`: new Longhorn version.

Merge to `dev` and let Argo CD apply it (the `longhorn` Application is
automated with self-heal), or apply the manifest directly and let Argo confirm
the diff is empty. Then gate:

```bash
kubectl -n longhorn-system rollout status ds/longhorn-manager --timeout=15m
kubectl -n longhorn-system get volumes.longhorn.io   # all attached/healthy
kubectl -n longhorn-system get pods -o wide          # no CrashLoopBackOff
```

**All five volumes `healthy`, three replicas each, before step 2.** A Longhorn
patch release restarts the managers and instance-managers; expect a few minutes
of pod churn, not a volume rebuild.

### Step 2 — k3s 1.37.3

**Executed 2026-12-15**, exactly as written below. The snapshot shipped to the
workstation at 16:56 (`k3s-2026-12-15.tar.gz`, hash verified on both legs);
the server restarted at 16:57 with its flags preserved. Each agent: drain,
`install-agent.sh` with `K3S_VERSION=v1.37.3+k3s1`, uncordon, then a Longhorn
gate before the next node. The instance-manager PDBs held each eviction for a
few retries and then released on their own — the protection working as
designed, no `--force` anywhere. Worst gate was 200 s at kube4, whose replicas
rebuilt from scratch; no volume ever dropped below two live replicas. After
the last agent, the volume engines were rotated to 1.13.1 by setting
`concurrent-automatic-engine-upgrade-per-node-limit=1` — a live upgrade that
moved all 25 references in 60 s without dropping a volume. Post-hop: 6/6 nodes
`v1.37.3+k3s1`, 5/5 volumes `healthy`, 17 Argo applications Synced/Healthy.

### Patch hop to v1.37.4+k3s1 (2026-12-20) — the AppArmor signal bug

**Executed 2026-12-20**, server first then agents one at a time. The reason
is upstream **k3s#15079**: on Ubuntu 26.04 hosts (where
`kernel.apparmor_restrict_unprivileged_unconfined=1` is the distro default),
runc's profile transition becomes an AppArmor **stack**, labeling every
container `cri-containerd.apparmor.d//&unconfined` — and containerd's
default profile grants `signal` only to the *unstacked* name. Net effect:
**no signal between two processes inside any container ever succeeds.**
On this cluster that one bug produced five stacked failures, each found live
and fixed in isolation before the cause was identified:

| Victim | Symptom | Fix (all superseded by the patch hop) |
|---|---|---|
| `rustfs-bucket-init` | `Fatal glibc error` before running a command | rclone image (#122) |
| postgres server | `could not load server certificate … Permission denied` | 0600-copy bootstrap (#123) |
| postgres entrypoint | gosu re-exec hangs, 100% CPU, silent, exit 2 | run as uid 70, PID 1 (#124, #126) |
| postgres recovery | `could not signal for checkpoint: Permission denied` — recovery can never finish | AppArmor fix (this hop) |
| coach client | libpq refuses the 0640 projected key | 0600-copy init (#132, #133) |

**The fix itself needed a fix.** k3s v1.37.4+k3s1 ships containerd
v2.3.8-k3s1 with the upstream patch ("apparmor: allow signals and ptrace
for unconfined stacked peers") — but `LoadDefaultProfile` in containerd
only generates the profile **if one does not already exist under that name**,
and the kernel had the old, broken profile loaded from the v1.37.3 era. The
hop alone changed nothing. The cure was a kernel-level profile replacement:

```bash
sudo apparmor_parser -r /etc/apparmor.d/cri-containerd.apparmor.d
```

where that file is the corrected profile text, rendered from containerd
v2.3.8-k3s1's own template (`contrib/apparmor/template.go`). Vendored in
this repository at `cluster/apparmor/cri-containerd.apparmor.d`; the
install scripts install and load it — a fresh node built from these scripts
never sees the bug. Applied to all six nodes 2026-12-20; verified with
busybox signal probes (`kill` of its own child) on every node, then by
postgres completing crash recovery in 10 s and the coach reaching 1/1 Running.

Pre-flight, all mandatory:

```bash
pluto detect-files -d cluster/ --target-versions k8s=v1.37.0   # clean on 2026-12-06
kubectl get nodes                                              # 6/6 Ready
kubectl -n longhorn-system get volumes.longhorn.io             # all healthy
./scripts/check-updates.sh                                     # k3s no longer "blocked"
```

- Snapshot the datastore first: `sudo ~/stage-k3s-snapshot.sh` on
  `dflake-nettop` (or wait for `dramble-stage-k3s.timer`, 02:55), then let
  `backup-nettop.sh`/`backup-nettop.timer` ship it off the box. The server
  restart is the only rollback-relevant moment in the whole hop.
- Do not start while kube5's `md127` RAID recovery is running
  ([kube5-nas.md](kube5-nas.md)): the rebuild already saturates that node.
- One node at a time, and each node back `Ready` with Longhorn healthy before
  the next. Budget under ten minutes down per node.

Server (`dflake-nettop`) — the API is unavailable while it restarts, so run
this from the node, not through a `kubectl exec`:

```bash
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=v1.37.3+k3s1 sh -s - server \
  --disable servicelb --disable local-storage --disable traefik \
  --tls-san 192.168.0.44 --tls-san dflake-nettop \
  --node-taint node-role.kubernetes.io/control-plane=true:NoSchedule
kubectl get nodes   # server Ready on v1.37.3+k3s1, agents still on 1.36.6
```

Keeping the existing flags matters: re-running the installer **replaces** the
unit's `ExecStart`, so an omitted `--disable traefik` would silently install an
ingress controller we deliberately do not run. Skew is fine for the duration of
the hop — one minor between server and agents is supported.

Agents, one at a time. `install-agent.sh` already pins the version and disables
any stray server unit, so prefer it over a hand-typed `curl`:

```bash
# from the workstation, for kube1 … kube5 in turn
kubectl drain kube1 --ignore-daemonsets --delete-emptydir-data --timeout=10m
ssh kube1 'curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=v1.37.3+k3s1 \
  K3S_URL=https://192.168.0.44:6443 K3S_TOKEN=... INSTALL_K3S_EXEC=agent sh -'
kubectl uncordon kube1
kubectl -n longhorn-system get volumes.longhorn.io   # healthy before kube2
```

Never add `--force` or `--disable-eviction` to the drain, and never delete an
instance-manager PodDisruptionBudget to make a drain finish: those PDBs are what
stop a drain from taking the last replica of a volume offline. If a drain stalls,
that is the mechanism working — find the pod that will not move.

kube5 is the cheap one: Longhorn scheduling is disabled there and it holds **no
replicas**, so its drain moves only DaemonSet-independent workloads. It still
gets the same one-at-a-time treatment.

After the last agent:

```bash
kubectl get nodes -o wide     # 6/6 Ready, all v1.37.3+k3s1
kubectl get pvc -A            # all Bound
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n argocd get applications   # every app Synced/Healthy
./scripts/verify-docs.sh --skip-certs
```

Finally bump `K3S_VERSION` → `v1.37.3+k3s1` in `scripts/install-server.sh` and
`scripts/install-agent.sh`, plus `scripts/README.md` and the version rows in
`docs/architecture.md` / `docs/cluster-status.md`, so the next rebuild
reproduces what is now live.

### Rollback

- **Longhorn 1.13.1**: no downgrade path. This is why the backup target in
  [kube5-nas.md](kube5-nas.md) should exist before the hop, not after it.
- **k3s**: agents can be reinstalled at the older pin. The server cannot simply
  be downgraded once 1.37 has written to the datastore — restore the staged
  `state.db` snapshot and the matching k3s binary together, and expect to
  re-join anything that changed afterwards. Treat the server step as
  one-directional and do not start it without the snapshot.

