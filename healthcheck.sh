#!/bin/sh
# healthcheck.sh — restart pool nodes whose container health latched unhealthy.
#
# `podman` (and docker) never restart a container because its health verdict
# went bad: the node stays "running" while its tunnel blackholes traffic. A
# healthcheck-driven soft restart closes that gap in a minute instead of waiting
# for the next keep-cold sweep. Tier 1 (plain restart) is enough: the profile
# survives and the entrypoint re-registers only when the peer is really gone.
#
# Usage: ./healthcheck.sh         (systemd user timer, every minute)
# Env: POOL_DIR, STATE_DIR, COUNT, CONTAINER_PREFIX, DOCKER_BIN, FAIL_THRESHOLD
set -u

POOL_DIR="${POOL_DIR:-$(pwd)}"
STATE_DIR="${STATE_DIR:-$POOL_DIR/logs/health}"
COUNT="${COUNT:-5}"
CONTAINER_PREFIX="${CONTAINER_PREFIX:-warp-relay-warp-}"
DOCKER_BIN="${DOCKER_BIN:-docker}"
# The image healthcheck already debounces with its own retries, so a single
# latched verdict is enough by default; raise it for very slow tunnels.
FAIL_THRESHOLD="${FAIL_THRESHOLD:-1}"

mkdir -p "$STATE_DIR"

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

restarted=0
i=1
while [ "$i" -le "$COUNT" ]; do
  cname="${CONTAINER_PREFIX}${i}"
  counter="$STATE_DIR/${i}.failures"
  state="$(timeout 20 "$DOCKER_BIN" inspect --format \
    '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
    "$cname" 2>/dev/null || true)"
  status="${state%% *}"
  health="${state##* }"

  if [ "$status" != running ] || [ "$health" != unhealthy ]; then
    rm -f "$counter"
    i=$((i + 1))
    continue
  fi

  n="$(cat "$counter" 2>/dev/null || echo 0)"
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1))
  printf '%s\n' "$n" > "$counter"
  if [ "$n" -lt "$FAIL_THRESHOLD" ]; then
    log "node #${i}: healthcheck unhealthy (${n}/${FAIL_THRESHOLD}); waiting for another sample"
    i=$((i + 1))
    continue
  fi

  rm -f "$counter"
  log "node #${i}: healthcheck unhealthy (${n}/${FAIL_THRESHOLD}); restarting"
  if timeout 120 "$DOCKER_BIN" restart "$cname" >/dev/null 2>&1; then
    log "node #${i}: restarted"
    restarted=$((restarted + 1))
  else
    log "node #${i}: restart failed"
  fi
  i=$((i + 1))
done

if [ "$restarted" -gt 0 ]; then
  log "restarted ${restarted} node(s)"
fi
exit 0
