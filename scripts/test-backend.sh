#!/usr/bin/env bash
# Runs the Convex deployment the integration tests talk to.
#
#   scripts/test-backend.sh start   # deploy TestBackend to a local backend
#   scripts/test-backend.sh stop
#
# The backend is Convex's open-source one, which the Convex CLI downloads and
# runs on this machine without an account. It listens on 127.0.0.1:3210.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root/TestBackend"
state="$root/TestBackend/.convex"
log="$state/dev.log"
pidfile="$state/dev.pid"
url="http://127.0.0.1:3210"

# Runs a command in the background, in a process group of its own whose ID
# is the command's PID, which it writes to $pidfile. Linux has setsid for
# that. macOS doesn't, so there it's bash's job control, which gives every
# background job a group of its own.
launch() {
  if command -v setsid >/dev/null; then
    setsid "$@" &
  else
    set -m
    "$@" &
    set +m
  fi
  echo $! >"$pidfile"
}

stop() {
  [ -f "$pidfile" ] || return 0
  local group
  group="$(cat "$pidfile")"
  # The CLI runs the backend as a child, so stop the whole process group,
  # and wait for it to go so the port is free for the next start.
  if kill -TERM -- "-$group" 2>/dev/null; then
    for _ in $(seq 1 40); do
      kill -0 -- "-$group" 2>/dev/null || break
      sleep 0.25
    done
    if kill -0 -- "-$group" 2>/dev/null; then
      kill -KILL -- "-$group" 2>/dev/null || true
      for _ in $(seq 1 20); do
        kill -0 -- "-$group" 2>/dev/null || break
        sleep 0.1
      done
    fi
  fi
  if ! kill -0 -- "-$group" 2>/dev/null; then
    rm -f "$pidfile"
  fi
}

case "${1:-}" in
  start)
    stop
    mkdir -p "$state"
    [ -d node_modules ] || npm install --no-audit --no-fund >/dev/null
    : >"$log"
    trap 'stop; exit 130' INT
    trap 'stop; exit 143' TERM
    trap 'stop' EXIT
    launch env CONVEX_AGENT_MODE=anonymous npx convex dev \
      --typecheck disable --tail-logs disable \
      --local-cloud-port 3210 --local-site-port 3211 \
      >"$log" 2>&1 </dev/null
    for _ in $(seq 1 120); do
      if grep -q "Convex functions ready" "$log"; then
        trap - EXIT INT TERM
        echo "The test backend is ready at $url"
        exit 0
      fi
      if ! kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        break
      fi
      sleep 0.5
    done
    echo "The test backend didn't start. Its log:" >&2
    cat "$log" >&2
    exit 1
    ;;
  stop)
    stop
    ;;
  *)
    echo "usage: $0 start|stop" >&2
    exit 1
    ;;
esac
