#!/usr/bin/env bash
# upsmon SHUTDOWNCMD for dflake-nettop.
#
# Runs as root when upsmon raises FSD (the UPS is at low battery, or an
# operator ran `upsmon -c fsd`). The agents do not run NUT, so they are halted
# here over SSH, before this host. Halting the control plane last keeps the
# API server and etcd alive for the whole agent shutdown.
#
# The UPS itself is powered off after this host halts, by
# /usr/lib/systemd/system-shutdown/nutshutdown: upsmon has written
# POWERDOWNFLAG, so that hook runs `upsdrvctl shutdown` and the UPS cuts the
# load. When mains returns the UPS restores output and the nodes cold-boot.
#
# Usage:
#   ups-shutdown-all.sh              # normal: only acts while on battery
#   ups-shutdown-all.sh --dry-run    # prove SSH/sudo reachability, no shutdown
#   ups-shutdown-all.sh --force      # skip the on-battery guard
set -uo pipefail

UPS="${UPS_NAME:-br1000ms}"
HOSTS="${CLUSTER_HOSTS:-kube1 kube2 kube3 kube4 kube5}"
SSH_USER="${SSH_USER:-pi}"
SSH_KEY="${SSH_KEY:-/home/dflake/.ssh/id_rsa.kube}"
LOCAL_USER="${LOCAL_USER:-dflake}"
WAIT_SECONDS="${WAIT_SECONDS:-180}"
LOG="${LOG:-/var/log/ups-shutdown.log}"

FORCE=0
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    *) printf 'unknown argument: %s\n' "$arg" >&2; exit 2 ;;
  esac
done

log() {
  local line
  line="$(date -Is) $*"
  printf '%s\n' "$line" >> "$LOG" 2>/dev/null || true
  logger -t ups-shutdown -- "$*" 2>/dev/null || true
  printf '%s\n' "$line" >&2
}

# One invocation only: a second SHUTDOWNCMD while the first is still waiting
# for the agents must not start a parallel shutdown.
if [ "$(id -u)" -eq 0 ]; then
  LOCK=/run/ups-shutdown.lock
else
  LOCK="${TMPDIR:-/tmp}/ups-shutdown.lock"
fi
exec 9>>"$LOCK" || exit 0
if ! flock -n 9; then
  log "another shutdown is already in progress; exiting"
  exit 0
fi

STATUS="$(upsc "$UPS" ups.status 2>/dev/null || true)"
log "invoked (status='${STATUS:-unavailable}', force=$FORCE, dry_run=$DRY_RUN)"

LOCAL_HOME="$(getent passwd "$LOCAL_USER" | cut -d: -f6)"
if [ -z "$LOCAL_HOME" ]; then
  LOCAL_HOME="/home/$LOCAL_USER"
fi

# The SSH key belongs to dflake; upsmon calls this script as root, so drop to
# that user for the connections instead of copying a private key into /root.
ssh_to() {
  local host=$1 command=$2
  if [ "$(id -u)" -eq 0 ] && [ "$LOCAL_USER" != "root" ]; then
    runuser -u "$LOCAL_USER" -- env HOME="$LOCAL_HOME" \
      timeout 20 ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 \
      -o StrictHostKeyChecking=accept-new "$SSH_USER@$host" "$command"
  else
    timeout 20 ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 \
      -o StrictHostKeyChecking=accept-new "$SSH_USER@$host" "$command"
  fi
}

if [ "$DRY_RUN" -eq 1 ]; then
  rc=0
  for host in $HOSTS; do
    if ssh_to "$host" 'sudo -n true' >>"$LOG" 2>&1; then
      log "dry run: $host reachable, passwordless sudo works"
    else
      log "dry run: $host FAILED"
      rc=1
    fi
  done
  exit "$rc"
fi

if [ "$FORCE" -ne 1 ] && ! printf '%s' "$STATUS" | grep -qw OB; then
  log "refusing: the UPS is not on battery (status='${STATUS:-unavailable}')"
  exit 0
fi

log "halting agents: $HOSTS"
for host in $HOSTS; do
  ssh_to "$host" 'sudo -n /sbin/shutdown -h now' >>"$LOG" 2>&1 &
done
wait

# Wait for the agents to stop answering, but never longer than WAIT_SECONDS:
# this host still has to shut itself down while the battery lasts.
deadline=$((SECONDS + WAIT_SECONDS))
alive=1
while [ "$SECONDS" -lt "$deadline" ]; do
  alive=0
  for host in $HOSTS; do
    if timeout 2 bash -c "exec 3<>/dev/tcp/$host/22" 2>/dev/null; then
      alive=1
    fi
  done
  [ "$alive" -eq 0 ] && break
  sleep 5
done

if [ "$alive" -eq 0 ]; then
  log "all agents are down"
else
  log "warning: at least one agent still answers after ${WAIT_SECONDS}s; continuing"
fi

log "halting this host"
/sbin/shutdown -h now "UPS low battery"
