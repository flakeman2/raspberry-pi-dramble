#!/usr/bin/env bash
# Monitor an md RAID rebuild and flag stalls or hot drives.
#
# Intended for a long recovery/rebuild where nobody is watching the console.
# Writes one line per check to LOG (and stdout, which systemd sends to the
# journal). Exits 0 when the array goes idle, exits 1 if the array disappears.
#
# Usage:
#   md127-rebuild-monitor.sh [/dev/md127]
#
# Environment:
#   INTERVAL      seconds between checks (default 300)
#   TEMP_LIMIT    warn at or above this drive temperature (default 45 C)
#   STALL_LIMIT   consecutive checks with no progress before warning (default 3)
#   LOG           log file (default /var/log/<array>-rebuild-monitor.log)
#
# Example:
#   sudo ARRAY=/dev/md127 INTERVAL=300 TEMP_LIMIT=45 \
#     ./scripts/md127-rebuild-monitor.sh
set -uo pipefail

ARRAY="${1:-${ARRAY:-/dev/md127}}"
NAME="$(basename "$ARRAY")"
INTERVAL="${INTERVAL:-300}"
TEMP_LIMIT="${TEMP_LIMIT:-45}"
STALL_LIMIT="${STALL_LIMIT:-3}"
LOG="${LOG:-/var/log/${NAME}-rebuild-monitor.log}"

mkdir -p "$(dirname "$LOG")"

log() {
  local line
  line="$(date -Is) $*"
  printf '%s\n' "$line" | tee -a "$LOG"
}

# Member block devices (sde1 -> sde) from /proc/mdstat.
member_devices() {
  awk -v name="$NAME" '$1 == name && $2 == ":" { for (i = 5; i <= NF; i++) print $i }' /proc/mdstat \
    | sed 's/\[.*\]//; s/[0-9]*$//' \
    | sort -u
}

temp_for() {
  smartctl -A "/dev/$1" 2>/dev/null \
    | awk '/Temperature_Celsius/ { print $10; exit }'
}

read_sync() {
  action="$(cat "/sys/block/$NAME/md/sync_action" 2>/dev/null || echo missing)"
  completed="$(cat "/sys/block/$NAME/md/sync_completed" 2>/dev/null || echo none)"
  done_s=0
  total_s=0
  if [[ "$completed" =~ ^([0-9]+)[[:space:]]*/[[:space:]]*([0-9]+)$ ]]; then
    done_s="${BASH_REMATCH[1]}"
    total_s="${BASH_REMATCH[2]}"
  fi
}

prev_done=-1
stall=0
log "monitor start: array=$ARRAY interval=${INTERVAL}s temp_limit=${TEMP_LIMIT}C"

while :; do
  read_sync

  if [ "$action" = "missing" ]; then
    log "ERROR: /sys/block/$NAME not found (array missing or stopped)"
    exit 1
  fi

  if [ "$action" = "idle" ]; then
    log "array idle; rebuild complete"
    exit 0
  fi

  pct=0
  if [ "$total_s" -gt 0 ]; then
    pct=$(( done_s * 100 / total_s ))
  fi

  speed="n/a"
  if [ "$prev_done" -ge 0 ] && [ "$done_s" -ge "$prev_done" ] && [ "$INTERVAL" -gt 0 ]; then
    speed=$(( (done_s - prev_done) * 512 / INTERVAL / 1024 / 1024 ))
  fi

  hot=""
  for d in $(member_devices); do
    t="$(temp_for "$d")"
    if [ -n "$t" ] && [ "$t" -ge "$TEMP_LIMIT" ]; then
      hot+=" ${d}=${t}C"
    fi
  done

  if [ "$prev_done" -ge 0 ] && [ "$done_s" -le "$prev_done" ]; then
    stall=$((stall + 1))
  else
    stall=0
  fi

  log "action=$action progress=${pct}% done=${done_s}/${total_s} speed=${speed}MiB/s stall=${stall}${hot:+ HOT:${hot}}"

  if [ "$stall" -ge "$STALL_LIMIT" ]; then
    log "WARNING: no progress for $stall checks (~$((stall * INTERVAL / 60)) min)"
  fi
  if [ -n "$hot" ]; then
    log "WARNING: drive temperature at or above ${TEMP_LIMIT}C:${hot}"
  fi

  prev_done="$done_s"
  sleep "$INTERVAL"
done
