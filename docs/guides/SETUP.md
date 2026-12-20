# Connections and permissions

For installation and signing, see the [Moonlid README](../../README.md#install-with-your-coding-agent).
The connection reference below describes the underlying MeowDisplay transport. Some names and features vary by receiver.

## Required permissions

| Where | Permission | Needed for | If missing |
|---|---|---|---|
| Mac | Screen Recording | capturing the display | black screen on the receiving device |
| Mac | Accessibility | touch/scroll/keyboard input | input does nothing |
| Mac | Local Network | WiFi discovery | no device in the Connection menu |
| iPhone/iPad | Local Network | WiFi discovery | Mac can't find the device |

All live under **Privacy & Security** (macOS) / **Settings** (iOS). The Local
Network permissions are only needed for WiFi mode — USB works without them.
If a prompt never appeared, toggle the entry manually or force-quit and
reopen the app.

## Pairing

On the Mac, open Settings → Devices and click **Pair New Device**. For two
minutes the Mac offers pairing on the local network under a random name such
as "Moonlid K7QX", shown on the Mac. On the iPhone, tap **Add Mac** and choose
that name. Over USB, plug the device in instead: the Mac starts pairing.

Both sides then display a short authentication code (SAS). Confirm it matches
on both ends before accepting — this is what pins the encrypted session to
that specific peer going forward. Cancel, a rejected or mismatched code, or
the end of the two minutes saves nothing. See [PROTOCOL.md](../reference/PROTOCOL.md) for
the underlying handshake.

## USB setup (iPhone and iPad)

Android has no USB transport. Use local Wi-Fi or a reachable private network.
A Mac Receiver uses network routes, including supported cable networking.

Use a cable that supports data (a charge-only cable will not work). Plug in,
unlock the device, and accept the **Trust This Computer** prompt if it
appears. The Mac app talks to macOS's built-in `usbmuxd` directly — no
tunnel tools needed.

## LAN / WiFi setup

Both devices need Local Network permission (see above) and must be on the
same WiFi network. Paired devices recognize each other by short codes that
change every 10 minutes; anyone else on the network sees only an anonymous
"Moonlid" name with four random letters. Pick the device under Known Devices
on the Mac, or tap **Connect** next to the Mac on the iPhone. Both apps need
Moonlid 0.2 or later for this; update the Mac first.

## Remote Access / Tailscale setup

Remote Access lets you reach a paired Mac outside the local network through
a reachable private network address (e.g. a Tailscale endpoint). Install and
sign in to [Tailscale](https://tailscale.com) on both the Mac and the
receiving device, then add the Mac's Tailscale address as a remote endpoint
in the app's connection/endpoint settings. The endpoint address is only a
routing hint — the same pairing-derived encrypted session still authenticates
the connection; see [Security](../../.github/SECURITY.md).

Away from home, keep these in mind:

- Being on the same tailnet doesn't make a device trusted: only a paired device
  connects, over the same encrypted session as at home. Moonlid opens no public
  ports and runs no VPN of its own.
- Wake-on-LAN is a local broadcast and doesn't cross Tailscale. A sleeping Mac
  away from home won't wake from the iPhone; keep it awake (Availability, or
  Stay Awake with Lid Closed) before you leave.
- When a connection fails, the Mac's row on Home says which route was tried
  and what to check (the Mac's Tailscale, its address, or that it's awake).

### On Android

MeowDisplay does not create a VPN of its own, so install the Tailscale app on
the phone, sign in to the same tailnet as the Mac and leave it on. The app
needs no extra permission for this.

1. **Pair a new Mac over Remote.** On the Mac, open Settings → Devices and
   choose **Open Pair over Remote** (it stays open for 3 minutes). On the
   phone, tap **Add Remote Mac**, type the Mac's Tailscale address or MagicDNS
   name in **Address** (add `:port` only if the Mac uses another one), and tap
   **Pair New Mac**. Both screens show the same six digits; confirm on both.
2. **Or add an address to a Mac you already paired.** In **Add Remote Mac**,
   type the address, tap **Use for a Paired Mac** and choose the Mac. The same
   is under that Mac's ••• menu: **Add Address…** or **Edit Address…**. Remove
   it with **Remove Address**. An address is a hint; it never makes a different
   Mac trusted, and **Security Details** shows the key that decides.
3. **Connect.** Tap **Connect** on the Mac. When it is not on this Wi-Fi the
   phone asks it to connect (**Contacting your Mac…**, then **Waiting for your
   Mac to connect…**) and the Mac dials back to the phone over Tailscale. If
   the Mac asks for approval, the phone shows **Needs approval on your Mac**;
   **Cancel** withdraws the request. A paired Mac that is on this Wi-Fi is
   connected locally; **Connect over Remote** in its menu forces the remote
   path.

The Mac needs **Auto-Reconnect** on to answer a request that the phone makes
by itself after a dropped remote session; a request you start by tapping
Connect is always shown to the Mac's own policy. If the Mac connects but you
cannot see its picture, check that Tailscale allows the Mac to reach the
phone as well as the phone to reach the Mac; the Mac dials the phone.

### On iPhone and iPad

**Settings & Help → Remote Access** starts with **Before You Start**, which
stays open until an address is saved: install
[Tailscale](https://apps.apple.com/app/tailscale/id1470499037) on the Mac and
on the iPhone or iPad and sign in on both (the same tailnet, or tailnets
allowed to reach each other), turn Tailscale on on both, keep the Mac awake
and logged in with MeowDisplay open, and pair first. Tailscale's own
[VPN On Demand](https://tailscale.com/docs/features/client/ios-vpn-on-demand)
can keep Tailscale on. MeowDisplay never installs, signs in to or changes
Tailscale, and this page checks no network.

1. **Pair a new Mac over Remote.** On the Mac, choose Settings → Devices →
   **Open Pair over Remote**. On Home, choose **Remote Access** at the bottom
   of the Macs card, then **Pair over Remote**, enter the Mac's Tailscale
   address or MagicDNS name and tap **Pair**. Confirm the same code on both.
2. **Or add an address to a Mac you already paired.** In the Mac's ••• menu on
   Home, choose **Add Address…** (later **Edit Address…** or **Remove
   Address**), or use the **Address** section in Settings & Help → Remote
   Access. The Mac shows its address in Settings → Remote Access → **Check
   Tailscale**. If the Mac shared its Tailscale address during an earlier
   connection (**Share Tailscale Addresses with Paired Macs** on both sides),
   it appears as **Found Automatically**: **Use This Address** fills it in and
   **Save** keeps it. iPhone and iPad don't connect to a shared address by
   themselves yet; that waits for verification on devices (#81, #95).
3. **Connect.** Tap **Connect** on the Mac's row. While the request goes out
   the row says **Contacting your Mac…**, then **Waiting for your Mac to
   connect…** once the Mac has it. If the attempt times out, the row says why
   and what to check, with the same reasons as Android (below). Settings &
   Help → Remote Access → **If Remote Access Doesn't Connect** lists them.

## Using the receiver

### Mirror vs. Extend

In the Mac app's **Displays** settings, **Display Mode** is a segmented
control with two options:

- **Extend** creates a genuine additional display (a virtual display) that
  the receiving device shows — your Mac gains a real second screen, not a
  copy of an existing one. Requires video capture to be enabled.
- **Mirror** streams one of your Mac's actual physical displays as-is.
  Requires an active physical display — the option is unavailable
  (disabled) if none is present, e.g. a closed-clamshell Mac with no
  external monitor.

Switch modes at any time from that picker; when Mirror is selected, a second
**Mirror** section lets you pick which physical display to stream if you
have more than one.

### Window mode

A receiving device can also choose **Windows** instead of a whole display:
Mac windows you pick, shown side by side on that device. It uses the same
Screen Recording permission as Mirror and Extend and needs no virtual display.
To turn it off for every device, clear **Let devices show individual windows**
under Settings → Displays → Windows on the Mac. How it works, how to switch
between Window view and the whole screen, and its limits are in
[WINDOW_MODE.md](WINDOW_MODE.md).

Windows in Stage Manager's side strip don't stream live. Under Settings →
System → Stage Manager on the Mac, **Set Up Automatically** prepares two
shortcuts (you click Add Shortcut for each), and **Turn Off During Window
Mode** then turns Stage Manager off when the first device starts Window mode
and back on about 25 seconds after the last one leaves. The shortcuts are
made with your current Dock and recent-apps settings so running them leaves
those alone. If you change those settings later, or made the shortcuts with
an older MeowDisplay, Settings asks you to delete the two shortcuts in
Shortcuts and set them up again, and nothing switches on its own until you
do. Your own Shortcuts automations for Stage Manager run each time MeowDisplay
switches it. Settings shows what MeowDisplay last did and whether it still
needs to turn Stage Manager back on.

### Audio

Audio is off by default and started from the receiving device: turn on
**Audio** in the receiver's settings (iPhone/iPad, Android or Mac Receiver) and
the Mac's system audio plays there too, while the Mac keeps playing it
locally. The Mac app has no audio toggle of its own. **A/V Sync** and
**Resync** sit next to that toggle.

### Input

On iPhone, iPad and Android, touch, pointer, keyboard and supported gestures can
control the Mac. This requires Accessibility permission, the Mac's
**Allow Input** master switch, and permission for the current session.
Connecting alone never grants control: use **Request Control** in receiver
Settings. **Always Allow Requests** skips the Mac prompt but still requires
that request each session. See [Allow Input & control requests](../../README.md#getting-started).

Receivers can still view the Mac with input off. The main Mac app's receiver
role and the separate Mac Receiver use the same request: once the sending Mac allows it, the receiving Mac's own
keyboard and trackpad control it while the video window is in front. See
[RECEIVER_INPUT.md](RECEIVER_INPUT.md).

### Connecting and reconnecting

- **Connect** — tap/click Connect next to a paired device to start a
  session over whichever route (USB, LAN, or Remote Access) is currently
  reachable.
- **Wake & Connect** — if the Mac is asleep, this sends a Wake-on-LAN
  packet and requests interactive wake, then connects automatically once
  the Mac responds. Requires Wake for Network Access enabled on the Mac and
  hardware that supports Wake-on-LAN on the same local network. iOS only
  lets apps with Apple's multicast permission send the broadcast, which
  Personal Team builds don't have: then the row says "Connecting… · can't
  send wake" and explains it, and only an awake Mac connects. When it
  works, the row says what happened: Reconnected, Connected after a wake
  packet (the Mac may already have been awake), or Connected · display on.
- **Switch Macs** — touch and hold Settings, then tap "Connected to …" to see
  your paired Macs as connected, nearby, away (private address) or not
  available. Choosing one asks first if transfers or Talk would stop, ends
  this session completely, then connects the other. If it fails, choose
  Retry or Return; nothing falls back by itself. With App Lock on, Moonlid
  asks for Face ID, Touch ID or the passcode first.
- **Sleep Mac** — on the Mac, turn on Settings ▸ Allow Paired Devices to
  Sleep This Mac. Then Session Actions has Sleep Mac beside Lock Mac, with a
  confirmation. The Mac answers before it sleeps; a dropped connection is
  never taken as success, and nothing retries by itself.
- **Siri and Shortcuts** — "Sleep my Mac with Moonlid" asks which paired Mac,
  opens Moonlid, asks for Face ID, Touch ID or the passcode, then shows the
  same Sleep Mac confirmation. Not connected to that Mac: it offers to
  connect it.
- **App Lock** — Settings ▸ Require Face ID (or Touch ID, Optic ID or the
  passcode) covers Moonlid, the app switcher and Picture in Picture until you
  unlock it, after the iPhone locks or after more than 15 seconds away.
- **Apple Watch** (optional) — build and install the separate MoonlidWatch
  scheme yourself; it isn't part of the iPhone install. On the iPhone, turn on
  Settings ▸ Allow Apple Watch (and Allow Look Previews for Look). The watch
  can then lock or wake a paired Mac through the iPhone while it's nearby, and
  Look shows one small picture of the Mac's screen while it's open on the
  iPhone, kept in memory for 30 seconds at most.
- **Auto-Reconnect** (toggle in Mac Settings) keeps a previously connected
  device reconnecting automatically after a drop; turning it off only stops
  *automatic* connecting — Connect, Reconnect, and Wake & Connect still work
  manually, and an already-active session isn't affected.

### Forgetting and re-pairing a device

In the Mac app's Devices list, use **Forget Device** (or **Forget…**) on a
paired device to remove its stored trust. The next connection attempt from
that device will require pairing again, including a fresh SAS confirmation
— see [Pairing](#pairing) above.

## Start at Login

Toggle **Start at Login** in the Mac app's settings to have it launch
automatically after you log in.

## Troubleshooting

- **Device doesn't appear over WiFi**: check Local Network permission on
  both sides, confirm both are on the same network, and keep the receiving
  app open in the foreground.
- **USB device doesn't appear**: confirm the cable supports data, that you
  accepted the Trust prompt, and try a different port/cable if it still
  doesn't show up.
- **Logs for a bug report**: on the Mac, click **Logs** in the app panel
  (opens `~/Library/Logs/MeowDisplay` in Finder). On iOS, shake the device or
  open **Settings & Help** → **Diagnostics** → **Connection Log**.
- **Pairing fails / trust reset**: forget the device in the app's device
  list and pair again.
- **A paired device isn't found on Wi-Fi**: make sure both apps are
  Moonlid 0.2 or later (an older Mac reaches an updated iPhone only over
  the cable). Quit and reopen the app on both sides before you forget and re-pair
  the device.
- **Connection fails generally**: confirm both devices are on the expected
  route (same WiFi network for LAN, a data-capable cable for USB, or a live
  Tailscale/remote endpoint for Remote Access — see below), and that Local
  Network permission is granted (see [Required permissions](#required-permissions)).
- **Display doesn't appear on the receiving device**: check macOS Screen
  Recording permission is granted to the Mac app (a missing grant is the
  most common cause of a black screen) — see
  [Required permissions](#required-permissions).
- **Extend doesn't create a virtual display**: Extend requires video capture
  to be enabled; the Display Mode picker disables Extend if it isn't. Switch
  to Extend from **Displays** settings (see
  [Mirror vs. Extend](#mirror-vs-extend)) and confirm video capture is on.
- **Input does nothing**: grant the Mac's Accessibility permission (see
  [Required permissions](#required-permissions)) — input injection silently
  does nothing without it.
- **No audio**: audio is off until you turn on **Audio** in the receiver's
  settings (see [Audio](#audio)). If it's on and still silent, confirm the
  session is actually connected (not just displaying a stale frame), that
  the Mac's MeowDisplay version supports audio (the toggle is disabled
  otherwise), and that the Mac's system output/volume isn't muted.
- **USB connection problems**: see USB device doesn't appear, above — a
  charge-only cable is the most common cause.
- **Remote Access doesn't connect**: confirm Tailscale (or your private
  network) is signed in and shows both devices as online, that the Mac's
  Tailscale address entered in the app's Remote Access settings is current,
  and that the Mac isn't asleep (Remote Access wake has the local-only
  limitation described in the
  [local network requirements](#connecting-and-reconnecting) of Wake & Connect).
  On Android the status under the Mac says what failed: **Offline · address not
  found** (check the address), **timed out** (Mac asleep or Tailscale off),
  **connection refused** (open MeowDisplay on the Mac), **no route** (turn
  Tailscale or the VPN on), **The Mac didn't connect back** (the Mac got the
  request but could not reach the phone; check Auto-Reconnect, the Mac's
  firewall and Tailscale access in that direction), **Connection failed:
  different Mac at this address** and **This Mac doesn't accept this device**
  (both are identity problems: the phone never retries them; check the
  address, or forget the Mac here and pair again). On iPhone and iPad the
  Mac's row on Home shows the same messages after a Connect over Remote times
  out (**This Mac doesn't accept this iPhone** names the device), with a line
  under it on what to check; the full list is in Settings & Help → Remote
  Access → **If Remote Access Doesn't Connect**.
- **Wake & Connect doesn't work**: confirm Wake for Network Access is
  enabled on the Mac (System Settings → Energy) and that the Mac's
  hardware/firmware supports Wake-on-LAN; this currently only works over
  the local network, not through Remote Access — see the
  [local network requirements](#connecting-and-reconnecting) of Wake & Connect.
