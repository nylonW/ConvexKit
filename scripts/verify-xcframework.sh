#!/usr/bin/env bash
# Verifies that ConvexKitFFI.xcframework and PrivacyInfo.xcprivacy meet
# App Store / TestFlight distribution requirements:
#   - All three slices exist (ios-arm64, ios-arm64_x86_64-simulator, macos-arm64_x86_64)
#   - Clean platform separation (no simulator objects in ios-arm64, etc.)
#   - Minimum deployment targets (iOS 17.0 / macOS 14.0)
#   - Headers & modulemap present in every slice
#   - PrivacyInfo.xcprivacy is valid plist XML
#
# Note on dSYMs: ConvexKitFFI ships static libraries (.a), not dynamic
# frameworks. Static libraries do not carry separate .dSYM bundles; Xcode
# generates the app's dSYM when linking the app binary.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
xcfw="$root/ConvexKitFFI.xcframework"
privacy="$root/Sources/ConvexKit/PrivacyInfo.xcprivacy"

[ -d "$xcfw" ] || { echo "Missing $xcfw. Run scripts/build-xcframework.sh first." >&2; exit 1; }
[ -f "$privacy" ] || { echo "Missing $privacy" >&2; exit 1; }

plutil -lint "$xcfw/Info.plist" >/dev/null
plutil -lint "$privacy" >/dev/null

check_slice() {
  local slice="$1"
  local expected_archs="$2"
  local expected_platform="$3"
  local forbidden_platform="$4"
  local expected_minos="$5"
  local lib="$xcfw/$slice/libconvexkit_ffi.a"

  [ -f "$lib" ] || { echo "Missing slice library: $lib" >&2; exit 1; }
  [ -f "$xcfw/$slice/Headers/ConvexKitFFI/ConvexKitFFI.h" ] || { echo "Missing header in $slice" >&2; exit 1; }
  [ -f "$xcfw/$slice/Headers/ConvexKitFFI/module.modulemap" ] || { echo "Missing modulemap in $slice" >&2; exit 1; }

  local archs
  archs="$(lipo -archs "$lib")"
  for arch in $expected_archs; do
    if ! grep -qw "$arch" <<<"$archs"; then
      echo "Slice $slice missing architecture $arch (found: $archs)" >&2
      exit 1
    fi
  done

  local build_versions
  build_versions="$(otool -l "$lib" | grep -A 4 "LC_BUILD_VERSION")"
  if ! grep -q "platform $expected_platform" <<<"$build_versions"; then
    echo "Slice $slice missing expected LC_BUILD_VERSION platform $expected_platform" >&2
    exit 1
  fi
  if [ -n "$forbidden_platform" ] && grep -q "platform $forbidden_platform" <<<"$build_versions"; then
    echo "Slice $slice contains forbidden platform $forbidden_platform objects!" >&2
    exit 1
  fi
  if ! grep -q "minos $expected_minos" <<<"$build_versions"; then
    echo "Slice $slice missing expected minos $expected_minos" >&2
    exit 1
  fi
  echo "OK: $slice (archs: $archs, platform: $expected_platform, minos: $expected_minos)"
}

# Mach-O platform IDs: 1 = MACOS, 2 = IOS, 7 = IOSSIMULATOR
check_slice "ios-arm64" "arm64" 2 7 "17.0"
check_slice "ios-arm64_x86_64-simulator" "arm64 x86_64" 7 2 "17.0"
check_slice "macos-arm64_x86_64" "arm64 x86_64" 1 7 "14.0"

echo "OK: PrivacyInfo.xcprivacy is valid."
echo "All XCFramework App Store verification checks passed."
