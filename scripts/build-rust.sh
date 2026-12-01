#!/usr/bin/env bash
# Builds the Rust core for this machine and regenerates the Swift bindings.
#
#   scripts/build-rust.sh [debug|release]
#
# The static library ends up in rust/target/<profile>, where Package.swift
# looks for it on Linux. On macOS, Package.swift uses ConvexKitFFI.xcframework
# instead, which scripts/build-xcframework.sh builds.
set -euo pipefail

profile="${1:-debug}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root/rust"

case "$profile" in
  debug) cargo build ;;
  release) cargo build --release ;;
  *) echo "usage: $0 [debug|release]" >&2; exit 1 ;;
esac

out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
cargo run --quiet --features bindgen --bin uniffi-bindgen -- \
  generate --library "target/$profile/libconvexkit_ffi.a" --language swift --out-dir "$out"

cp "$out/ConvexKitFFI.h" "$root/Sources/ConvexKitFFI/include/ConvexKitFFI.h"
cp "$out/ConvexKitBindings.swift" "$root/Sources/ConvexKitBindings/ConvexKitBindings.swift"
echo "Built rust/target/$profile/libconvexkit_ffi.a and updated the Swift bindings."
