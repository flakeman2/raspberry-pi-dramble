# Scheduled jobs (systemd timers)

All custom scheduled jobs are standardized as **systemd timers** (not crontabs).
This is the single inventory; per-host unit files live in `scripts/systemd/`.

## Custom timers

| Host | Timer (unit) | User | Schedule (local) | Command / script | Log / state | Notes |
|---|---|---|---|---|---|---|
| `dflake-nettop` | `sync-kube-from-omarchy.timer` | `dflake` | `02:00` daily, `Persistent=true` | `/home/dflake/sync-kube-from-omarchy.sh` (rsync `dflake@omarchy:~/.kube/` → `/home/dflake/.kube/`) | `~/omarchy_rsync.log` | Pulls workstation kube config. Requires SSH to `omarchy` (may be offline → unit fails and retries next run). |
| `dflake-nettop` | `dramble-stage-k3s.timer` | `root` | `02:55` daily, `Persistent=true` | `/home/dflake/stage-k3s-snapshot.sh` | `/var/log/dramble-stage-k3s.log` | Stages a consistent k3s SQLite snapshot + certs into `/home/dflake/.kube/dramble-backup/staging` with a `READY` marker (no SSH). Runs 5 min before the pull. |
| `dflake-nettop` | `backup-nettop.timer` | `dflake` | `03:00` daily, `Persistent=true` | `/home/dflake/backup-nettop.sh` | `~/backup-nettop.log` | Ships `READY` k3s snapshot to workstation and pulls the 4 kube secrets back; hash-verified, no sudo. Skips cleanly if no `READY` marker. |
| `kube5` | `backup-ryzen.timer` | `dflake` | `04:00` + `16:00` daily, `RandomizedDelaySec=15m`, `Persistent=true` | `/home/dflake/backup-ryzen.sh` (rsync `dflake@192.168.0.58:/home/dflake/` → `/srv/nas/Ubuntu/`) | `~/logs/backup-ryzen.log`, `~/backup-ryzen.state` | Source `dflake-ryzen` is often off: unreachable → clean `SKIP` (exit 0); mid-transfer drop (`rc=255`) → `DEFER` with `--partial` kept. Aborts loudly if md127 not clean `5/5` or `/srv/nas` not rw. No `--delete`. |

### Ordering (nettop nightly backup chain)

`sync-kube-from-omarchy` (02:00) → `dramble-stage-k3s` (02:55, root, local only) → `backup-nettop` (03:00, dflake, ships to workstation). The 5-minute gap and the `READY` marker ensure the pull never ships a partial snapshot.

### Install / enable

Unit files are versioned in `scripts/systemd/`. Copy to the host and enable:

```bash
# kube5 (ryzen backup)
sudo install -o dflake -g gpio -m 750 scripts/backup-ryzen.sh /home/dflake/backup-ryzen.sh
sudo install -o root -g root -m 644 scripts/systemd/backup-ryzen.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now backup-ryzen.timer

# dflake-nettop (snapshot stage + sync + pull)
sudo install -o root -g root -m 644 scripts/systemd/dramble-stage-k3s.{service,timer} /etc/systemd/system/
sudo install -o dflake -g dflake -m 750 scripts/systemd/sync-kube-from-omarchy.sh /home/dflake/sync-kube-from-omarchy.sh
sudo install -o root -g root -m 644 scripts/systemd/sync-kube-from-omarchy.{service,timer} /etc/systemd/system/
sudo install -o root -g root -m 644 scripts/systemd/backup-nettop.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now sync-kube-from-omarchy.timer dramble-stage-k3s.timer backup-nettop.timer
```

Verify: `systemctl list-timers --all` and `journalctl -u <unit>`. Scripts (`stage-k3s-snapshot.sh`, `backup-nettop.sh`, `backup-ryzen.sh`) stay in `scripts/` (and are deployed as standalone copies under `/home/dflake/` on the target hosts).

## Kubernetes (k3s cluster) CronJobs

These run inside the cluster (managed by manifests under `cluster/`, reconciled by Argo CD where applicable). They are **not** host crontabs/systemd timers.

| Namespace | CronJob | Schedule | Time zone | Image / action | Manifest | Notes |
|---|---|---|---|---|---|---|
| `coach` | `morning-checkin` | `0 6 * * *` | `America/Denver` | `ghcr.io/flakeman2/kagent-coach:sha-4de76b8` (`send-event morning`) | `cluster/kagent/coach/cronjob-morning-checkin.yaml` | Posts morning check-in to the coach kagent A2A session (`COACH_SESSION=01a29be6-...`, `kagent-controller.kagent:8083`). `concurrencyPolicy: Forbid`, `backoffLimit: 0` (no retry to avoid duplicate sends), finished jobs kept 3d. |
| `default` | `dyn-dns-devinflake.com` | `*/30 * * * *` | *(none set)* | `curlimages/curl:8.23.0` | `cluster/dns/cronjobs.yaml` | Namecheap DDNS update for `@`, `www`, `*` of `devinflake.com` using `dyn-dns-credentials/password-devinflake.com`. Verify by API `<ErrCount>` (HTTP 200 even on bad password). `concurrencyPolicy: Forbid`. |
| `default` | `dyn-dns-flakeman2.com` | `*/30 * * * *` | *(none set)* | `curlimages/curl:8.23.0` | `cluster/dns/cronjobs.yaml` | Same as above for `flakeman2.com` (`password-flakeman2.com` key). |
| `longhorn-system` | `snapshot-daily` | `0 2 * * *` | *(none set)* | Longhorn manager (`longhornio/longhorn-manager:v1.13.1`) | `cluster/longhorn/backup/recurring-jobs.yaml` | Longhorn `RecurringJob` (`task: snapshot`, group `default`, `retain: 3`, `concurrency: 1`). Snapshots are local rollback points (same replicas). |
| `longhorn-system` | `backup-daily` | `0 3 * * *` | *(none set)* | Longhorn manager (`longhornio/longhorn-manager:v1.13.1`) | `cluster/longhorn/backup/recurring-jobs.yaml` | Longhorn `RecurringJob` (`task: backup`, group `default`, `retain: 7`, `concurrency: 1`). Backs up to kube5 NAS `nfs://192.168.0.65:/longhorn-backups` (see `cluster/longhorn/backup/backup-target.yaml`, `docs/kube5-nas.md`). |

Notes: the two Longhorn CronJob objects are created/owned by the Longhorn `RecurringJob` CRs (not standalone CronJob manifests). All five volumes are in the `default` recurring-job group.

## Default OS timers (not customized)

`kube1`–`kube5` and `dflake-nettop` also run stock Ubuntu timers (`apt-daily*`, `dpkg-db-backup`, `logrotate`, `man-db`, `sysstat-*`, `motd-news`, `update-notifier-*`, `fwupd-refresh`, `fstrim`, `e2scrub_all`, `ua-timer`, `apport-autoreport`, `systemd-tmpfiles-clean`, `snapd.snap-repair`) plus the default `/etc/crontab` `run-parts` entries and `/etc/cron.d/e2scrub_all`. `kube5` additionally has the NAS stock timers `mdmonitor-oneshot`, `mdcheck_start`/`mdcheck_continue`.

There are **no user crontabs** and **no custom cron.d jobs** on kube1–kube5 or dflake-nettop; the only custom host schedules are the four systemd timers above.
