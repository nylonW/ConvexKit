#!/usr/bin/env bash
# Builds the Rust core and runs every test, including the integration tests
# against a local Convex backend.
#
#   scripts/test.sh [arguments for swift test]
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

scripts/build-rust.sh debug
scripts/test-backend.sh start
trap 'scripts/test-backend.sh stop' EXIT

CONVEXKIT_TEST_URL="http://127.0.0.1:3210" swift test "$@"
