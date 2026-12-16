#!/bin/zsh
# Regenerate the Xcode project. Reads DEVELOPMENT_TEAM from .env (gitignored)
# so personal signing config stays out of the repo:
#   echo "DEVELOPMENT_TEAM=YOURTEAMID" > .env
set -e
cd "$(dirname "$0")"
[[ -f .env ]] && export $(grep -v '^#' .env | xargs)
# Moonlid: your own bundle-ID prefix, so this fork never shares an identity,
# keychain items or permissions with an installed MeowDisplay or an earlier
# build of this fork made under another prefix.
#   echo "BUNDLE_ID_PREFIX=com.yourname.moonlid" >> .env
if [[ -z ${BUNDLE_ID_PREFIX:-} ]]; then
  echo "Set BUNDLE_ID_PREFIX in .env (for example com.yourname.moonlid)." >&2
  exit 1
fi
exec xcodegen generate
