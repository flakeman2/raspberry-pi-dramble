#!/usr/bin/env bash
# kube5 drive and RAID health snapshot.
#
# Prints the serial -> device mapping, SMART health and temperature for every
# member of the NAS array, the md state, and the monitor log. Read-only: it
# calls smartctl in its default (non-destructive) mode and never mounts or
# assembles anything.
#
# Usage:
#   sudo ./scripts/kube5-drive-health.sh            # local (on kube5)
#   KUBE5=kube5 ./scripts/kube5-drive-health.sh     # over SSH (uses sudo -n)
#
# Environment:
#   KUBE5      optional SSH host; when set the script re-runs itself there
#   ARRAY      md device (default /dev/md127)
#   TEMP_LIMIT warning temperature in Celsius (default 45)
set -uo pipefail

ARRAY="${ARRAY:-/dev/md127}"
NAME="$(basename "$ARRAY")"
TEMP_LIMIT="${TEMP_LIMIT:-45}"

if [ -n "${KUBE5:-}" ]; then
  exec ssh "$KUBE5" "sudo -n env ARRAY='$ARRAY' TEMP_LIMIT='$TEMP_LIMIT' bash -s" < "$0"
fi

echo "== $NAME state =="
cat /proc/mdstat
echo
echo "== detail =="
mdadm --detail "$ARRAY" 2>/dev/null | sed -n '1,24p'
echo
echo "== members =="
printf '%-8s %-18s %-10s %-8s %-6s %s\n' DEVICE SERIAL HEALTH TEMP ROLE NOTE
mapfile -t devices < <(awk -v name="$NAME" '$1 == name && $2 == ":" { for (i = 5; i <= NF; i++) print $i }' /proc/mdstat \
  | sed 's/\[.*\]//; s/[0-9]*$//' | sort -u)
for dev in "${devices[@]}"; do
  serial="$(smartctl -i "/dev/$dev" 2>/dev/null | awk -F: '/Serial Number/ { gsub(/ /, "", $2); print $2 }')"
  health="$(smartctl -H "/dev/$dev" 2>/dev/null | awk -F: '/overall-health/ { gsub(/^ +| +$/, "", $2); print $2 }')"
  temp="$(smartctl -A "/dev/$dev" 2>/dev/null | awk '/Temperature_Celsius/ { print $10; exit }')"
  role="$(mdadm --examine "/dev/${dev}1" 2>/dev/null | awk '/Device Role/ { print $NF }')"
  note=""
  if [ -n "$temp" ] && [ "$temp" -ge "$TEMP_LIMIT" ]; then
    note="HOT (>= ${TEMP_LIMIT}C)"
  fi
  printf '%-8s %-18s %-10s %-8s %-6s %s\n' "$dev" "${serial:-?}" "${health:-?}" "${temp:-?}C" "${role:-?}" "$note"
done
echo
echo "== non-zero SMART attributes (reallocated / pending / CRC) =="
for dev in "${devices[@]}"; do
  smartctl -A "/dev/$dev" 2>/dev/null \
    | awk -v d="$dev" '/Reallocated_Sector_Ct|Current_Pending_Sector|Offline_Uncorrectable|UDMA_CRC_Error_Count/ && $10 != 0 { print d, $0 }'
done
echo "(no output above means all counters are zero)"
echo
echo "== monitor log (last 10 lines) =="
tail -10 "/var/log/${NAME}-rebuild-monitor.log" 2>/dev/null || echo "(no monitor log)"
