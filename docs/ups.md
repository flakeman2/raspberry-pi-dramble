# UPS and power management

The whole cluster — `dflake-nettop`, `kube1`–`kube5`, the managed switch and the
router — hangs off one **APC Back-UPS Pro BR1000MS** (1000 VA / 600 W, pure
sine wave). It is the only thing between the cluster and a mains outage, and
`dflake-nettop` is the only node with a data connection to it (USB,
`051d:0002`). There is no network management card and no serial cable.

NUT ([Network UPS Tools](https://networkupstools.org/)) runs on
`dflake-nettop` and does three jobs:

1. Reads the UPS over USB (`usbhid-ups`) and serves it on loopback.
2. Watches the battery and, at **low battery**, shuts the cluster down in order:
   agents first, control plane last.
3. Sends an ntfy push for every power event, independent of the cluster.

The five Pis do **not** run NUT. `dflake-nettop` reaches them over SSH with the
same key used for administration, so there are no NUT clients to configure on
each node and no second source of truth about when to shut down.

## Measured baseline

From `ups-check` on 2026-12-08, on line power, idle cluster:

| | |
|---|---|
| Model (as reported) | Back-UPS RS 1000MS, firmware `950.e5 .D` |
| Serial | `0B2132N01480` |
| Battery mfr date | **2021/08/03** |
| Load | 17 % of 600 W nominal (~102 W) |
| Battery charge | 100 % |
| Estimated runtime | 1284 s (~21 min) at that load |
| Input voltage | 121 V (transfer at 88 V / 144 V) |
| Battery voltage | 27.6 V (24 V nominal) |
| Self-test (quick) | `Done and passed` |

The runtime estimate is the UPS's own figure for the current load. A 21-minute
figure at 17 % load on a battery manufactured in 2021 is plausible but not
generous; treat it as the number to watch, not a guarantee. Load changes move
it: the 600 W rating is the ceiling, and the cluster sits around 100–150 W.

## Architecture

```
mains ── APC BR1000MS ──┬── managed switch ── router
                        ├── dflake-nettop ── USB ── nut-server (upsd) ── nut-exporter :9199
                        │        └── upsmon ── ups-shutdown-all.sh ──SSH── kube1..kube5
                        └── kube1 .. kube5
```

Everything downstream of the UPS loses power together. That is deliberate: the
switch and router stay up as long as the UPS does, so the SSH fan-out and the
ntfy push still have a network while the shutdown runs.

The exporter is a Kubernetes Deployment with `hostNetwork: true` pinned to
`dflake-nettop`; Prometheus scrapes `192.168.0.44:9199`. It disappears with the
cluster, which is acceptable — the shutdown and notification paths do not
depend on it.

## Files

| Path (repo) | Installed as | Purpose |
|---|---|---|
| `scripts/ups/install-nut-server.sh` | — | Installer; safe to re-run |
| `scripts/ups/nut/nut.conf` | `/etc/nut/nut.conf` | `MODE=netserver` |
| `scripts/ups/nut/ups.conf` | `/etc/nut/ups.conf` | Driver, USB IDs, low-battery thresholds |
| `scripts/ups/nut/upsd.conf` | `/etc/nut/upsd.conf` | Listen on `127.0.0.1:3493` only |
| `scripts/ups/nut/upsd.users` | `/etc/nut/upsd.users` | `upsmon` and `admin` users, generated passwords |
| `scripts/ups/nut/upsmon.conf` | `/etc/nut/upsmon.conf` | Primary monitor, `SHUTDOWNCMD`, notifications |
| `scripts/ups/ups-shutdown-all.sh` | `/usr/local/sbin/ups-shutdown-all.sh` | SSH fan-out, then halt this host |
| `scripts/ups/ups-notify.sh` | `/usr/local/sbin/ups-notify.sh` | NUT event → ntfy + syslog |
| `scripts/ups/ups-check.sh` | `/usr/local/bin/ups-check` | Read-only status and health report |

Edit the copies in `scripts/ups/`, then re-run the installer; it rewrites
`/etc/nut` and keeps the existing passwords.

## Install or re-run

From the workstation:

```bash
tar -C scripts -czf /tmp/ups.tgz ups
scp /tmp/ups.tgz dflake@192.168.0.44:/tmp/ups.tgz
ssh -t dflake@192.168.0.44 \
  'rm -rf /tmp/ups && tar -C /tmp -xzf /tmp/ups.tgz && sudo /tmp/ups/install-nut-server.sh'
```

The installer refuses to start `upsmon` while the UPS reports `OB` unless
`FORCE=1` is set, so a re-run during an outage cannot accidentally halt the
cluster. It also copies the ntfy webhook URL out of the live
`monitoring/alertmanager-ntfy` Secret into `/etc/nut/ntfy-url` (`root:nut`,
`0640`), so the topic stays out of git.

## Low battery means ten minutes, not two

Out of the box the BR1000MS asserts its low-battery flag with roughly two
minutes of runtime left and at 10 % charge — not enough to halt five Pis and
the control plane cleanly. `ups.conf` therefore uses:

```ini
ignorelb
override.battery.runtime.low = 600
override.battery.charge.low = 30
```

NUT ignores the device's own flag and computes `LB` from whichever threshold
is hit first: **10 minutes of estimated runtime or 30 % charge**. That is a
deliberate margin, not a target. The UPS will still cut output on its own if the
battery collapses faster than the estimate; the shutdown path just needs to be
finished by then.

`battery.charge.warning` remains at the device default (50 %). It is reported
but does not trigger shutdown.

## Shutdown sequence

`upsmon` runs as the primary because this host owns the USB link. When `LB`
appears — or an operator runs `sudo upsmon -c fsd` — it writes
`/run/nut/upsmon.powerdown` and runs `SHUTDOWNCMD`, which is
`ups-shutdown-all.sh`:

1. Refuse to act unless `ups.status` contains `OB`, unless `--force` is given.
2. Take a `flock` so a second trigger cannot start a parallel shutdown.
3. SSH to `kube1`–`kube5` as `pi` with `/home/dflake/.ssh/id_rsa.kube` and run
   `sudo -n shutdown -h now`. `upsmon` invokes the script as root, so it drops to
   `dflake` for the connections rather than copying a private key into `/root`.
4. Poll port 22 on each agent until all are down, up to 180 seconds.
5. Halt `dflake-nettop` last, keeping the API server and etcd alive for the
   whole agent shutdown.

After this host halts, the systemd shutdown hook
`/usr/lib/systemd/system-shutdown/nutshutdown` checks `upsmon -K`. The
`POWERDOWNFLAG` is present, so it runs `upsdrvctl shutdown`, which tells the UPS
to cut output. When mains returns, the UPS restores output and the nodes
cold-boot — **if** each machine is set to power on after AC loss.

`POWERDOWNFLAG` is on `/run` (tmpfs) on purpose. A stale flag in `/etc` would
make the next ordinary reboot look like a forced shutdown and power the UPS off.

### Manual controls

```bash
# Status
upsc br1000ms
ups-check

# Prove the fan-out without shutting anything down
sudo /usr/local/sbin/ups-shutdown-all.sh --dry-run

# Start an orderly shutdown (same path the UPS triggers); needs on-battery
# unless you also pass --force:
sudo upsmon -c fsd

# Test the shutdown script's guard without UPS involvement
sudo /usr/local/sbin/ups-shutdown-all.sh --force
```

`upscmd` needs the generated `admin` password:

```bash
PW=$(sudo awk '$0=="[admin]"{f=1;next} /^\[/{f=0} f&&$1=="password"{sub(/^[^=]*=[[:space:]]*/,"");print;exit}' /etc/nut/upsd.users)
sudo upscmd -u admin -p "$PW" br1000ms test.battery.start.quick
sudo upscmd -u admin -p "$PW" br1000ms beeper.mute
```

## Notifications

`upsmon.conf` sends `ONLINE`, `ONBATT`, `LOWBATT`, `FSD`, `SHUTDOWN`,
`NOCOMM` and `REPLBATT` to `ups-notify.sh`, which posts to the same ntfy topic
as Alertmanager and also logs a line tagged `ups-notify`. This is the only
notification path that survives the cluster going down, so do not rely on the
Prometheus alerts alone during an outage.

## Monitoring

- **Dashboard:** Grafana → *Dramble / UPS*.
- **Scrape job:** `nut-exporter` in `prometheus-values.yaml`.
- **Alerts:** on battery (warning at 1 min, critical at 5), low battery,
  runtime under 15 minutes, charge under 40 % for an hour, replace-battery
  flag, load over 80 %, input voltage outside 100–135 V while on line, and the
  exporter itself down.

The exporter exposes every numeric NUT variable plus one series per status
flag (`network_ups_tools_ups_status{flag="OB"}` is 1 while on battery).

## Testing and recovery

A **quick self-test** was run on 2026-12-08 and passed (`Done and passed`). That
only exercises the inverter briefly; it does not prove the shutdown path.

What is still unverified, and needs a supervised window:

1. **BIOS “restore on AC power loss”** on the `nT-A3000` cannot be read from the
   OS. Check it at boot, or accept that a graceful shutdown may leave the
   nettop off when mains returns. The Pis boot on power apply by firmware
   default; the nettop is the open question.
2. **Full pull-the-plug test.** Pull mains, watch `ONBATT` → ntfy, let the
   cluster shut down at `LB`, confirm the UPS cuts output, then restore mains
   and confirm every node cold-boots, k3s rejoins and Longhorn reconciles.

Do not arm a test that shuts down `kube5` while its RAID array is rebuilding or
Longhorn has degraded volumes. Check those first.

## Caveats

- The battery was manufactured **2021-08**. A five-year-old pack at 17 % load
  reporting 21 minutes is acceptable but is the first thing to suspect if
  runtime falls. Replacement part: **APC APCRBC163**.
- The UPS reports its model as *Back-UPS RS 1000MS*; that is the HID string,
  not a different physical unit.
- The beeper is enabled. Mute it with `upscmd ... beeper.mute` before a test if
  the alert tone is unwanted.
- `upsd` listens on loopback only. A remote NUT client would need a `LISTEN`
  line, an `upsd.users` entry and a firewall rule; the SSH design avoids all
  three.
- NetworkPolicies are not enforced under flannel, so the Loopback-only design —
  not policy — is what keeps `upsd` off the LAN.
