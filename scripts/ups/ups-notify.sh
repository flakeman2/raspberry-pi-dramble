#!/usr/bin/env bash
# upsmon NOTIFYCMD: turn UPS events into ntfy messages and syslog lines.
#
# NUT calls this as: ups-notify.sh <upsname> <notifytype>
# It runs as the unprivileged `nut` user and must never fail the monitor.
set -uo pipefail

UPS="${1:-${UPS_NAME:-br1000ms}}"
EVENT="${2:-UNKNOWN}"
URL_FILE="${NTFY_URL_FILE:-/etc/nut/ntfy-url}"

get() { upsc "$UPS" "$1" 2>/dev/null | tr -d '\r' || true; }

status="$(get ups.status)"
charge="$(get battery.charge)"
runtime="$(get battery.runtime)"
load="$(get ups.load)"
input="$(get input.voltage)"

msg="status=${status:-?} charge=${charge:-?}% runtime=${runtime:-?}s load=${load:-?}% input=${input:-?}V"

case "$EVENT" in
  ONBATT)
    title="UPS on battery"
    priority="high"
    tags="battery,warning"
    ;;
  LOWBATT)
    title="UPS low battery, shutting the cluster down"
    priority="urgent"
    tags="battery,rotating_light"
    ;;
  FSD)
    title="UPS forced shutdown in progress"
    priority="urgent"
    tags="battery,rotating_light"
    ;;
  SHUTDOWN)
    title="Host shutting down on UPS power"
    priority="urgent"
    tags="power,rotating_light"
    ;;
  ONLINE)
    title="UPS back on line power"
    priority="default"
    tags="white_check_mark,power"
    ;;
  REPLBATT)
    title="UPS battery needs replacement"
    priority="high"
    tags="battery,warning"
    ;;
  NOCOMM)
    title="UPS communication lost"
    priority="high"
    tags="electric_plug,warning"
    ;;
  *)
    title="UPS event: $EVENT"
    priority="default"
    tags="electric_plug"
    ;;
esac

logger -t ups-notify -- "$title ($msg)"

[ -r "$URL_FILE" ] || exit 0
URL="$(cat "$URL_FILE" 2>/dev/null || true)"
[ -n "$URL" ] || exit 0

# A failed notification must not take upsmon down with it.
curl -fsS --max-time 10 \
  -H "Title: $title" \
  -H "Priority: $priority" \
  -H "Tags: $tags" \
  -d "$msg" "$URL" >/dev/null 2>&1 \
  || logger -t ups-notify -- "ntfy delivery failed for $EVENT"

exit 0
