# Scripts

| Script | Run on | Purpose |
|---|---|---|
| `install-server.sh` | `dflake-nettop` | Install pinned, tainted k3s server with servicelb/local-storage/traefik disabled |
| `install-agent.sh` | `kube1`–`kube4` | Install pinned k3s agent and disable any stray server unit |
| `install-addons.sh` | workstation | Bootstrap only: restore sealed-secrets key, create namespaces, apply sealed manifests, install Argo CD, apply the root app-of-apps; `--print-pins` exposes the version pins for CI |
| `backup-secrets.sh` | workstation (SSH to `dflake-nettop`) | Copy the small `.kube` secret artifacts to nettop at `0600` and verify by hash without printing values; `--dry-run` shows the commands |
| `stage-k3s-snapshot.sh` | `dflake-nettop`, **root systemd timer** | Stage a consistent k3s recovery set into a dflake-owned tree with a `READY` marker; no SSH involved (`dramble-stage-k3s.timer`, 02:55) |
| `backup-nettop.sh` | `dflake-nettop`, **dflake systemd timer** | Ship a `READY` staged tree to the workstation, then pull the four `.kube` secrets back. No sudo; explicit include lists enforce exclusions; `--preflight` and `--dry-run` (`backup-nettop.timer`, 03:00) |
| `backup-ryzen.sh` | `kube5`, **dflake systemd timer** | Incremental rsync of `dflake-ryzen:/home/dflake/` into `/srv/nas/Ubuntu/` (no `--delete`); skips cleanly when ryzen is offline, defers on mid-transfer disconnect, aborts on non-clean md127 mount (`backup-ryzen.timer`, 04:00+16:00) |
| `verify-docs.sh` | workstation (needs `KUBECONFIG`) | Assert documented numbers against the **live** cluster — 18 checks. Not CI: it needs cluster credentials |
| `check-updates.sh` | anywhere with `gh` + network | Compare every version pin against upstream and report what is newer. Not a merge gate: it needs the network, so a flaky upstream must not block a PR |
| `md-array-health.sh` | `kube5` (systemd) | Watch md arrays: rebuild/resync/reshape/check progress, stalls, degraded or faulty members, SMART health, sector errors, temperature; push deduplicated ntfy alerts and a resolved notice when a condition clears |
| `md-array-health.service` | `kube5` | systemd unit for the monitor above (`ARRAY=/dev/md127`, 5-minute checks) |
| `kube5-drive-health.sh` | `kube5` (or `KUBE5=kube5` over SSH) | Read-only snapshot: serial→device map, SMART health, temps, error counters, md state, monitor log |
| `verify-nas-backup.py` | workstation (SSH to `kube5`) | Build the same-size/same-mtime oracle between the kube5 NAS and a read-only reference backup, then optionally compare with `rsync -n -c`; exits nonzero on content mismatches |
| `direct-io-soak.py` | any node with the drives | Concurrent `O_DIRECT` read soak (page-aligned mmap); prints per-device MB/s |
| `setup-kagent-identity.sh` | workstation (needs `kubectl-ate`) | One-time Agent Substrate CA/JWT pools, `actor-id-ca-certs` and `ate-api-authentication`; must run before any Substrate release |
| `setup-kagent-secrets.sh` | workstation | Build the OpenRouter and RustFS SealedSecrets without printing or committing plaintext |
| `setup-kagent-database.sh` | workstation | Create the kagent/Substrate roles and schemas plus the coach login and database, over the DB pod's local socket |
| `setup-mysite-content.sh` | workstation | Push the homepage's binary assets from `cluster/workloads/mysite/assets/` onto the `mysite-content` PVC and verify each file serves; the git-is-authoritative reset for the docroot |
| `render-kagent-charts.sh` | workstation or CI | Render the kagent/Substrate charts exactly as `gitops/addons/kagent/` declares them, into `rendered/` |
| `ups/install-nut-server.sh` | `dflake-nettop` (root) | Install and configure NUT for the APC BR1000MS; safe to re-run, refuses to arm `upsmon` while on battery |
| `ups/ups-check.sh` | `dflake-nettop` | Read-only UPS report and health check, installed as `/usr/local/bin/ups-check` |
| `ups/ups-shutdown-all.sh` | `dflake-nettop` (root) | `upsmon` `SHUTDOWNCMD`: halt `kube1`–`kube5` over SSH, wait, then halt this host; `--dry-run` proves reachability |
| `ups/ups-notify.sh` | `dflake-nettop` (`nut`) | NUT event → ntfy + syslog, independent of the cluster |

The four kagent scripts are staged for kagent 1.0 and only become useful after
the Kubernetes 1.37 hop — see [../docs/kagent.md](../docs/kagent.md) for the
order they run in.

`verify-nas-backup.py` treats same-size, same-mtime files as an oracle: the
reference was copied with `rsync -a`, so a file unchanged since then keeps the
same size and mtime, and any content difference is corruption rather than a
later edit. Files edited after the reference are excluded, as are paths with a
different size. It only reads; the rsync pass is always `-n`. Manifests are
NUL-delimited, so names with tabs or newlines are not dropped. `--self-test`
checks the itemize parser against known rsync output (the direction marker is
`<` for a remote destination, `>` for a remote source) and runs in CI.

Exit codes for `check-updates.sh`: `0` current, `1` updates available **or one
blocked by a compatibility constraint**, `2` a check could not run —
deliberately distinct, so *"we could not tell"* never reads as *"nothing to do"*.

A `blocked` row means a newer version exists but something installed rules it
out. k3s is the live example: `1.37.3` is on the stable channel, but
`docs/upgrade.md` §B2 records that Longhorn `1.13.x` is only tested on
Kubernetes `1.33–1.36`, so taking it now would put the storage layer outside
its supported range. The range is **parsed from that table** rather than
hardcoded, so the check corrects itself when Longhorn is upgraded — see
`max_k8s_for_longhorn`. The planned hop, including which edit lifts the block,
is in [../docs/upgrade.md](../docs/upgrade.md#next-hop-kubernetes-137-executed-2026-12-15).

Several components can constrain Kubernetes at once, and the **strictest
ceiling wins**: today Longhorn caps at `1.36` while Argo CD allows `1.37`, so
Longhorn binds. Once Longhorn moves past `1.37`, Argo CD becomes the ceiling
instead — adding a constraint is one line in `k8s_constraints`.

If a component has no tested-range row at all, the result is an **error, not
an absence**: the B2 table is explicitly "verified anchors, not the full
path", so an unknown version must never read as "no constraint".

All scripts honour `K3S_VERSION` (default `v1.37.4+k3s1`). See
[../docs/redeploy.md](../docs/redeploy.md) for the full sequence and
prerequisites.

```bash
chmod +x scripts/*.sh
```
