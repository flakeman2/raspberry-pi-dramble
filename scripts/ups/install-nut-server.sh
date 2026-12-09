#!/usr/bin/env bash
# Install and configure NUT on dflake-nettop for the APC Back-UPS Pro
# BR1000MS. Run as root from a copy of this directory:
#
#   scp -r scripts/ups dflake@192.168.0.44:/tmp/ups
#   ssh -t dflake@192.168.0.44 'sudo /tmp/ups/install-nut-server.sh'
#
# Re-running is safe: passwords are reused, configs are rewritten only when
# they differ, and upsmon - the process that can halt the host - is started
# only after upsd has actually reported the UPS.
#
# FORCE=1 starts upsmon even if the UPS is currently on battery.
set -euo pipefail

UPS_NAME="${UPS_NAME:-br1000ms}"
UPSMON_USER="${UPSMON_USER:-upsmon}"
ADMIN_USER="${ADMIN_USER:-admin}"
NUT_DIR=/etc/nut
CONF_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/nut"
FORCE="${FORCE:-0}"

log() { printf '%s %s\n' "$(date -Is)" "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run as root: sudo $0"
[ -d "$CONF_SRC" ] || die "configuration templates not found in $CONF_SRC"

if ! command -v apt-get >/dev/null 2>&1; then
  die "this installer targets the Debian/Ubuntu nut packages"
fi

log "installing nut, nut-server and nut-client"
DEBIAN_FRONTEND=noninteractive apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  nut nut-server nut-client

# The package ships 62-nut-usbups.rules, which gives group nut access to
# 051d:0002. Re-trigger udev so an already-plugged UPS picks up the new rule.
udevadm control --reload-rules
udevadm trigger --subsystem-match=usb --action=change || true

getent group nut >/dev/null || die "the nut package did not create the nut group"
install -d -m 0750 -o root -g nut "$NUT_DIR"
# /run/nut holds the POWERDOWNFLAG; make sure it is not world-readable.
install -d -m 0770 -o nut -g nut /run/nut

# --- passwords -------------------------------------------------------------
# Read an existing value so a re-run does not force a monitor restart or,
# worse, leave upsd.users and upsmon.conf disagreeing.
read_password() {
  local user=$1 file=$2
  [ -r "$file" ] || return 0
  awk -v section="[$user]" '
    $0 == section { inside = 1; next }
    /^\[/        { inside = 0 }
    inside && $1 == "password" {
      sub(/^[^=]*=[[:space:]]*/, "")
      print
      exit
    }
  ' "$file"
}

new_password() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 24
  else
    head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-40
  fi
}

UPSMON_PASSWORD="$(read_password "$UPSMON_USER" "$NUT_DIR/upsd.users")"
ADMIN_PASSWORD="$(read_password "$ADMIN_USER" "$NUT_DIR/upsd.users")"
[ -n "$UPSMON_PASSWORD" ] || UPSMON_PASSWORD="$(new_password)"
[ -n "$ADMIN_PASSWORD" ] || ADMIN_PASSWORD="$(new_password)"

# --- configuration ---------------------------------------------------------
install_conf() {
  local name=$1
  local tmp
  tmp="$(mktemp)"
  sed -e "s|@UPSMON_PASSWORD@|$UPSMON_PASSWORD|g" \
      -e "s|@ADMIN_PASSWORD@|$ADMIN_PASSWORD|g" \
      "$CONF_SRC/$name" > "$tmp"
  if cmp -s "$tmp" "$NUT_DIR/$name"; then
    log "$name unchanged"
  else
    install -m 0640 -o root -g nut "$tmp" "$NUT_DIR/$name"
    log "$name installed"
  fi
  rm -f "$tmp"
}

for f in nut.conf ups.conf upsd.conf upsd.users upsmon.conf; do
  install_conf "$f"
done

# --- notifications ---------------------------------------------------------
# The Alertmanager webhook URL is the ntfy topic. Reading it from the live
# Secret keeps one source of truth and keeps the topic out of git.
NTFY_URL="${NTFY_URL:-}"
if [ -z "$NTFY_URL" ]; then
  KUBECTL="$(command -v kubectl || true)"
  [ -n "$KUBECTL" ] || KUBECTL=/usr/local/bin/kubectl
  if [ -x "$KUBECTL" ] && [ -r /etc/rancher/k3s/k3s.yaml ]; then
    NTFY_URL="$(KUBECONFIG=/etc/rancher/k3s/k3s.yaml "$KUBECTL" -n monitoring \
      get secret alertmanager-ntfy -o jsonpath='{.data.url}' 2>/dev/null \
      | base64 -d 2>/dev/null || true)"
  fi
fi
if [ -n "$NTFY_URL" ]; then
  printf '%s\n' "$NTFY_URL" > "$NUT_DIR/ntfy-url"
  chown root:nut "$NUT_DIR/ntfy-url"
  chmod 0640 "$NUT_DIR/ntfy-url"
  log "notification URL installed"
else
  log "warning: no ntfy URL available; notifications will stay in syslog"
fi

# --- helper scripts --------------------------------------------------------
install -m 0755 -o root -g root "$(dirname "$CONF_SRC")/ups-notify.sh" \
  /usr/local/sbin/ups-notify.sh
install -m 0755 -o root -g root "$(dirname "$CONF_SRC")/ups-shutdown-all.sh" \
  /usr/local/sbin/ups-shutdown-all.sh
install -m 0755 -o root -g root "$(dirname "$CONF_SRC")/ups-check.sh" \
  /usr/local/bin/ups-check

# --- start -----------------------------------------------------------------
systemctl daemon-reload
systemctl enable nut.target nut-server nut-driver-enumerator.service >/dev/null 2>&1 || true

# The enumerator turns each ups.conf section into a nut-driver@<name> instance
# unit; nut-server only pulls the target, not the instances.
systemctl start nut-driver-enumerator.service
systemctl restart "nut-driver@$UPS_NAME" 2>/dev/null || true
systemctl restart nut-server

log "waiting for upsd to report $UPS_NAME"
for _ in $(seq 1 30); do
  if upsc "$UPS_NAME" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

if ! upsc "$UPS_NAME" >/dev/null 2>&1; then
  journalctl -u "nut-driver@$UPS_NAME" -u nut-server -n 40 --no-pager || true
  die "upsd cannot see $UPS_NAME; check the USB cable and /dev/bus/usb permissions"
fi

status="$(upsc "$UPS_NAME" ups.status 2>/dev/null || true)"
log "UPS status: ${status:-unknown}"
if printf '%s' "$status" | grep -qw OB && [ "$FORCE" != "1" ]; then
  die "UPS is on battery right now; not starting upsmon. Re-run with FORCE=1 once mains is back."
fi

# upsmon is the only process here that can halt the machine, so it is enabled
# and started last, after the driver and upsd are proven good.
systemctl enable nut-monitor >/dev/null 2>&1 || true
systemctl restart nut-monitor

systemctl --no-pager --lines=0 status \
  nut-server nut-monitor "nut-driver@$UPS_NAME" 2>&1 | sed -n '1,24p' || true

log "done"
upsc "$UPS_NAME" 2>/dev/null | sed -n '1,40p' || true
