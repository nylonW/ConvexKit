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

stop() {
  if [ -f "$pidfile" ]; then
    # The CLI runs the backend as a child, so stop the whole process group.
    kill -TERM -- "-$(cat "$pidfile")" 2>/dev/null || true
    rm -f "$pidfile"
  fi
}

case "${1:-}" in
  start)
    stop
    mkdir -p "$state"
    [ -d node_modules ] || npm install --no-audit --no-fund >/dev/null
    : >"$log"
    CONVEX_AGENT_MODE=anonymous setsid npx convex dev --typecheck disable --tail-logs disable \
      >"$log" 2>&1 </dev/null &
    echo $! >"$pidfile"
    for _ in $(seq 1 120); do
      if grep -q "Convex functions ready" "$log"; then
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
    stop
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
