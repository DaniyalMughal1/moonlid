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
# Connect from Anywhere: the relay these builds use, if any (Relay/README.md).
# Unset or empty = no relay; the apps work exactly as without the feature.
#   echo "MOONLID_RELAY_URL=wss://relay.example.net" >> .env
export MOONLID_RELAY_URL="${MOONLID_RELAY_URL:-}"
# Agent alerts by push (optional; needs a paid team with Push Notifications):
#   echo "MOONLID_ALERT_PUSH=1" >> .env
#   echo "MOONLID_IOS_ENTITLEMENTS=iOS/AgentAlerts/Push.entitlements" >> .env
export MOONLID_ALERT_PUSH="${MOONLID_ALERT_PUSH:-}"
export MOONLID_IOS_ENTITLEMENTS="${MOONLID_IOS_ENTITLEMENTS:-}"
exec xcodegen generate
