#!/usr/bin/env bash
# Builds the Rust core for Apple platforms and packs it as
# ConvexKitFFI.xcframework, which Package.swift uses on macOS.
#
#   scripts/build-xcframework.sh
#
# Needs a Mac with Xcode and the Rust targets below:
#
#   rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios \
#       aarch64-apple-darwin x86_64-apple-darwin
#
# This script has not been run yet: ConvexKit has so far been developed on
# Linux. Treat it as a starting point.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root/rust"
lib=libconvexkit_ffi.a

for target in aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios aarch64-apple-darwin x86_64-apple-darwin; do
  cargo build --release --target "$target"
done

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The Swift half of the bindings, and the C header that goes into the
# framework.
cargo run --quiet --features bindgen --bin uniffi-bindgen -- \
  generate --library "target/aarch64-apple-darwin/release/$lib" --language swift --out-dir "$work/bindings"
cp "$work/bindings/ConvexKitFFI.h" "$root/Sources/ConvexKitFFI/include/ConvexKitFFI.h"
cp "$work/bindings/ConvexKitBindings.swift" "$root/Sources/ConvexKitBindings/ConvexKitBindings.swift"

# In a directory of their own, so they don't collide with the headers of
# other static frameworks in the same app.
headers="$work/headers/ConvexKitFFI"
mkdir -p "$headers"
cp "$work/bindings/ConvexKitFFI.h" "$headers/"
cat >"$headers/module.modulemap" <<'MODULEMAP'
module ConvexKitFFI {
    header "ConvexKitFFI.h"
    export *
}
MODULEMAP

# One library per platform, with every architecture of that platform in it.
mkdir -p "$work/ios-simulator" "$work/macos"
lipo -create "target/aarch64-apple-ios-sim/release/$lib" "target/x86_64-apple-ios/release/$lib" \
  -output "$work/ios-simulator/$lib"
lipo -create "target/aarch64-apple-darwin/release/$lib" "target/x86_64-apple-darwin/release/$lib" \
  -output "$work/macos/$lib"

rm -rf "$root/ConvexKitFFI.xcframework"
xcodebuild -create-xcframework \
  -library "target/aarch64-apple-ios/release/$lib" -headers "$work/headers" \
  -library "$work/ios-simulator/$lib" -headers "$work/headers" \
  -library "$work/macos/$lib" -headers "$work/headers" \
  -output "$root/ConvexKitFFI.xcframework"
echo "Built ConvexKitFFI.xcframework for iOS, the iOS simulator and macOS."
