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
# The adapter end-to-end test drives this fixture MCP server as a real child process.
swift build --scratch-path "$scratch" --product skydive-fixture-agent
export SKYDIVE_FIXTURE_AGENT="$(swift build --scratch-path "$scratch" --show-bin-path)/skydive-fixture-agent"
# The Freefall end-to-end tests run the reviewed checkout's brain (dry run, fake planner) when it's present.
checkout=${SKYDIVE_FREEFALL_CHECKOUT:-$HOME/Library/Caches/SkydiveRemote/freefall-research/freefall}
[[ -x $checkout/.venv/bin/python ]] && export SKYDIVE_FREEFALL_CHECKOUT=$checkout
# The runtime the Mac app carries (../scripts/bundle-freefall.sh): the same tests run on it.
bundle=${SKYDIVE_FREEFALL_BUNDLE:-$HOME/Library/Caches/SkydiveRemote/freefall-bundle}
[[ -x $bundle/Freefall/python/bin/python3 ]] && export SKYDIVE_FREEFALL_BUNDLE=$bundle
swift test --scratch-path "$scratch" "${extra[@]}" "$@"
