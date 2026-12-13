#!/usr/bin/env bash
# Converge an msb sandbox to running-with-dockerd, then supervise dockerd.
#
# Usage: ensure-sandbox.sh [SANDBOX_NAME]
# Name resolution: $1, then $SANDBOX_NAME, then SANDBOX_NAME in .env, then "sandbox".
#
# msb start is boot-only by design: it resumes the VM but never re-runs the
# image ENTRYPOINT/CMD, so dockerd (the image CMD) does not come back on its own.
# See docs.microsandbox.dev/sandboxes/commands.
#
# Guard policy, deliberately conservative:
#   running  -> leave alone
#   stopped  -> msb start          (NON-destructive; preserves the root disk)
#   missing  -> <name>.sh, else sandbox.sh (recreate; ONLY when there is nothing to lose)
# A stopped sandbox is never recreated: that would discard anything written to
# the root disk that is not on a mount or a named volume.
#
# msb start aborts with SIGABRT if it races a VM teardown still in flight, so
# retries are handled HERE with backoff, under a lock. Never let systemd drive
# the retry loop: rapid restarts race each other and the sandbox never comes up.
set -uo pipefail

REPO="$(cd "$(dirname "$0")" && pwd)"
MSB="${MSB:-$HOME/.microsandbox/bin/msb}"

resolve_name() {
  local n="${1:-${SANDBOX_NAME:-}}"
  if [ -z "$n" ] && [ -f "$REPO/.env" ]; then
    n="$(awk -F= '/^SANDBOX_NAME=/{gsub(/["'"'"']/,"",$2); print $2}' "$REPO/.env" | tail -1)"
  fi
  printf '%s' "${n:-sandbox}"
}

SANDBOX="$(resolve_name "${1:-}")"
LOCK="${TMPDIR:-/tmp}/ensure-${SANDBOX}.lock"
START_TRIES="${START_TRIES:-6}"
START_BACKOFF="${START_BACKOFF:-10}"

log() { printf '[ensure-sandbox:%s] %s\n' "$SANDBOX" "$*"; }

sandbox_status() {
  "$MSB" ls 2>/dev/null | awk -v n="$SANDBOX" '$1 == n { print $3 }'
}

dockerd_running() {
  "$MSB" exec "$SANDBOX" -- sh -c 'pgrep -x dockerd >/dev/null' >/dev/null 2>&1
}

# msb reports transient lifecycle states while a VM tears down. Acting on them
# races msb's lifecycle lock and aborts with SIGABRT.
wait_for_settled() {
  local i st
  for (( i = 1; i <= 36; i++ )); do
    st="$(sandbox_status)"
    case "$st" in
      draining|starting|stopping) sleep 5 ;;
      *) return 0 ;;
    esac
  done
  log "stuck in transient state '$st'"
  return 1
}

# Poll rather than trusting a single post-start read: status lags the command.
wait_for_running() {
  local i
  for (( i = 1; i <= 12; i++ )); do
    [ "$(sandbox_status)" = "running" ] && return 0
    sleep 5
  done
  return 1
}

start_with_retry() {
  local i out delay=$START_BACKOFF
  for (( i = 1; i <= START_TRIES; i++ )); do
    wait_for_settled || { sleep "$delay"; continue; }
    [ "$(sandbox_status)" = "running" ] && { log "already running"; return 0; }

    out="$("$MSB" start "$SANDBOX" 2>&1 9>&-)"
    printf '%s\n' "$out" | tail -2

    case "$out" in *"already running"*) log "already running"; return 0 ;; esac

    wait_for_running && { log "running (attempt $i)"; return 0; }

    log "start attempt $i/$START_TRIES failed; retrying in ${delay}s"
    sleep "$delay"
    [ "$delay" -lt 60 ] && delay=$(( delay * 2 ))
  done
  log "failed to start after $START_TRIES attempts"
  return 1
}

converge_sandbox() {
  local st
  st="$(sandbox_status)"
  case "$st" in
    running) log "running" ;;
    stopped|crashed) log "$st; starting (non-destructive)"; start_with_retry || return 1 ;;
    "")      local launcher="./sandbox.sh"
             [ -x "$REPO/$SANDBOX.sh" ] && launcher="./$SANDBOX.sh"
             log "MISSING; recreating via $launcher"
             ( cd "$REPO" && SANDBOX_NAME="$SANDBOX" "$launcher" ) 9>&- \
               || { log "$launcher failed"; return 1; } ;;
    draining|starting|stopping)
             log "transient state '$st'; waiting to settle"
             wait_for_settled || return 1
             converge_sandbox; return $? ;;
    *)       log "unexpected status '$st'; refusing to act"; return 1 ;;
  esac
  return 0
}

# Serialize: never let two converge runs race msb's lifecycle lock.
# Every child that can outlive this script gets 9>&-: a VM that inherits the
# lock fd holds the lock for its lifetime and deadlocks every later restart.
exec 9>"$LOCK"
flock 9 || { log "could not acquire lock"; exit 1; }

converge_sandbox || exit 1

# Per-sandbox converge step: <name>.converge.sh runs after the sandbox is up and
# before dockerd, for root-disk state a recreate would lose.
if [ -x "$REPO/$SANDBOX.converge.sh" ]; then
  SANDBOX_NAME="$SANDBOX" MSB="$MSB" "$REPO/$SANDBOX.converge.sh" 9>&- \
    || { log "$SANDBOX.converge.sh failed"; exit 1; }
  log "$SANDBOX.converge.sh done"
fi

exec 9>&-

if dockerd_running; then
  log "dockerd already running; monitoring"
  while dockerd_running; do sleep 15; done
  log "dockerd exited; letting systemd restart us"
  exit 1
fi

# The guest root disk persists across an unclean host shutdown, and so do the
# pid files. After reboot their PIDs belong to other processes, and dockerd
# refuses to start. dockerd is known not to be running here.
"$MSB" exec "$SANDBOX" -- rm -f /var/run/docker.pid /var/run/docker/containerd/containerd.pid \
  || log "could not clear stale pid files"

log "starting dockerd in guest (foreground, supervised by systemd)"
exec "$MSB" exec "$SANDBOX" -- dockerd
