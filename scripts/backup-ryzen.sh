#!/bin/bash
# Incremental backup of dflake-ryzen:/home/dflake/ -> kube5:/srv/nas/Ubuntu/
# Run as local user dflake (uid 1000, gid 1000=gpio) so no sudo/root is needed
# and all transferred files land owned 1000:1000 with their mtimes preserved.
# dflake-ryzen is not always powered on: an unreachable source is a normal
# SKIP (exit 0, logged), not a failed systemd unit. A later timer tries again.
set -euo pipefail

LOCK=/home/dflake/backup-ryzen.lock
LOGDIR=/home/dflake/logs
LOGFILE="$LOGDIR/backup-ryzen.log"
STATE=/home/dflake/backup-ryzen.state
SRC_HOST=dflake@192.168.0.58
SRC=/home/dflake/
DST=/srv/nas/Ubuntu/
SSH_OPTS='ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=4'

mkdir -p "$LOGDIR"
exec 9>"$LOCK"
if ! flock -n 9; then
  echo "$(date -Is) another backup-ryzen run is active; skipping" >> "$LOGFILE"
  exit 0
fi

log() { echo "$(date -Is) $*" >> "$LOGFILE"; }
state() { printf '%s\n' "$(date -Is) $*" > "$STATE"; }

# Gate: do not write to a degraded or unmounted array. This IS a hard failure.
if ! grep -q '^md127 : active raid5' /proc/mdstat || grep -qE 'recovery|resync|reshape|check' /proc/mdstat; then
  log "ABORT: md127 not clean/active"; state "ABORT md127 not clean/active"; exit 1
fi
if ! grep -q '\[5/5\] \[UUUUU\]' /proc/mdstat; then
  log "ABORT: md127 members not all up"; state "ABORT md127 degraded"; exit 1
fi
if ! findmnt -no OPTIONS /srv/nas | grep -qw rw; then
  log "ABORT: /srv/nas not mounted rw"; state "ABORT /srv/nas not rw"; exit 1
fi
if [ ! -d "$DST" ]; then
  log "ABORT: $DST missing"; state "ABORT $DST missing"; exit 1
fi

# Source availability probe: retry briefly in case the machine is waking up.
reachable=0
for attempt in 1 2 3; do
  if ssh -o BatchMode=yes -o ConnectTimeout=10 "$SRC_HOST" true >/dev/null 2>&1; then
    reachable=1; break
  fi
  [ "$attempt" -lt 3 ] && sleep 5
done
if [ "$reachable" -ne 1 ]; then
  log "SKIP: $SRC_HOST unreachable (all 3 probes failed); will retry on next timer"
  state "SKIP source unreachable"
  exit 0
fi

log "START rsync $SRC_HOST:$SRC -> $DST"
# -aH preserves symlinks, perms, times, hardlinks. --no-o/--no-g keep numeric
# 1000:1000 (dflake:gpio) on the target. No --delete: NAS-only history is kept.
set +e
rsync -aH --no-o --no-g --numeric-ids --partial --stats \
  --log-file="$LOGDIR/rsync-detailed.log" \
  -e "$SSH_OPTS" \
  "$SRC_HOST:$SRC" "$DST" >> "$LOGFILE" 2>&1
rc=$?
set -e
if [ "$rc" -eq 255 ]; then
  log "DEFER: rsync lost connection to $SRC_HOST (rc=255); --partial keeps progress for next run"
  state "DEFER connection lost (rc=255)"
  exit 0
fi
if [ "$rc" -ne 0 ]; then
  log "ERROR: rsync exited rc=$rc (see $LOGFILE / $LOGDIR/rsync-detailed.log)"
  state "ERROR rsync rc=$rc"
  exit "$rc"
fi
log "DONE rc=0"
state "OK rsync rc=0"
