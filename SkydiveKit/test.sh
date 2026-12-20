#!/bin/zsh
# Build and test SkydiveKit. Works with full Xcode or with only the Command
# Line Tools (which ship Swift Testing outside the default search paths).
set -euo pipefail
cd "$(dirname "$0")"

extra=()
developer_dir=$(xcode-select -p 2>/dev/null || true)
if [[ $developer_dir == *CommandLineTools* ]]; then
  frameworks="$developer_dir/Library/Developer/Frameworks"
  interop="$developer_dir/Library/Developer/usr/lib"
  extra=(-Xswiftc -F -Xswiftc "$frameworks"
         -Xlinker -F -Xlinker "$frameworks"
         -Xlinker -rpath -Xlinker "$frameworks"
         -Xlinker -rpath -Xlinker "$interop")
fi

# Build products outside the repo: ~/Documents may be synced by iCloud, which
# leaves "name 2.swift" conflict copies inside .build and breaks SwiftPM.
scratch=${SKYDIVE_BUILD_CACHE:-$HOME/Library/Caches/SkydiveRemote}/SkydiveKit
swift test --scratch-path "$scratch" "${extra[@]}" "$@"
