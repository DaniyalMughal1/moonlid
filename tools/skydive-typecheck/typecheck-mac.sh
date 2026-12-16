#!/bin/zsh
# Type-checks the OpenSidecarMac target's Swift sources with swiftc, for
# machines that have only the Command Line Tools (no Xcode). It is a
# compile gate, not a build: no asset catalogs, string catalogs, signing or
# linking. Use Xcode (`xcodebuild`) for real builds.
#
#   tools/skydive-typecheck/typecheck-mac.sh            # with SkydiveKit (+ iOS/SkydivePhoneHost.swift)
#   tools/skydive-typecheck/typecheck-mac.sh --upstream # baseline: run on an unmodified v2.2.0 checkout
set -euo pipefail
here=${0:A:h}
repo=${here:h:h}
deps=$here/deps
mode=${1:-}
# Build products live outside the repo: ~/Documents may be synced by iCloud,
# which leaves "name 2.swift" conflict copies inside .build and breaks SwiftPM.
cache=${SKYDIVE_BUILD_CACHE:-$HOME/Library/Caches/SkydiveRemote}
deps_build=$cache/typecheck-deps
kit_build=$cache/SkydiveKit

# Where a SwiftPM build leaves .swiftmodule files: debug/Modules with the
# Command Line Tools' build system, the bin path itself with Xcode's.
modules_of() {
  local bin=$(swift build --package-path "$1" --scratch-path "$2" --show-bin-path)
  [[ -d $bin/Modules ]] && echo "$bin/Modules" || echo "$bin"
}

# Upstream's pinned packages (project.yml), built once with SwiftPM.
swift build --package-path "$deps" --scratch-path "$deps_build" >/dev/null
pinned_modules=$(modules_of "$deps" "$deps_build")
sparkle=$deps_build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64
boringssl=$deps_build/checkouts/swift-crypto/Sources/CCryptoBoringSSL/include/module.modulemap

sources=("${(@f)$(find "$repo/Mac" "$repo/Shared" "$repo/MacReceiver" -name '*.swift' \
  ! -name 'OpenSidecarMacReceiverApp.swift' | sort)}")

extra=()
if [[ $mode != --upstream ]]; then
  swift build --package-path "$repo/SkydiveKit" --scratch-path "$kit_build" --target SkydiveMac >/dev/null
  swift build --package-path "$repo/SkydiveKit" --scratch-path "$kit_build" --target SkydiveTrayUI >/dev/null
  swift build --package-path "$repo/SkydiveKit" --scratch-path "$kit_build" --target SkydivePhone >/dev/null
  swift build --package-path "$repo/SkydiveKit" --scratch-path "$kit_build" --target SkydiveAgents >/dev/null
  extra=(-I "$(modules_of "$repo/SkydiveKit" "$kit_build")")
  # The iPhone host uses no UIKit, so it is checked here against the macOS
  # build of the shared receiver. The rest of iOS/ needs the iOS SDK (Xcode).
  sources+=("$repo/iOS/SkydivePhoneHost.swift")
fi

echo "Type-checking ${#sources} files (${mode:-with SkydiveKit})…"
swiftc -typecheck \
  -target arm64-apple-macos14.0 -swift-version 6 \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -import-objc-header "$repo/Mac/OpenSidecarMac-Bridging-Header.h" \
  -I "$pinned_modules" -F "$sparkle" -Xcc -fmodule-map-file="$boringssl" \
  "${extra[@]}" \
  "${sources[@]}"
echo "OK"
