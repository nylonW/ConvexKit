#!/usr/bin/env bash
# Builds the Rust core and runs every test, including the integration tests
# against a local Convex backend (and, on macOS, a separate offline pass for
# the SwiftUI suites when no extra arguments are passed).
#
#   scripts/test.sh [arguments for swift test]
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

# Package.swift links the core from ConvexKitFFI.xcframework on macOS, and
# from rust/target/debug elsewhere.
is_macos=false
if [ "$(uname -s)" = Darwin ]; then
  is_macos=true
  scripts/build-xcframework.sh
else
  scripts/build-rust.sh debug
fi

trap 'scripts/test-backend.sh stop' EXIT
scripts/test-backend.sh start

# --manifest-cache none ensures a freshly built local XCFramework is picked
# up even when Package.swift also names a released core URL.
CONVEXKIT_TEST_URL="http://127.0.0.1:3210" swift test --manifest-cache none "$@"

if [ "$is_macos" = true ] && [ "$#" -eq 0 ]; then
  swift test --manifest-cache none --skip-build --filter 'Convex(Paginated)?QueryTests|ConvexUIMessagesSwiftUITests|PreviewSwiftUITests'
fi
