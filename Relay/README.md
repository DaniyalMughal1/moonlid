# Moonlid relay (Connect from Anywhere)

A small, self-hostable rendezvous and relay so a paired iPhone or iPad can reach its Mac from
any network: no VPN, account, address, router change or open port on the Mac. It is optional.
A build without a relay URL never contacts one and works exactly as before; its Remote Access
settings only say that it has no relay.
USB, Wi-Fi, peer-to-peer and Tailscale stay first and independent either way.

- `Kit/`: the wire format and the Swift client both apps use (`MoonlidRelayProtocol`,
  `MoonlidRelayClient`). Apple platforms use CryptoKit; Linux uses swift-crypto.
- `Server/`: the service (`moonlid-relay`, SwiftNIO). One process, one event loop, no disk
  except an optional revocation list, no database.
- `deploy/`: a Dockerfile, a Caddyfile, a Compose file and a systemd unit for a private host.

## What the relay can and can't do

The relay carries the same pinned, mutual TLS 1.3 stream the devices use on Wi-Fi, as opaque
binary WebSocket messages. It terminates only the outer `wss://` connection.

| The relay sees | The relay never sees |
|---|---|
| That a pair exists, as a 128-bit ID derived from two public keys made only for the relay | Screen, audio, voice, input, clipboard, files, text, names of devices or apps |
| When the Mac is online (its presence connection) and when a stream opens or closes | The Moonlid pairing keys or the TLS session keys inside the stream |
| Byte counts and timing of each stream, and the devices' IP addresses (from TCP) | The iPhone's request (signed for the Mac; the relay forwards it unopened) |

A relay message or ticket authorizes nothing on its own. The Mac checks the iPhone's signed
request (its enrolled key, a 2-minute clock window, a one-time nonce and the exact current pairing
pin) and then only *dials*. The session that follows goes through Moonlid's pinned TLS handshake,
connection approval, input grants, App Lock and the Mac lock exactly as on Wi-Fi. A stolen ticket
can't complete that handshake, and a compromised relay can only drop or delay bytes.

Relay credentials are separate from pairing: each side makes a fresh P-256 key for the relay
(Secure Enclave when available) after the person turns the feature on and someone at the Mac
allows it, over the already-pinned session. They stay in each device's Keychain (this device
only). Forget, Block, re-pairing or turning the feature off revokes the pair at the relay and
ends its live streams. Discovery's Bonjour codes are never used to authenticate.

What the service logs: start-up, `presence on/off pair:abcdef`, `attempt`, `stream open/closed`
with a byte count, `revoked`, and with agent alert push on, `push registered/sent/dropped/failed
pair:abcdef` with Apple's status. No IP addresses, tokens or payloads. `--quiet` turns logging off.

## How a connection works

1. The Mac keeps one outbound WebSocket to `/v1/control` while any device has the feature on.
   It answers a fresh challenge with one signature per pair (its presence).
2. The iPhone opens `/v1/control` only when it needs the Mac (Connect, or recovery after a lost
   route, or once at launch to register for agent alert push when that's set up), proves its own
   key, and sends `connect` with its sealed request.
3. The service issues one single-use, role-bound ticket per side (20 s to join) and sends the
   Mac `incoming` with the request. The Mac verifies the request; if it dials, both sides open
   `/v1/stream` with their tickets and the service joins them.
4. The Mac is the inner TLS client and the iPhone the server, as on Wi-Fi. Each side runs a
   loopback adapter scoped to that one attempt and the expected peer pin, so the existing
   session code is unchanged. The apps classify the route as Remote ("Relay"), cost it by the
   outer network path (cellular stays cellular), and adapt quality.
5. Either side closing, the relay dying, or revocation closes both ends. Nothing is replayed;
   the apps take their usual recovery path.

Bounds the service enforces (`Kit/Sources/MoonlidRelayProtocol/RelayProtocol.swift`,
`RelayLimits`): 8 KiB control and 64 KiB stream messages, 20 s ticket lifetime and setup time,
45 s stream idle timeout, 10 s to authenticate, 12 connect requests per pair per minute, 2
pending attempts and 2 live streams per pair, 8 MB/s per pair with backpressure (1 MiB high
water per connection), 16 pairs per presence, 2048 connections in total.

## Run it locally

```bash
swift run --package-path Relay/Server --scratch-path ~/Library/Caches/Moonlid/relay moonlid-relay --port 8787
```

It listens on `127.0.0.1:8787` (plain `ws://`, for this machine only). `curl
http://127.0.0.1:8787/healthz` answers `ok`. Options: `--host`, `--port`, `--revocations FILE`,
`--quiet`, or the same as `MOONLID_RELAY_HOST`, `MOONLID_RELAY_PORT`, `MOONLID_RELAY_REVOCATIONS`;
the optional APNs provider has four more ("Agent alert push" below).

Debug builds of the apps accept a loopback `ws://` relay from the environment, so no rebuild is
needed to try it with the Mac app and an iOS Simulator on the same Mac (pair them first, then
turn on Connect from Anywhere from the simulator while connected):

```bash
open -n --env MOONLID_RELAY_URL=ws://127.0.0.1:8787 --env MOONLID_RELAY_ONLY=1 \
  --env MOONLID_E2E_TRUST=relaytest "<path to the Debug Moonlid.app>"
SIMCTL_CHILD_MOONLID_RELAY_URL=ws://127.0.0.1:8787 SIMCTL_CHILD_MOONLID_RELAY_ONLY=1 \
  xcrun simctl launch <simulator> <your prefix>.ios
```

`MOONLID_RELAY_ONLY=1` (debug only) turns off the Mac's local dialing and the iPhone's other
remote routes, to prove the relay path. Release builds ignore both variables and accept only
`wss://`.

## Tests

```bash
swift test --package-path Relay/Kit --scratch-path ~/Library/Caches/Moonlid/relay-kit
swift test --package-path Relay/Server --scratch-path ~/Library/Caches/Moonlid/relay
```

The app-level end-to-end tests run the real `moonlid-relay` process with the apps' own TLS,
request checks and loopback adapters (`MacTests/RelayAppEndToEndTests.swift`). They skip unless
pointed at a built relay:

```bash
swift build --package-path Relay/Server --scratch-path ~/Library/Caches/Moonlid/relay --product moonlid-relay
TEST_RUNNER_MOONLID_RELAY_BINARY=$HOME/Library/Caches/Moonlid/relay/debug/moonlid-relay \
  xcodebuild test -project MeowDisplay.xcodeproj -scheme OpenSidecarMac -destination 'platform=macOS' \
  -only-testing:OpenSidecarMacTests/RelayAppEndToEndTests
```

Add `TEST_RUNNER_MOONLID_RELAY_BENCH=1` for the throughput benchmark
(`TEST_RUNNER_MOONLID_RELAY_BENCH_MIB` sets its size, default 160).

The same tests run against a deployed relay (or the Linux image on this Mac) with
`TEST_RUNNER_MOONLID_RELAY_URL=wss://relay.example.net` instead of the binary. All but the one
that stops the relay run, over the real network.

On Linux, where the relay is deployed, the end-to-end tests can't run (they use
Network.framework), but `RelayHealthTests` does: it proves the listener accepts and answers
connections. Run the server tests in the build image, from the repository root:

```bash
docker run --rm -v "$PWD/Relay":/src:ro swift:6.2-noble bash -c \
  'cp -r /src /tmp/relay && rm -rf /tmp/relay/*/.build /tmp/relay/Kit/.swiftpm && swift test --package-path /tmp/relay/Server'
```

## Point a build at a relay

Only the Mac needs the relay's URL. An iPhone, iPad or Mac Receiver learns it from its Mac when
Connect from Anywhere is set up, inside the pinned session, so any build of them from this
release works with any relay. Add the URL to `.env` and regenerate, and the Mac app built from
that checkout offers it:

```bash
echo "MOONLID_RELAY_URL=wss://relay.example.net" >> .env
./generate.sh
```

A debug Mac build also takes it at launch, with no rebuild:
`open -n "Moonlid Dev.app" --env MOONLID_RELAY_URL=wss://relay.example.net`.

Leave it unset for a build with no relay. The URL is part of each device's enrollment; changing
it later means turning the feature off and on again on each device.

## Agent alert push (optional)

When a coding agent on the Mac (Claude Code, Codex) needs a decision or finished its turn, the Mac
tells the enrolled iPhone. Over the direct link that works while connected. With an APNs provider
configured here, the relay can also show a visible notification on a locked, suspended or distant
iPhone. Without one (the default) nothing changes: `ready` looks as before, and the relay answers
each push request `unavailable`, so the apps say "While connected" honestly.

| The relay sees, with push on | The relay never sees |
|---|---|
| The pair ID, the iPhone's APNs device token and environment (sandbox or production) for it, and an optional random tag the iPhone picks per Mac | Prompts, file paths, commands, tool names, transcripts, device or Mac names, any text at all |
| Per alert: its kind (needs you, ready, stopped, test), a sound preset, an opaque event ID, a reminder index, an expiry, and when it was sent | Which agent, project or session; anything inside the Moonlid session |

The notification is fixed: title "Moonlid", one of four bodies ("An agent needs you", "An agent is
ready", "An agent stopped", "Test notification"), a preset sound file (`Moonlid-Needs-You.wav`,
`Moonlid-Ready.wav`, `Moonlid-Custom-Needs-You.wav`, `Moonlid-Custom-Ready.wav`) or none, a fixed
thread per kind, the app's notification category (`MOONLID_AGENT_ALERT`: its Got It action and the
text shown when previews are hidden), and only the custom keys `e` (event ID), `r` (reminder), `k` (kind) and `m` (the
tag, when one was registered). Reminders of one event reuse its ID as the APNs collapse ID, so the
newest replaces the older one. Apple sees the same.

How it works: the iPhone registers its token on its own authenticated control connection, for a
pair it proved (`pushRegister`; again when the token rotates; `pushUnregister` to stop). The Mac
sends `alert` on its presence, for a pair it proved, and gets one `alertResult`: `sent`,
`noRegistration`, `rateLimited`, `unavailable` or `rejected`. A registration never crosses pairs;
revoking the pair, or APNs answering 410 Unregistered or 400 BadDeviceToken, drops it. Registrations
live in memory only: a restart forgets them until each iPhone registers again (the app does at
launch). Bounds (`RelayLimits`): 20 alerts per pair per minute after a burst of 5, 10 registration
changes per pair per minute, expiry clamped to 10…900 s, 64 APNs requests in flight, 10,000
registrations.

Configuration (all four, or none; the relay refuses to start with some):

| Option | Environment | What |
|---|---|---|
| `--apns-key FILE` | `MOONLID_RELAY_APNS_KEY` | The APNs auth key (`.p8`) from Apple's developer site |
| `--apns-key-id ID` | `MOONLID_RELAY_APNS_KEY_ID` | Its 10-character key ID |
| `--apns-team-id ID` | `MOONLID_RELAY_APNS_TEAM_ID` | The 10-character team ID |
| `--apns-topic ID` | `MOONLID_RELAY_APNS_TOPIC` | The iPhone app's bundle ID |

The key stays on the relay host, readable only by the service's user (for example
`chmod 0400`, owned by `moonlid-relay`); it is never logged or sent anywhere. The relay signs a
short-lived ES256 provider token with it (renewed every 50 minutes) and talks HTTP/2 to
`api.sandbox.push.apple.com` or `api.push.apple.com`, per the token's environment. On Linux that
goes through Foundation's URLSession, which needs libcurl with HTTP/2 and the CA certificates; the
Docker image installs both. On Fly.io, the key can reach the machine as a file through a secret
(`[[files]]` with `secret_name` in `fly.toml`, the secret holding the key base64-encoded), with the
other three as secrets or `[env]`.

Test it locally (no Apple servers: a fake transport and a local HTTP stand-in for APNs):

```bash
swift test --package-path Relay/Kit --scratch-path ~/Library/Caches/Moonlid/relay-kit --filter RelayAlert
swift test --package-path Relay/Server --scratch-path ~/Library/Caches/Moonlid/relay --filter RelayAlert
```

On real devices it needs a paid Apple Developer team: an App ID with Push Notifications on, an APNs
key, and the `aps-environment` entitlement in the iPhone build (development builds get sandbox
tokens; TestFlight and App Store builds production ones). To build that iPhone app, add
`MOONLID_ALERT_PUSH=1` and `MOONLID_IOS_ENTITLEMENTS=iOS/AgentAlerts/Push.entitlements` to `.env`
and regenerate. A build without them, or signed with a free Personal Team, can't receive pushes,
so it stays "While connected".

## Private staging deployment

Two ways: Fly.io (no server to manage, no DNS needed) or your own small Linux host.

### On Fly.io

Fly's edge terminates the outer TLS on 443 and forwards to the relay; Moonlid's own pinned TLS
stays inside, so Fly sees only opaque bytes, like the relay. One shared-cpu-1x 256 MB machine,
always on (the Mac's presence connection must stay up), no volume. Billed by Fly: the machine
(about $2 a month) plus outbound transfer (about $0.02/GB in North America and Europe).

```bash
fly auth login                                        # once, in your browser
Relay/deploy/fly-staging.sh --dry-run <region>        # prints the plan and commands; no login needed
Relay/deploy/fly-staging.sh <region> [app-name]       # fly platform regions lists region codes
```

It shows the account, the app, what it will create and what that costs, and waits for `yes`
before creating anything. Then it creates the app, builds the image on Fly's build service
(the `Relay` folder's sources are uploaded to it; Fly doesn't charge for builds at the time of
writing), deploys, checks `/healthz` and prints the `MOONLID_RELAY_URL` to use. Fly gives the
app a free shared IPv4 and IPv6 address; the script warns if a billed dedicated IPv4 ever
appears. Run it again to redeploy (open sessions drop and reconnect by themselves);
`fly apps destroy <app-name>` removes everything and stops the charges.

Revocations are kept in the machine only, so a redeploy forgets them: fine for staging, since
turning Connect from Anywhere off also deletes the keys on both devices. Shared CPUs run on a
small guaranteed share of a core with bursts: one Best-quality session used under 1% of an
Apple silicon core here, but watch the machine's CPU in Fly's dashboard during the first test.

### On your own host

What you need:

- **A small Linux host with a public IPv4 address**, close to where you'll use the phone (it adds
  one hop: phone → relay → Mac). 1 vCPU, 512 MB to 1 GB memory and 10 GB disk is plenty for a
  handful of people; the deciding factor is transfer (below). Any VPS provider works.
- **A DNS name** for it, such as `relay.example.net` (an A record, plus AAAA if it has IPv6).
- **Ports 80 and 443 open** (80 only for the TLS certificate's HTTP challenge), and SSH.
- **A TLS terminator** in front of the relay. The Caddyfile here gets and renews a Let's Encrypt
  certificate by itself.

No secrets, accounts or credentials live on the host, unless you turn on agent alert push (below),
which needs your APNs key there. The relay keeps no user data; the optional revocation list holds
only pair IDs.

#### With Docker Compose

```bash
git clone <this repository> && cd <it>/Relay
RELAY_DOMAIN=relay.example.net docker compose -f deploy/compose.yaml up -d --build
```

#### With systemd and Caddy

```bash
# On the host (Ubuntu 24.04 shown), with the Swift 6 toolchain from swift.org installed:
swift build -c release --package-path Relay/Server --product moonlid-relay
sudo install -m 0755 Relay/Server/.build/release/moonlid-relay /usr/local/bin/
sudo useradd --system --no-create-home --shell /usr/sbin/nologin moonlid-relay
sudo install -m 0644 Relay/deploy/moonlid-relay.service /etc/systemd/system/
sudo systemctl enable --now moonlid-relay
# Caddy (apt install caddy), then put deploy/Caddyfile in /etc/caddy/Caddyfile with your domain.
sudo systemctl reload caddy
```

Check it: `curl https://relay.example.net/healthz` answers `ok`. The relay itself listens only on
`127.0.0.1:8787`; only Caddy is reachable from outside.

Operations: `journalctl -u moonlid-relay` for the log, `systemctl restart moonlid-relay` to
restart (devices reconnect by themselves, usually within about a minute). Revocations survive restarts in
`/var/lib/moonlid-relay/revocations`. There's nothing to back up.

## Staging test on real devices

1. **Smoke test from the Mac**, before any device: the app's end-to-end tests over the real
   internet, through Fly's edge (a few MB; add the benchmark with a small size if you like):

   ```bash
   TEST_RUNNER_MOONLID_RELAY_URL=wss://<app>.fly.dev \
     xcodebuild test -project MeowDisplay.xcodeproj -scheme OpenSidecarMac -destination 'platform=macOS' \
     -only-testing:OpenSidecarMacTests/RelayAppEndToEndTests
   ```

2. **Builds.** The Mac: a debug build from this checkout with the relay URL (above); quit any
   other Moonlid on that Mac first, since they share ports. The iPhone: a build from this checkout,
   signed for the device. A separate bundle prefix in `.env` keeps it apart from an installed
   Moonlid (its own keychain and pairings) at the cost of new App IDs on the signing team.

3. **Set up.** Pair (the Mac's Codes Match needs its owner), accept the "Connect from anywhere?"
   card on the iPhone, and allow it on the Mac.

4. **Moves**, with the session streaming and input allowed. After each, note what the Home row
   and the Mac say:

   | Move | Expect |
   |---|---|
   | Home Wi-Fi → turn Wi-Fi off (5G) | Reconnecting, then Remote · Relay |
   | 5G → another Wi-Fi (campus, hotspot) | stays on the relay, or moves without a second display |
   | Back on home Wi-Fi | back to Local after the return dwell, no flapping |
   | Launch the app away from home | connects through the relay without touching anything |
   | Drop the network during Talk | the hold is cancelled and keys released; nothing is replayed |
   | Mac asleep, offline or Moonlid quit | Mac unreachable; nothing loops |
   | Disconnect on the iPhone | stays disconnected |
   | Turn Off on either side | the relay refuses that pair from then on |

5. **Numbers.** Each recovery writes `recoveryTiming:` lines to the iPhone's log (Settings >
   Connection Log, Share), from the loss to the first picture and to input being allowed again,
   with the route before and after. The Mac's log says which route it chose and why (`relay:`).

## Data and bandwidth

Measured with `testRelayThroughputBenchmark` (release build, Apple silicon Mac, plain `ws://` on
loopback, so no outer TLS): 160 MiB in 20.5 s at the per-pair cap of 65.6 Mbit/s, using 0.58 s of
CPU (3% of one core, about 3.5 CPU-seconds per GB) and 8 MB of memory. Expect a VPS core to be
slower and TLS termination in Caddy to add a similar amount; CPU still won't be the limit.

Everything the relay receives it sends on, so **egress equals ingress**. Per streaming session:

| What | Rate | Per hour, each way through the relay |
|---|---|---|
| Video at Best quality (the ceiling) | ≤ 18 Mbit/s | ≤ 8.1 GB |
| Video with "Use less data" | ≤ 6 Mbit/s | ≤ 2.7 GB |
| Lowest adaptive step | 2 Mbit/s | 0.9 GB |
| Input, control, acknowledgements, Talk audio | tens to a few hundred kbit/s | < 0.2 GB |
| Relay framing (WebSocket and outer TLS) | about 0.3% on top | |

These are ceilings from the encoder's settings, not measurements of typical use: a mostly static
desktop uses far less. Idle cost is small: the service pings each Mac every 20 s, roughly 1 MB a
day per Mac (both directions with TCP/IP overhead). An idle iPhone uses nothing (with agent alert push set up, a few KB at launch to register); each Connect
costs a few KB for the TLS handshake and authentication.

Rough monthly transfer for the host (egress; ingress is the same): one person streaming one
hour a day at the Best ceiling is about 240 GB; with "Use less data", about 80 GB. Pick a plan
with at least 1 TB included for a few people, and watch the provider's transfer graph during the
first week. On the phone, mobile data is the same as for any remote route (the video bitrate).

## Not in this version

Direct internet peer-to-peer (hole punching) is left for later: the relay is the dependable path,
and the local routes stay faster when they're available.
