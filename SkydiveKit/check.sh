#!/bin/zsh
# Run skydive-check (status, devices, mic-proof, loopback-selftest, recover). Build products go
# outside the repo, like test.sh, because ~/Documents may be synced by iCloud.
set -euo pipefail
cd "$(dirname "$0")"
scratch=${SKYDIVE_BUILD_CACHE:-$HOME/Library/Caches/SkydiveRemote}/SkydiveKit
exec swift run --quiet --scratch-path "$scratch" skydive-check "$@"
