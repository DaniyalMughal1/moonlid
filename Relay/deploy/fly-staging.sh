#!/bin/sh
# Deploy a private staging relay to Fly.io (Relay/README.md).
#
#   fly auth login                                     # once, in your browser
#   Relay/deploy/fly-staging.sh [--dry-run] [--yes] <region> [app-name]
#
# <region> is a Fly region code near where the phone will be used (it adds a
# hop: phone, relay, Mac); `fly platform regions` lists them. FLY_ORG picks
# the organization (default: your personal one).
#
# It shows what it will create and what that costs, and asks before doing
# anything (--yes skips the question). --dry-run only prints the commands and
# needs no login. It creates the app if needed (one always-on shared-cpu-1x
# 256 MB machine, no volume, only the free shared IPv4 and IPv6), builds the
# image on Fly's builder, deploys, checks /healthz, and prints the URL to put
# in .env as MOONLID_RELAY_URL. Run it again to redeploy.
#
# Stop the charges: fly apps destroy <app-name>
set -eu

dry_run=0
assume_yes=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry_run=1; shift ;;
    --yes) assume_yes=1; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 64 ;;
    *) break ;;
  esac
done
region="${1:?usage: fly-staging.sh [--dry-run] [--yes] <region> [app-name] (fly platform regions lists regions)}"
app="${2:-moonlid-relay-$(openssl rand -hex 3)}"
relay_dir="$(cd "$(dirname "$0")/.." && pwd)"
org_flag=""
if [ -n "${FLY_ORG:-}" ]; then org_flag="--org $FLY_ORG"; fi

run() {
  if [ "$dry_run" = 1 ]; then
    echo "+ $*"
  else
    "$@"
  fi
}

if [ "$dry_run" = 1 ]; then
  account="(dry run: login not checked)"
  create=1
else
  account="$(fly auth whoami)"
  if fly status --app "$app" >/dev/null 2>&1; then create=0; else create=1; fi
fi
if [ "$create" = 1 ]; then
  action="Create the app $app${FLY_ORG:+ in the organization $FLY_ORG} and deploy it"
else
  action="Redeploy the existing app $app"
fi

cat <<PLAN
Fly.io account: $account
$action in region $region:
  - one shared-cpu-1x machine, 256 MB, always on: about \$2.19 a month, billed by the second
  - outbound transfer: about \$0.02/GB in North America and Europe (more elsewhere);
    the relay sends out what it receives, up to about 8 GB an hour per session at Best
  - the shared IPv4 and IPv6 addresses Fly gives every app: free (no dedicated IPv4)
  - the image builds on Fly's builder (Fly doesn't charge for builders at the time of writing)
Prices as Fly listed them in December 2026; your plan's included usage may cover some of it.
Remove everything and stop the charges with: fly apps destroy $app
PLAN

if [ "$dry_run" = 0 ] && [ "$assume_yes" = 0 ]; then
  printf 'Type yes to go ahead: '
  read -r answer
  if [ "$answer" != "yes" ]; then echo "Nothing created."; exit 1; fi
fi

if [ "$create" = 1 ]; then
  # shellcheck disable=SC2086 # org_flag is empty or two words
  run fly apps create "$app" $org_flag
fi
run fly deploy "$relay_dir" \
  --app "$app" \
  --config "$relay_dir/deploy/fly.toml" \
  --dockerfile "$relay_dir/deploy/Dockerfile" \
  --primary-region "$region" \
  --remote-only --ha=false --yes

url="https://$app.fly.dev"
if [ "$dry_run" = 1 ]; then
  echo "+ curl -fsS $url/healthz"
  echo "Then: MOONLID_RELAY_URL=wss://$app.fly.dev"
  exit 0
fi

# The plan promised no dedicated IPv4: say so if one exists.
if fly ips list --app "$app" 2>/dev/null | grep -qi "v4.*dedicated"; then
  echo "Note: $app has a dedicated IPv4 address, which Fly bills (about \$2 a month)." >&2
  echo "      The relay doesn't need it: see fly ips list --app $app, then fly ips release." >&2
fi

for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  if curl -fsS --max-time 5 "$url/healthz" >/dev/null 2>&1; then
    echo "Relay is up. In .env: MOONLID_RELAY_URL=wss://$app.fly.dev"
    exit 0
  fi
  sleep 5
done
echo "Deployed, but $url/healthz did not answer yet: check 'fly logs --app $app'." >&2
exit 1
