# Receiver terminology

Internal names inherited from MeowDisplay are listed here for contributors working on the streaming and control code. The public Mac and iPhone apps are called Moonlid.

## Canonical names

### Basics

| Use | Meaning | Don't use |
| --- | --- | --- |
| **Mac app** | MeowDisplay on the Mac that sends its screen | host app, server, sender (fine in code and protocol docs) |
| **this iPhone / this iPad / this device** | the receiving device, in its own app | client, receiver (fine in code), "the display" |
| **Mac Receiver** | MeowDisplay on a Mac that shows another Mac. The app itself is named **MeowDisplay Receiver** (menus, window titles) | |
| **Pair** | the one-time trust step: both screens show the same code, you confirm | link, bond, trust (as a verb) |
| **Codes Match** | the confirm button while pairing | Confirm, OK |
| **Connect** | start a session with a Mac you've paired | stream, start streaming (as a button) |
| **Disconnect** | end the session; pairing stays | stop, close |
| **Forget This Mac** / **Forget This Device** | remove the pairing; pair again to use it. A row that already names the Mac may say just **Forget…** | unpair, remove trust |
| **Allow** / **Not Now** / **Always Allow** / **Block** | the Mac's answers | Accept, Deny (as labels) |
| **Wi-Fi**, **USB**, **Remote** (another network, e.g. Tailscale) | how devices connect | WiFi, wireless, LAN (in UI), tunnel |
| **Thunderbolt** | route label for a Mac-to-Mac session that runs over a Thunderbolt link as macOS reports it (Mac sender and Mac Receiver); it does not rule out an intermediate hop. Anything else stays **LAN**. **USB** always means the iPhone/iPad cable | USB (for a Mac-to-Mac cable), Direct Cable, Cable |
| **Add Remote Mac** | Android: the sheet and the link under the Macs list for reaching a Mac outside this Wi-Fi. One **Address** field, then **Pair New Mac** or **Use for a Paired Mac**. Pair over Remote is the Mac's window for the first pairing | Add Server, Add Host, Add Endpoint |
| **Address** | where to reach a Mac on another network: a name (MagicDNS) or an IP address, with an optional `:port`. It is a hint; the pairing decides who the Mac is. Menu items: **Add Address for…**, **Edit Address for…**, **Remove Address** (iPhone/iPad, in the Mac's ••• menu: **Add Address…**, **Edit Address…**, **Remove Address**). A paired Mac's shared Tailscale address is offered as **Found Automatically** with **Use This Address** | Endpoint, Host, IP, Mac Address (in UI) |
| **Security Details** | Android per-Mac menu item: the Mac's security key, short ID and saved address | Fingerprint, Certificate |
| **Contacting your Mac…** · **Waiting for your Mac to connect…** · **Needs approval on your Mac** · **Reconnecting…** | Remote status while Connect is under way (Android; iPhone/iPad show the first two): the request is being sent, the request is delivered and the Mac should dial back, the Mac user must allow it, recovery after a lost connection | Knocking, Pinging, Dialing back |
| **Remote** · **Local** | where a connected session runs: **Connected · Remote · Tailscale** on the card and **Remote (Tailscale)** in the Performance Overlay. Tailscale is named only when the evidence shows it; otherwise **Remote** or **VPN**. A session on this Wi-Fi shows no route in the overlay | Tunnel, Relay, Cloud |
| **Nearby** | a paired Mac this device sees on the local network right now (Android Macs list). A saved address shows as **Saved remote · address** | Available locally, Online |
| **Auto-Reconnect** | reconnect by itself after a lost connection | Automatic Reconnection |
| **Settings & Help** | the settings entry on a home screen. Inside a session the same screen is titled **Settings** | Preferences, Options |
| **Macs** · **How to Connect** · **This Device** | the home screen: one **Macs** card, then the links **How to Connect** · **Try the Demo** (iPhone/iPad) · **This Device**. This Device shows the name Macs list (and, on Android, the security key) | Your Macs, Nearby Devices, Device Details |
| **Demo** (**Try the Demo** on iPhone/iPad Home) | a sample session with no Mac | tutorial, preview mode |
| **Back to Home — Keep Connected** · **Resume** | iPhone/iPad: show Home while the session stays up behind it; Home's card offers **Resume** (back to the same session) and **Disconnect**. The interruption card's **Back to Home** still ends the session | Minimize, Background, Hide Session |
| **Session Actions** | iPhone/iPad: the modal opened by touching and holding the session's Settings control: **Back to Home — Keep Connected**, **Disconnect from Mac**, **Cancel** | session menu, quick actions, long-press menu |
| **paused** | the Mac paused the picture | frozen, suspended |

### Display and Window mode

| Use | Meaning | Don't use |
| --- | --- | --- |
| **Mirror** | show a Mac display as it is | duplicate, clone, "Mirroring a display" as a label |
| **Extend** | add a separate desktop for this device | second display (in UI), virtual display (in UI), "Extended desktop" as a label |
| **Display Mode** | the setting that holds Mirror and Extend; **Windows** joins them when the Mac offers it | Mode, Touch Mode, What This Device Shows |
| **Windows** | the display-mode label and control: show Mac windows you pick, side by side | app mode, window streaming |
| **Window view** | what you see in Windows: tiles instead of the whole screen. Use it in app copy ("Switch to Window view?") | Window mode (in app copy) |
| **Window mode** | the same thing in docs and prose. Not a button | |
| **Full Desktop** | the whole Mac screen, the way back from Window view. Stage Peek's top card and the overview's Mirror/Extend buttons both go there | Whole display, Desktop mode |
| **tile** | one window's place in Window view | pane, slot (code only) |
| **Stage Peek** | the default window switcher: hold a screen edge, slide to browse, tap a window | peek, flyout. (Stage Manager is the Mac's own feature; Stage Peek is not it) |
| **Rail** | the optional window switcher: a thin handle that opens a strip of windows. **Move Rail** moves it | dock, sidebar, tab bar |
| **Window Switcher** | the setting that chooses **Stage Peek** or **Rail** | Window Picker, Quick Switch |
| **Stage Peek Edge** | **Left** or **Right** | |
| **Hidden on this screen** | tiles that no longer fit | Stacked, Offscreen |
| **Arrange**, **Maximize**, **Restore Layout**, **Rotate**, **Fill Tile** / **Show Whole Window**, **Remove Tile** | tile actions | |
| **Close Window on Mac…** | closes the real Mac window (always confirmed) | close tile |
| **Fill Window on Mac** / **Restore Previous Size on Mac** | resize the real Mac window to its display's usable area, and put it back (control only, never automatic; not macOS full screen) | Maximize, Zoom, Fill Window (that's the pane's own picture), Full Screen |
| **Typing paused** | a tile that is not receiving keys because another app is in front on the Mac | |
| **Switch to Window view?** | the one-time offer on the Full Desktop. **Yes** / **No**; it leaves by itself after 8 seconds | |

### Input and touch

| Use | Meaning | Don't use |
| --- | --- | --- |
| **Input Mode** | the setting: **Direct Touch** or **Trackpad**. "Input" names input-mode settings and the Input settings page only; asking the Mac for permission is "control" | Touch Mode, Pointer Mode |
| **Direct Touch** | touch where you want the pointer | absolute mode, touchscreen mode |
| **Trackpad** | the pointer moves relative to your finger, like a laptop trackpad. "trackpad" lowercase is the physical one | Mouse mode, Relative mode |
| **Touch Style** | the Direct Touch setting: **Natural Touch** or **Classic** (default). Not shown in Trackpad | Touch Mode |
| **Natural Touch** | tap to click, swipe to scroll, press then move to drag, touch and hold to right-click | Natural (alone), macOS mode |
| **Classic** | the original Direct Touch: the finger is the pointer, tap then hold to drag | Legacy, Old |
| **Smart Touch** (Experimental) | Classic only. Scroll with one finger where the Mac says the area scrolls; hold a title bar to move its window. Brand name; never translated | Smart Scroll |
| **Request Control** | ask the Mac to let this device control it. The same label in Settings and on the screen, on iPhone, iPad, Android and Mac Receiver (title bar) | Request Input, Enable Input, ask for control |
| **Requesting Control…** | the request is waiting for the Mac | Requesting Input…, Requesting… |
| **Control Allowed** | the Mac said yes for this session | Input Allowed, Input Enabled, Allowed for this session |
| **Control Declined** | the Mac said no, or the prompt timed out | Input Declined, Not allowed |
| **Control Not Available** | the Mac doesn't accept control requests from this device. The sentence form is "This Mac isn't accepting control requests" | Input Not Available, Requests disabled by Mac |
| **Controlling** / **Paused** | the Mac Receiver's active states. Paused: control is paused here and a click resumes it | Control Paused |
| **Allow Input** | the Mac app's own master switch. Receivers can't change it. Its per-device policy on the Mac is **Input Requests** (Ask, Always Allow Requests, Never Allow Requests) | |
| **View Only** | the device shows the Mac but can't control it. Every session starts here | read-only, locked, view-only |
| **Request Control Automatically** | per Mac: a blocked touch asks by itself; the Mac still decides | Request Input Automatically |
| **Trackpad Sensitivity** | the speed slider for Trackpad | Trackpad Speed |
| **Local View Navigation** | pan, zoom and reset your own view; never sent to the Mac | |
| **Viewport** / **App** / **Disabled** | what pinch or rotate does | |

### Controls

| Use | Meaning | Don't use |
| --- | --- | --- |
| **control tray** (**Control Tray** in labels) | the tray of modifier and system keys: ⌘ ⌥ ⌃ ⇧ Esc Tab Dock Keyboard Settings | Main Tray, Main Controls (iPad Strip and Overlay layouts only), tool bar |
| **function tray** (**Function Tray**) | the second, independent tray of one-tap shortcuts: Zoom In, Zoom Out, Undo, Redo | shortcut bar, Fn tray |
| **Control Profile** / **Function Profile** | which saved setup each tray uses: Default, Profile 1, Profile 2 | |
| **chord** / **palette** | hold a modifier and a palette of matching shortcuts appears | |
| **Strip**, **Overlay**, **Custom** | iPad and tablet control layouts | |
| **Haptics** | vibration feedback; **Smart Touch Haptics** is the hold feedback | Vibration |
| **Picture in Picture** | a View Only floating window of the Mac while you use other apps | picture-in-picture, PiP (in UI) |
| **Performance Overlay** | live frame rate, bitrate and latency over the picture | Performance overlay, HUD, analytics |

## Tone and writing rules

- **Short, plain verbs.** Tap, hold, drag, choose, turn on, turn off. Not "utilize", "initiate", "toggle", "engage".
- **No jargon the user didn't ask for.** Say "the Mac says the area scrolls", not "the accessibility element is scrollable". Skip protocol, codec, transport and API words in app copy. Fine in PROTOCOL.md.
- Lead with the action: "Tap Pair, then check that both screens show the same code."
- Say who decides: "The Mac decides." "Your Mac confirms it."
- Errors say what happened and what to do next, in that order:
  "Macbook didn't connect. Check that MeowDisplay is open on it and that both are on the same Wi-Fi, then try again."
- Say plainly when something isn't available on a platform ("Not available on Android yet. Use Wi-Fi."). Don't hint at features that aren't there.
- No "simply", "just", "seamlessly", "effortlessly", "Oops", exclamation marks or marketing adjectives in the apps.
- Buttons are verbs in Title Case ("Choose Windows…", "Start Picture in Picture"); an ellipsis means another step follows.
- Toggles are nouns or noun phrases in Title Case ("Auto-Reconnect", "Picture in Picture"); notes under them are sentences.
- Menu items follow the same rule: "Fill Tile", not "Fill tile".
- Name a feature the same way on every screen. If a label and a note use different words for one thing, one of them is wrong.
- Name the Mac by its name when known ("Show Macbook here?"), otherwise "your Mac".
- Numbers keep units: "66 ms", "+250 ms".
- One apostrophe style per app: the straight `'` in the Apple apps and in Android (most strings already used it). Don't mix `'` and `’` in sibling strings.
- Paths in docs use arrows: Settings → Display → Choose Windows…. Keep each name exactly as the app shows it, including the ellipsis.

## Identifiers that must not change

These are in the protocol or in stored data. Change the words people read, never these:

- Wire values: display modes `mirror`, `extend`, `window`; message types such as `windowCatalogRequest`, `workspaceRequest`, `inputRequest`; transport tags compared in code (for example the iOS performance overlay's `"WiFi"` / `"USB"` route values).
- Stored keys: `avSyncOffsetMs`, `pictureInPictureEnabled`, `autoReconnectEnabled`, `showAnalytics`, `wifiRemembered`, `inputMode`, `touchStyle`, `windowSwitcher`, `stagePeekEdge`, `invertVerticalScroll`, the Android `workspace` and `diagnostics` preference files, Bonjour service type `_opensidecar._tcp` and TXT keys.
- Bundle and package identifiers, keychain service names, URL schemes.
- Accessibility identifiers the UI tests use, such as `windowSwitcherPicker`, `stagePeekEdgePicker`, `touchStylePicker`.

## Platform names

What each app calls the same thing today. A blank row is not an inconsistency.

| Concept | Mac app | iPhone / iPad | Android | Mac Receiver |
| --- | --- | --- | --- | --- |
| Settings entry | Settings… | Settings & Help | Settings & Help | Settings… |
| How to connect | Devices (empty state) | How to Connect | How to Connect | — |
| Window picker | — | Show Mac Windows… / Choose Windows… | Choose Windows… | Windows |
| Window switcher setting | — | Controls → Window Switcher | Display → Window Switcher | — |
| Picture in Picture | — | Picture in Picture | Picture in Picture | — |
| Performance numbers | — | Performance Overlay (Diagnostics) | Performance Overlay (Session) | Performance Overlay (System) |
| Ask for control | Input Requests (policy), Always Allow Requests | Request Control (Settings and on screen) | Request Control (Settings and on screen) | Request Control (title bar) |
| Display Mode setting | Display Mode | Display Mode | Display Mode | Display Mode |
| Help page | — | About | Help | — |
