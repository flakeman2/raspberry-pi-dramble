#!/usr/bin/env bash
# md-array-health.sh - watch md RAID arrays and push ntfy alerts.
#
# Covers what a rebuild watcher alone misses: array state, degraded or faulty
# members, SMART health, sector errors and drive temperature, plus rebuild,
# resync, reshape, check and repair progress with stall detection.
#
# Runs as a daemon (the default, for systemd) or once with --once (for cron or
# a manual look). Alerts are deduplicated: one notification per new problem,
# one when it clears, and a re-notify only after RENOTIFY seconds.
#
# Usage:
#   md-array-health.sh [--once] [ARRAY ...]
#
# With no ARRAY, uses $ARRAY, else every array in /proc/mdstat. Arrays may be
# given as /dev/md127 or md127.
#
# Environment:
#   INTERVAL        seconds between checks (default 300)
#   TEMP_LIMIT      warn at or above this drive temperature (default 45)
#   TEMP_CLEAR      clear a temperature alert at or below this (default TEMP_LIMIT-3)
#   STALL_LIMIT     checks without progress before warning (default 3)
#   HEARTBEAT_CHECKS  log a healthy summary every N idle checks (default 12)
#   RENOTIFY        seconds before an unresolved alert is sent again (default 21600)
#   SMART           set 0 to skip smartctl checks (default 1)
#   PENDING_LIMIT   alert above this Current_Pending_Sector count (default 0)
#   OFFLINE_LIMIT   alert above this Offline_Uncorrectable count (default 0)
#   REALLOC_LIMIT   alert above this Reallocated_Sector_Ct count (default 0)
#   CRC_LIMIT       alert above this UDMA_CRC_Error_Count (default 0)
#   WATCH_DISKS     extra whole disks to health-check, e.g. "sdf" (default none)
#   LOG             log file (default /var/log/md-array-health.log)
#   STATE_DIR       state directory (default /var/lib/md-array-health)
#   NTFY_URL        ntfy topic URL; otherwise read from NTFY_URL_FILE
#   NTFY_URL_FILE   file holding the ntfy topic URL
#                   (default /etc/md-array-health/ntfy-url)
#
# Examples:
#   sudo ./scripts/md-array-health.sh --once /dev/md127
#   sudo ARRAY=/dev/md127 INTERVAL=300 TEMP_LIMIT=45 \
#     ./scripts/md-array-health.sh
set -uo pipefail

HOST="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo host)"
INTERVAL="${INTERVAL:-300}"
TEMP_LIMIT="${TEMP_LIMIT:-45}"
TEMP_CLEAR="${TEMP_CLEAR:-$((TEMP_LIMIT - 3))}"
STALL_LIMIT="${STALL_LIMIT:-3}"
HEARTBEAT_CHECKS="${HEARTBEAT_CHECKS:-12}"
RENOTIFY="${RENOTIFY:-21600}"
SMART="${SMART:-1}"
PENDING_LIMIT="${PENDING_LIMIT:-0}"
OFFLINE_LIMIT="${OFFLINE_LIMIT:-0}"
REALLOC_LIMIT="${REALLOC_LIMIT:-0}"
CRC_LIMIT="${CRC_LIMIT:-0}"
WATCH_DISKS="${WATCH_DISKS:-}"
LOG="${LOG:-/var/log/md-array-health.log}"
STATE_DIR="${STATE_DIR:-/var/lib/md-array-health}"
STATE_FILE="${STATE_FILE:-$STATE_DIR/state}"
NTFY_URL_FILE="${NTFY_URL_FILE:-/etc/md-array-health/ntfy-url}"
ONCE=0

usage() {
  sed -n '2,/^set -/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

ARGS=()
for arg in "$@"; do
  case "$arg" in
    --once|-1) ONCE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) ARGS+=("$arg") ;;
  esac
done

want_arrays=()
if [ "${#ARGS[@]}" -gt 0 ]; then
  want_arrays=("${ARGS[@]}")
elif [ -n "${ARRAY:-}" ]; then
  want_arrays=("$ARRAY")
fi

# ---------------------------------------------------------------- logging ---

mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
mkdir -p "$STATE_DIR" 2>/dev/null || true

log() {
  local line
  line="$(date -Is) $*"
  printf '%s\n' "$line" | tee -a "$LOG" 2>/dev/null || printf '%s\n' "$line"
}

# Keep the log from growing without bound on a long-running daemon.
rotate_log() {
  [ -f "$LOG" ] || return 0
  local size
  size=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
  if [ "$size" -gt 5242880 ]; then
    mv -f "$LOG" "$LOG.1" 2>/dev/null || true
  fi
}

readf() { cat "$1" 2>/dev/null || true; }

# ---------------------------------------------------------------- state -----

declare -A S_FIRST=() S_NOTIFIED=() S_CKSUM=() S_TITLE=()
declare -A SEEN=()
declare -A P_ACTION=() P_DONE=() P_TS=() P_STALL=() P_KNOWN=()
declare -A T_TEMP=() HB=()
logged_this_cycle=0

load_state() {
  [ -r "$STATE_FILE" ] || return 0
  local k f n c t
  while IFS=$'\t' read -r k f n c t; do
    [ -n "$k" ] || continue
    S_FIRST[$k]="$f"
    S_NOTIFIED[$k]="${n:-0}"
    S_CKSUM[$k]="${c:-0}"
    S_TITLE[$k]="${t:-$k}"
  done < "$STATE_FILE"
}

save_state() {
  local tmp="$STATE_FILE.tmp.$$" k
  : > "$tmp" 2>/dev/null || return 0
  for k in "${!S_FIRST[@]}"; do
    printf '%s\t%s\t%s\t%s\t%s\n' "$k" "${S_FIRST[$k]}" \
      "${S_NOTIFIED[$k]}" "${S_CKSUM[$k]}" "${S_TITLE[$k]}" >> "$tmp"
  done
  mv -f "$tmp" "$STATE_FILE" 2>/dev/null || rm -f "$tmp"
}

cksum_of() { printf '%s' "$1" | cksum | awk '{print $1}'; }

mark_seen() { SEEN[$1]=1; }

progress_file() { printf '%s/action-%s' "$STATE_DIR" "$1"; }

load_progress() {
  local name=$1 a d t
  P_KNOWN[$name]=0
  P_ACTION[$name]=idle
  P_DONE[$name]=-1
  P_TS[$name]=0
  P_STALL[$name]=0
  local pf
  pf=$(progress_file "$name")
  [ -r "$pf" ] || return 0
  if read -r a d t < "$pf"; then
    case "$a" in
      ''|*[!a-z_]*) return 0 ;;
    esac
    case "${d:-x}" in
      ''|*[!0-9]*) return 0 ;;
    esac
    case "${t:-x}" in
      ''|*[!0-9]*) return 0 ;;
    esac
    P_KNOWN[$name]=1
    P_ACTION[$name]="$a"
    P_DONE[$name]="$d"
    P_TS[$name]="$t"
  fi
}

save_progress() {
  printf '%s\t%s\t%s\n' "$2" "$3" "$4" > "$(progress_file "$1")" 2>/dev/null || true
}

# ---------------------------------------------------------------- ntfy ------

if [ -z "${NTFY_URL:-}" ] && [ -r "$NTFY_URL_FILE" ]; then
  NTFY_URL="$(tr -d '[:space:]' < "$NTFY_URL_FILE")"
fi

send_ntfy() { # title priority tags body
  local title=$1 prio=$2 tags=$3 body=$4
  if [ -z "${NTFY_URL:-}" ]; then
    log "WARNING: ntfy not configured; alert not sent: $title"
    return 0
  fi
  if ! curl -fsS --max-time 15 \
    -H "Title: $title" \
    -H "Priority: $prio" \
    -H "Tags: $tags" \
    --data-binary "$body" "$NTFY_URL" >/dev/null; then
    log "ERROR: ntfy send failed: $title"
  fi
}

priority_for() {
  case "$1" in
    critical) echo 5 ;;
    warning) echo 4 ;;
    *) echo 3 ;;
  esac
}

tags_for() {
  case "$1" in
    critical) echo "rotating_light" ;;
    warning) echo "warning" ;;
    *) echo "information_source" ;;
  esac
}

# One-off notification, not tracked and never resolved.
notify() { # severity title body
  log "NOTIFY[$1] $2 -- $3"
  send_ntfy "$2" "$(priority_for "$1")" "$(tags_for "$1")" "$3"
}

# Tracked alert: sent once, re-sent after RENOTIFY or if the detail changes,
# and resolved when the condition is not seen in a cycle.
alert() { # key severity title body
  local key=$1 sev=$2 title=$3 body=$4 now ck
  now=$(date +%s)
  ck=$(cksum_of "$title|$body")
  logged_this_cycle=1
  SEEN[$key]=1

  if [ -z "${S_FIRST[$key]:-}" ]; then
    S_FIRST[$key]=$now
    S_NOTIFIED[$key]=0
    S_CKSUM[$key]=$ck
    S_TITLE[$key]=$title
    save_state
  fi

  local notified=${S_NOTIFIED[$key]:-0}
  if [ "$notified" -eq 0 ] || [ "${S_CKSUM[$key]:-0}" -ne "$ck" ] \
    || [ $((now - notified)) -ge "$RENOTIFY" ]; then
    log "ALERT[$sev] $title -- $body"
    send_ntfy "$title" "$(priority_for "$sev")" "$(tags_for "$sev")" "$body"
    S_NOTIFIED[$key]=$now
    S_CKSUM[$key]=$ck
    S_TITLE[$key]=$title
    save_state
  fi
}

resolve_missing() {
  local key title cleared=() body
  for key in "${!S_FIRST[@]}"; do
    [ -n "${SEEN[$key]:-}" ] && continue
    title=${S_TITLE[$key]:-$key}
    log "RESOLVED $key"
    if [ "${S_NOTIFIED[$key]:-0}" -gt 0 ]; then
      cleared+=("${title#"$HOST: "}")
    fi
    unset "S_FIRST[$key]" "S_NOTIFIED[$key]" "S_CKSUM[$key]" "S_TITLE[$key]"
  done
  save_state
  [ "${#cleared[@]}" -gt 0 ] || return 0
  body="$(printf -- '- %s\n' "${cleared[@]}")"
  send_ntfy "$HOST: alert cleared" 3 "white_check_mark" "Resolved:${body%$'\n'}"
}

# --------------------------------------------------------------- helpers ----

array_names() {
  if [ "${#want_arrays[@]}" -gt 0 ]; then
    printf '%s\n' "${want_arrays[@]}" | sed 's#^/dev/##'
    return 0
  fi
  awk '$2 == ":" && $1 ~ /^md[0-9]+$/ { print $1 }' /proc/mdstat 2>/dev/null
}

member_parts() { # array name -> partition names (sda1 ...)
  local sys="/sys/block/$1/md" d
  for d in "$sys"/dev-*; do
    [ -e "$d" ] || continue
    printf '%s\n' "${d##*/dev-}"
  done
}

member_disks() { # array name -> unique whole disks
  local part parent
  while read -r part; do
    [ -n "$part" ] || continue
    parent=$(lsblk -no PKNAME "/dev/$part" 2>/dev/null | head -1)
    printf '%s\n' "${parent:-$part}"
  done < <(member_parts "$1") | sort -u
}

member_summary() { # array name -> "sda1=in_sync sdb1=in_sync ..."
  local sys="/sys/block/$1/md" d out=""
  for d in "$sys"/dev-*; do
    [ -e "$d" ] || continue
    out+="${d##*/dev-}=$(readf "$d/state") "
  done
  printf '%s' "${out% }"
}

disk_serial() {
  lsblk -dno SERIAL "/dev/$1" 2>/dev/null | head -1
}

disk_label() { # "sda (serial ...)" when known
  local serial
  serial=$(disk_serial "$1")
  if [ -n "$serial" ]; then printf '%s (%s)' "$1" "$serial"; else printf '%s' "$1"; fi
}

smart_attr() { # id, smartctl -A output on stdin -> first number of RAW_VALUE
  # No early exit: an awk that quits on the first match closes stdin while the
  # upstream printf builtin is still writing, and that race surfaces as
  # "printf: Broken pipe" in the journal. The done flag keeps first-match
  # semantics while draining all of stdin.
  awk -v id="$1" '!done && $1 == id { v=$10; sub(/[^0-9].*$/, "", v); print v + 0; done=1 }'
}

# --------------------------------------------------------------- checks -----

check_disk() { # whole disk name, e.g. sda
  local disk=$1 out temp
  if [ ! -b "/dev/$disk" ]; then
    alert "disk:$disk:missing" critical "$HOST: /dev/$disk missing" \
      "Block device /dev/$disk, a member of an md array, is not present. The drive may have dropped off the bus or failed."
    return
  fi
  [ "$SMART" = "1" ] || return 0
  command -v smartctl >/dev/null 2>&1 || return 0

  out=$(smartctl -H -A -n standby "/dev/$disk" 2>&1)

  # Standby or unreadable right now: keep existing alerts as they are.
  if printf '%s\n' "$out" | grep -i 'STANDBY' >/dev/null; then
    mark_seen "disk:$disk:health"
    mark_seen "disk:$disk:temp"
    mark_seen "disk:$disk:pending"
    mark_seen "disk:$disk:offline"
    mark_seen "disk:$disk:realloc"
    mark_seen "disk:$disk:crc"
    return 0
  fi

  local label health pending offline realloc crc
  label=$(disk_label "$disk")
  # done flag rather than an early exit: see smart_attr.
  health=$(printf '%s\n' "$out" | awk -F': ' '!done && /SMART overall-health/ { print $2; done=1 }')
  pending=$(printf '%s\n' "$out" | smart_attr 197)
  offline=$(printf '%s\n' "$out" | smart_attr 198)
  realloc=$(printf '%s\n' "$out" | smart_attr 5)
  crc=$(printf '%s\n' "$out" | smart_attr 199)
  # N300 reports temperature in attribute 194; some drives use 190.
  temp=$(printf '%s\n' "$out" | smart_attr 194)
  [ -n "$temp" ] || temp=$(printf '%s\n' "$out" | smart_attr 190)
  T_TEMP[$disk]="$temp"

  if [ -n "$health" ] && ! printf '%s' "$health" | grep -i PASSED >/dev/null; then
    alert "disk:$disk:health" critical "$HOST: drive $disk SMART failed" \
      "SMART overall health for /dev/$label reads: ${health:-unavailable}. The drive is reporting failure; plan a replacement."
  fi

  if [ "${pending:-0}" -gt "$PENDING_LIMIT" ]; then
    alert "disk:$disk:pending" critical "$HOST: drive $disk has pending sectors" \
      "/dev/$label reports $pending Current_Pending_Sector (limit $PENDING_LIMIT). Unreadable sectors are waiting for reallocation."
  fi

  if [ "${offline:-0}" -gt "$OFFLINE_LIMIT" ]; then
    alert "disk:$disk:offline" critical "$HOST: drive $disk has uncorrectable sectors" \
      "/dev/$label reports $offline Offline_Uncorrectable (limit $OFFLINE_LIMIT). Data on those sectors is lost."
  fi

  if [ "${realloc:-0}" -gt "$REALLOC_LIMIT" ]; then
    alert "disk:$disk:realloc" warning "$HOST: drive $disk reallocated sectors" \
      "/dev/$label reports $realloc Reallocated_Sector_Ct (limit $REALLOC_LIMIT). Watch for growth."
  fi

  if [ "${crc:-0}" -gt "$CRC_LIMIT" ]; then
    alert "disk:$disk:crc" warning "$HOST: drive $disk CRC errors" \
      "/dev/$label reports $crc UDMA_CRC_Error_Count (limit $CRC_LIMIT). Check the SATA cable and power connection."
  fi

  local tkey="disk:$disk:temp"
  if [ -n "$temp" ] && [ "$temp" -gt 0 ]; then
    if [ "$temp" -ge "$TEMP_LIMIT" ]; then
      alert "$tkey" warning "$HOST: drive $disk hot (${temp}C)" \
        "/dev/$label is at ${temp}C, at or above the ${TEMP_LIMIT}C limit. Improve airflow or reduce load."
    elif [ "$temp" -gt "$TEMP_CLEAR" ]; then
      # Between the clear and warn thresholds: hold an existing alert open.
      mark_seen "$tkey"
    fi
  fi
}

check_array() { # array name, e.g. md127
  local name=$1 sys="/sys/block/$1" state degraded raid_disks parts present
  local action completed done_s total_s pct speed eta

  if [ ! -d "$sys/md" ]; then
    alert "array:$name:missing" critical "$HOST: $name missing" \
      "The md array /dev/$name is not present. It failed to assemble, was stopped, or is still being detected."
    return
  fi

  load_progress "$name"
  state=$(readf "$sys/md/array_state")
  degraded=$(readf "$sys/md/degraded")
  raid_disks=$(readf "$sys/md/raid_disks")
  parts=$(member_parts "$name")
  present=$(printf '%s\n' "$parts" | grep -c . || true)
  action=$(readf "$sys/md/sync_action")

  case "$state" in
    inactive|suspended)
      alert "array:$name:state" critical "$HOST: $name is $state" \
        "Array /dev/$name is in state '$state'. I/O to it is stopped; check dmesg and mdadm --detail."
      ;;
  esac

  if [ "${degraded:-0}" -gt 0 ]; then
    local note=""
    [ -n "$action" ] && [ "$action" != "idle" ] && note=" $action is in progress."
    alert "array:$name:degraded" warning "$HOST: $name degraded" \
      "Array /dev/$name is degraded: ${degraded} of ${raid_disks} devices missing. Members: $(member_summary "$name").${note}"
  fi

  if [ -n "$raid_disks" ] && [ "$present" -lt "$raid_disks" ]; then
    alert "array:$name:members" critical "$HOST: $name has missing members" \
      "Array /dev/$name shows ${present} of ${raid_disks} member devices in sysfs. Members: $(member_summary "$name")."
  fi

  local d dstate
  for d in "$sys"/dev-*; do
    [ -e "$d" ] || continue
    dstate=$(readf "$d/state")
    case "$dstate" in
      *faulty*|removed)
        alert "array:$name:member:${d##*/dev-}:failed" critical \
          "$HOST: $name member ${d##*/dev-} failed" \
          "Member ${d##*/dev-} of /dev/$name is '$dstate'. Replace the drive; the array is running without it."
        ;;
    esac
  done

  # Progress for recover, resync, reshape, check and repair.
  completed=$(readf "$sys/md/sync_completed")
  done_s=0
  total_s=0
  if [[ "$completed" =~ ^([0-9]+)[[:space:]]*/[[:space:]]*([0-9]+)$ ]]; then
    done_s="${BASH_REMATCH[1]}"
    total_s="${BASH_REMATCH[2]}"
  fi

  local now prev_done prev_action speed_mib
  now=$(date +%s)

  if [ -n "$action" ] && [ "$action" != "idle" ] && [ "$total_s" -gt 0 ]; then
    logged_this_cycle=1
    pct=$((done_s * 100 / total_s))
    speed="n/a"
    eta="n/a"
    speed_mib=0
    if [ "${P_DONE[$name]:--1}" -ge 0 ] && [ "${P_TS[$name]:-0}" -gt 0 ] \
      && [ "$done_s" -gt "${P_DONE[$name]}" ]; then
      local elapsed=$((now - P_TS[$name]))
      if [ "$elapsed" -gt 0 ]; then
        speed_mib=$(((done_s - P_DONE[$name]) * 512 / elapsed / 1024 / 1024))
        speed="${speed_mib}MiB/s"
        if [ "$speed_mib" -gt 0 ]; then
          local remain_s=$(((total_s - done_s) * 512 / (speed_mib * 1024 * 1024)))
          eta="$((remain_s / 3600))h $(((remain_s % 3600) / 60))m"
        fi
      fi
    fi

    prev_action=${P_ACTION[$name]:-idle}
    if [ "$prev_action" != "$action" ]; then
      if [ "${P_KNOWN[$name]:-0}" = "1" ]; then
        case "$action" in
          recover|resync|reshape)
            notify info "$HOST: $name $action started" \
              "Array /dev/$name started '$action' at ${pct}% of ${total_s} sectors."
            ;;
        esac
      fi
      P_STALL[$name]=0
    fi

    prev_done=${P_DONE[$name]:--1}
    if [ "$prev_done" -ge 0 ] && [ "$done_s" -le "$prev_done" ]; then
      P_STALL[$name]=$(( ${P_STALL[$name]:-0} + 1 ))
    else
      P_STALL[$name]=0
    fi

    log "action=$action progress=${pct}% done=${done_s}/${total_s} speed=${speed} eta=${eta} stall=${P_STALL[$name]}"

    if [ "${P_STALL[$name]}" -ge "$STALL_LIMIT" ]; then
      alert "array:$name:stall" warning "$HOST: $name $action stalled" \
        "Array /dev/$name '$action' has made no progress for ${P_STALL[$name]} checks (~$((P_STALL[$name] * INTERVAL / 60)) min) at ${pct}%. Check dmesg, drive health and temperatures."
    fi

    P_ACTION[$name]="$action"
    P_DONE[$name]="$done_s"
    P_TS[$name]="$now"
    P_KNOWN[$name]=1
    save_progress "$name" "$action" "$done_s" "$now"
  else
    if [ "${P_KNOWN[$name]:-0}" = "1" ] && [ "${P_ACTION[$name]:-idle}" != "idle" ]; then
      case "${P_ACTION[$name]}" in
        recover|resync|reshape)
          notify info "$HOST: $name ${P_ACTION[$name]} complete" \
            "Array /dev/$name finished '${P_ACTION[$name]}'. Array state: ${state:-unknown}. Plan a full check next."
          ;;
        *)
          log "${P_ACTION[$name]} complete: $name mismatch_cnt=$(readf "$sys/md/mismatch_cnt")"
          ;;
      esac
    fi
    P_ACTION[$name]=idle
    P_DONE[$name]=-1
    P_TS[$name]=0
    P_STALL[$name]=0
    P_KNOWN[$name]=1
    save_progress "$name" idle 0 0
  fi

  # Healthy idle summary: every HEARTBEAT_CHECKS cycles, and always for --once.
  if [ -z "$action" ] || [ "$action" = "idle" ]; then
    logged_this_cycle=1
    HB[$name]=$(( ${HB[$name]:-0} + 1 ))
    if [ "$ONCE" = "1" ] || [ "${HB[$name]}" -ge "$HEARTBEAT_CHECKS" ]; then
      HB[$name]=0
      local temps="" disk t
      for disk in $(member_disks "$name"); do
        t="${T_TEMP[$disk]:-}"
        [ -n "$t" ] && temps+="${disk}=${t}C "
      done
      log "healthy: $name state=${state:-unknown} members=${present}/${raid_disks} idle${temps:+ temps: ${temps% }}"
    fi
  else
    HB[$name]=0
  fi
}

# ------------------------------------------------------------------ main ----

load_state

if [ "$ONCE" = "1" ]; then
  log "check start: arrays=${want_arrays[*]:-auto} interval=once temp_limit=${TEMP_LIMIT}C"
else
  log "monitor start: interval=${INTERVAL}s temp_limit=${TEMP_LIMIT}C stall_limit=${STALL_LIMIT} ntfy=$( [ -n "${NTFY_URL:-}" ] && echo configured || echo 'not configured' )"
fi

while :; do
  logged_this_cycle=0
  SEEN=()
  rotate_log

  arrays=$(array_names)
  if [ -z "$arrays" ]; then
    alert "host:noarrays" warning "$HOST: no md arrays found" \
      "No md arrays are present on $HOST. If one was expected, check that it assembled."
    log "no md arrays found"
  else
    for name in $arrays; do
      check_array "$name"
      for disk in $(member_disks "$name"); do
        check_disk "$disk"
      done
    done

    for disk in $WATCH_DISKS; do
      check_disk "$disk"
    done
  fi

  # Resolve anything that was not seen this cycle.
  resolve_missing

  if [ "$logged_this_cycle" = "0" ]; then
    log "ok: $(echo "$arrays" | tr '\n' ' ')healthy, no alerts"
  fi

  if [ "$ONCE" = "1" ]; then
    if [ "${#S_FIRST[@]}" -gt 0 ]; then
      exit 1
    fi
    exit 0
  fi

  sleep "$INTERVAL"
done
