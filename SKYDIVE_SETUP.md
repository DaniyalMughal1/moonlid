# Moonlid: setup and recovery

Moonlid (working name while it was built: Skydive Remote) is a fork of
[MeowDisplay](https://github.com/raiseCatError/meowdisplay) v2.2.0 (tag
`v2.2.0`, commit `6287a6002a3dda7fa28cac510231db3f6317e9fb`, GPL-3.0) for
driving the AI agent on a Mac (Skydive in the ChatGPT Mac app, or the local
Freefall agent) from an iPhone, including with the MacBook's lid closed and
no monitor. Upstream's apps, protocol, pairing and security model are
unchanged; the additions sit on top of them. The quickest install is
`scripts/install.sh` (see the README); this guide is the long version.
Internal names (`SkydiveKit`, `skydive-check`, the `SKYDIVE_*` variables)
keep the working name.

What the fork adds:

- **Availability on the Mac**: ∞ *Until I turn it off*, 15, 30 or 60 minutes,
  or a custom length. Explicit start, no hidden cap or renewal. You can switch
  duration without dropping the hold.
- **A dark built-in screen while the lid is closed**: brightness and keyboard
  backlight are saved, set to zero, and restored when the lid opens.
- **Live speech from AirPods**: the iPhone streams your voice to the Mac, which
  plays it into a virtual microphone (BlackHole 2ch) that Skydive listens to.
- **A Skydive tray on the iPhone**: Observe/Control, the Skydive shortcut,
  Insert and a separate Submit, Esc×2, the microphone, and availability.
- **Status on both devices**: the exact sleep state, power, heat, screen
  state, and anything that still has to be put back by hand.
- **A choice of agent** (section 5, *Agents*): Skydive, Freefall built in and
  running against a local model with no account or key, agents you add on the
  Mac, or Manual desktop. One agent works at a time, and the Mac decides what
  the phone may do.

What it never does: change ChatGPT or Skydive, read their data or
credentials, call OpenAI services, send your screen anywhere new, install a
driver or privileged service, change a system-wide setting without a macOS
approval prompt you answer yourself, or keep any speech. The one background
item, the recovery helper, is a user-level login item that stays off until
you turn it on (section 5).

---

## 1. Requirements

| Item | Needed for | Notes |
|---|---|---|
| Apple silicon MacBook, macOS 26 or 27 | everything | Brightness control is enabled only on macOS majors 26 and 27, where it was measured. On other versions the app says it is unavailable and leaves brightness alone. |
| Xcode 27.1 or later | building the apps | Upstream pins 27.1 in `.xcode-version`; the fork builds with 27.3. The Command Line Tools can run the SkydiveKit tests and a type-check, but cannot build the apps. |
| An Apple Developer team (free or paid) | signing and installing on your iPhone | |
| XcodeGen | generating the Xcode project | `brew install xcodegen` |
| iPhone on iOS 16.4 or later, AirPods | the receiver and live speech | |
| BlackHole 2ch | live speech | You install it yourself (section 4). The app only detects it. |
| ChatGPT desktop app with Skydive | the point of all this | Skydive must already work on the Mac. |
| Tailscale on both devices (optional) | use away from home Wi-Fi | Upstream's Remote Access; see `SETUP.md`. |
| Ollama (optional) | Freefall with a local model | From ollama.com. You install it; the app only finds it. Freefall's Demo needs no model. |
| A Freefall clone at commit `a6bd2ef` (to build the app only) | Freefall | Used once to build the Freefall runtime the Mac app carries (section 2). Whoever runs the built app needs no Freefall install and no Python. |

**Keep this folder out of iCloud sync if you can.** `~/Documents` is synced by
iCloud on this Mac, and iCloud left hundreds of `name 2.swift` conflict copies
in a build folder here. The scripts below now keep build products in
`~/Library/Caches/SkydiveRemote`, but moving the whole project to an unsynced
folder (for example `~/Developer/SkydiveRemote`) avoids the problem for Xcode
too.

## 2. Build

```bash
cd SkydiveRemote
```

```bash
echo "DEVELOPMENT_TEAM=YOURTEAMID" > .env
```

```bash
echo "BUNDLE_ID_PREFIX=com.yourname.skydiveremote" >> .env
```

`.env` is ignored by Git. The bundle-ID prefix gives the fork its own
identity, so it never shares settings, keychain items or permissions with an
installed copy of MeowDisplay. `generate.sh` refuses to run without it.

```bash
brew install xcodegen
```

```bash
./generate.sh
```

```bash
open MeowDisplay.xcodeproj
```

Build and run **OpenSidecarMac** on the Mac and **OpenSidecariOS** on the
iPhone. The local package `SkydiveKit` is linked automatically, and the Mac
build also builds the recovery helper (`SkydiveRecoveryAgent`) into the app.

**Freefall inside the app.** Before the first Mac build, build Freefall's
runtime once from a clean clone of Freefall at the pinned commit:

```bash
scripts/bundle-freefall.sh ~/path/to/freefall
```

It uses Freefall's own packager unchanged: a CPython 3.13.18 runtime from
python-build-standalone (downloaded once from github.com, checked against the
SHA-256 Freefall pins) and exactly the 53 wheels in Freefall's hash lock
(from pypi.org), then Freefall's check that no build-machine path is left
inside, plus Freefall's executor built in release mode. It needs Swift and
any Python 3.11+ to run the packager, and leaves about 306 MB in
`~/Library/Caches/SkydiveRemote/freefall-bundle/Freefall`. Each Mac build then
copies that into `Contents/Resources/Freefall` and signs every library and
executable in it with the build's identity and the hardened runtime (the
**Embed Freefall** step, `scripts/embed-freefall.sh`). Without it the app
still builds, and Freefall shows as unavailable.

The fork never updates itself: Sparkle's updater is left unstarted and has no
feed, so an upstream release can't replace it (**Check for Updates** in
Settings ▸ System reports an error for the same reason). Pull upstream changes
into the fork deliberately instead.

### Tests and checks

```bash
SkydiveKit/test.sh
```

Runs the SkydiveKit tests (availability, safety, recovery, blackout, tray,
microphone wire format, Opus codec, jitter buffer, agent switching, the MCP
client and profiles against a real fixture agent, local models, Freefall's
launch plan and approval relay). Works with Xcode or with only the Command
Line Tools. If a reviewed Freefall checkout is at
`~/Library/Caches/SkydiveRemote/freefall-research/freefall` (or
`SKYDIVE_FREEFALL_CHECKOUT` names one), or the bundled runtime is built
(`SKYDIVE_FREEFALL_BUNDLE` overrides where), it also runs Freefall's real
service and MCP bridge from each one in a dry run, with a stand-in executor
that never touches the screen or input.

To measure a local model as Freefall's planner without touching the screen:

```bash
~/Library/Caches/SkydiveRemote/freefall-bundle/Freefall/python/bin/python3 -I -B scripts/bench-freefall-model.py --model qwen3-vl:4b --out ~/Library/Caches/SkydiveRemote/bench/results.json
```

Run it on power: it keeps the GPU busy for about 10 minutes per model. It
compares Freefall's pixel and 0–1000 readings (`--spaces` picks), and records
the Mac's power draw from the battery controller (no administrator rights),
the model's memory and the time to the first command.

```bash
tools/skydive-typecheck/typecheck-mac.sh
```

Type-checks every Mac, shared and Mac-receiver source plus
`iOS/SkydivePhoneHost.swift` with SkydiveKit, without Xcode. On an
unmodified checkout of the `v2.2.0` tag, `--upstream` checks upstream alone
(the baseline in `SKYDIVE_RESULTS.md`). With Xcode, also run upstream's own
test schemes (`OpenSidecarMac`, `OpenSidecariOS`).

## 3. First run (lid open, on power)

1. Plug the Mac in and keep it on a hard, ventilated surface.
2. Open the Mac app. Grant **Screen & System Audio Recording** and
   **Accessibility** when asked (`SETUP.md` explains each).
3. Open the iPhone app, pair over your home Wi-Fi, and compare the
   verification code on both screens.
4. On the Mac, allow input for this phone only. Leave clipboard, files and
   lock-screen control off.
5. Use **Extend**, move the Skydive window to the phone's display, and run the
   interaction test from the build brief (insert `pine47` without pressing
   Return, then a harmless TextEdit task, then Stop).

## 4. Prove the virtual microphone first

Live speech only works if Skydive accepts the virtual microphone. Check that
before relying on the phone.

1. Install **BlackHole 2ch** yourself, from Existential Audio
   (<https://existential.audio/blackhole/>) or with
   `brew install blackhole-2ch`. Either asks for your administrator password.
   This app never installs or loads drivers.
2. Confirm the Mac sees it:

   ```bash
   SkydiveKit/check.sh devices
   ```

3. Point Skydive at it. If Skydive offers a microphone picker, choose
   **BlackHole 2ch**. If it only uses the Mac's default input, use
   **Settings ▸ System ▸ Live Speech from iPhone ▸ Use as Default Input…**. That shows a
   warning first (any app using the default microphone will hear the phone),
   records the previous input, and puts it back when you press **Restore**,
   when the app quits, or with `skydive-check recover --apply`.
4. Start Skydive listening, then press **Play Test Phrase** in the same
   settings section (or run the command below). It plays a short harmless
   phrase into BlackHole only; your speakers and default input are untouched.

   ```bash
   SkydiveKit/check.sh mic-proof --meter
   ```

   Both write into BlackHole through the same path live speech uses: by
   device, output only. Neither follows the Mac's sound output if it changes
   (to AirPods, for example), and neither records anything.

5. Tick **Skydive heard it** only if Skydive actually responded. Until you
   do, the Mac refuses live speech from every phone.
6. Under the same heading, turn on **Allow live speech from** *your iPhone*.
7. Stop your AirPods jumping to the Mac (recommended). macOS moves AirPods
   to a Mac that starts playing audio, and it can't tell that this app's
   audio goes only into BlackHole. If the AirPods leave the iPhone while you
   talk, the iPhone loses its microphone and Skydive hears nothing. On the
   Mac, open **System Settings**, click your AirPods in the sidebar, and set
   **Connect to This Mac** to **When Last Connected to This Mac**. That only
   affects automatic switching: you can still pick the AirPods on the Mac by
   hand. The app never changes this for you. If it happens anyway, the Mac
   app and the iPhone both say so and name this setting.

To check the whole Mac side without the phone, this plays phone-coded tone
bursts (no words) through live speech's path and the test phrase's path,
records BlackHole's input, and compares them sample by sample. It needs
Microphone access for the terminal you run it from, and it leaves your sound
settings alone:

```bash
SkydiveKit/check.sh loopback-selftest --jitter 15
```

## 5. Daily use

### On the Mac

**Settings ▸ System ▸ Availability**

- Pick a duration, then **Keep Available**. The headline shows
  `∞ · Available since 14:05` or the time left.
- **Stay Awake with Lid Closed** is upstream's closed-lid setting
  (`SleepDisabled`). It is the part that keeps a lidded MacBook without a
  monitor awake. It asks for your administrator password each time and stays
  on until you turn it off. If another tool already changed it, the app says
  so and leaves it alone.
- **Allow on battery** is off by default: unplugging ends availability. When
  you allow battery, availability ends at the reserve you set (30% by
  default). Critical heat always ends it.
- **Sleep**, **Idle-sleep hold** and **Lid** show the real state, read from
  macOS, not inferred from the stream.

**Settings ▸ System ▸ Screen While the Lid Is Closed**

- With availability on, closing the lid saves the screen and keyboard
  backlight levels and sets both to zero. Opening the lid restores them
  (retrying about 2 seconds later if macOS overrides it). Changes you make
  yourself while it's closed win.
- **Dim Now and Close Lid** for when closing isn't detected. It needs a live
  phone display, and it restores by itself if the lid hasn't closed within
  20 seconds.

**Menu bar**: while availability is on, the menu-bar item stays visible
(even if you turned the icon off) with **End Availability**.

**Settings ▸ System ▸ Automatic Recovery** (optional, recommended for closed-lid use)

- **Turn On** registers the recovery helper as a login item. macOS shows a
  *Background Items Added* notice and lists it under System Settings ▸
  General ▸ Login Items. If it says it needs approval, use **Open Login
  Items** and allow it.
- The helper checks every 5 seconds. If the app crashes or hangs for about a
  minute, it puts back the brightness (once the lid is open) and the default
  microphone this app changed.
- If the app is running but leaves a timed hold more than 2 minutes past its
  end, or ignores a safety stop for a minute, the helper asks it to re-check.
  If the app still doesn't end the hold a minute later, the helper quits the
  app, which releases its keep-awake hold.
- It can't turn sleep back on, because that needs your password. If the app
  stops while sleep is turned off, the helper shows a notice once with the
  steps.
- It runs as you, has no network access, accepts no commands, and never
  touches a healthy app with an ∞ hold.

### On the iPhone

Once connected to the fork's Mac app, a sparkle button appears at the top
right of the stream. It opens the Skydive tray as a half-height sheet; the
Mac's screen stays visible and usable above it.

- **Observe / Control**: the tray starts in Observe. Control asks the Mac for
  input, which the Mac's existing consent rules decide.
- **Shortcut** sends your Skydive shortcut once (default Control–Space; set
  it in the tray's settings).
- **Insert** types your text once into whatever has focus, after you tap the
  target field on the stream. Line breaks, tabs and control characters are
  refused. **Submit** is a separate button that appears only after an insert,
  and only once you've recorded in the tray's settings the submit gesture that
  worked in your interaction test.
- **Stop**: zoom into Skydive with two fingers and tap its own Stop button.
  **Esc ×2** is the fallback and may clear a draft.
- **Microphone**: pick your AirPods in the tray's settings. Hold to talk, or
  turn on hands-free. It starts muted every time and stops on AirPods removal,
  a call, leaving the app, locking the phone, a disconnect, or the Mac
  locking. It never switches to another microphone. If it stops with *The
  AirPods left this iPhone*, they were taken out or switched to the Mac
  (section 4, step 7).
- **Restore Mac Screen**, **Disconnect** (the Mac stays available) and
  **Turn Off Availability** (asks first).
- After a disconnect the tray shows *Connection lost · Skydive status
  unknown* and the last report is marked *Last known*.
- While the Mac is asking for its login password (Privacy Shield), it
  ignores the tray's Mac actions and live speech. Unlock the Mac first.

### Agents

The tray works with one agent at a time. The Mac owns the list; the phone
shows what the Mac allows and sends only an agent's name, never a command,
path, model or address.

| Agent | Where it thinks | What the phone does |
|---|---|---|
| **Skydive** | in ChatGPT on this Mac | The tray as above: shortcut, Insert/Submit, Stop on Skydive's own button, voice through the virtual microphone. Offered once you tick *Skydive is set up in ChatGPT on this Mac*. |
| **Freefall** | on this Mac, with a local model | **Send to Freefall** with a reviewed request, **Stop**, and hold-to-talk transcribed on the Mac. No account, key or cloud service. |
| **Agents you add** | wherever that program runs | Send and Stop, if its profile maps them. |
| **Apps you add** | in that app | **Open** brings the app forward; you use it yourself. |
| **Manual desktop** | nowhere | No agent: you drive the Mac. |

**Choosing.** Mac: Settings ▸ System ▸ **Agent**. iPhone: the agent menu at
the top of the tray (Control mode, with the Mac's input allowed). The choice
is remembered. Switching pauses input, stops the microphone, clears the
compose field and stops the current task, then waits until the agent reports
it stopped. If it can't confirm that, the tray shows **Stop unconfirmed**:
look at the Mac, and only once the task has really stopped tap **It Stopped**
(or **I Checked: It Stopped** on the Mac). If an agent fails, the tray offers
others, but your request isn't passed along; choose and send it again.

**Pauses.** Locking the Mac, having no phone connected, turning off the
phone's control or the Mac's master input switch cancels the running task and
mutes speech. Nothing resumes by itself. Keeping the Mac available doesn't
let a task continue.

**Freefall setup** (Settings ▸ System ▸ Freefall):

1. Freefall is built in (section 2). For development only, **Use a Freefall
   Checkout…** runs a reviewed checkout instead when the app has no built-in
   copy. The app refuses one without its `.venv` and executor.
2. **Model server**: *Ollama already on this Mac* uses yours at
   `127.0.0.1:11434` exactly as it's configured. *Private server started by
   this app* runs your installed `ollama` on `127.0.0.1:11435` with
   `OLLAMA_NO_CLOUD=1` and its own model folder, so your server and its
   settings aren't touched.
3. **Download qwen3-vl:4b…** shows the size (about 3.3 GB), where it goes and
   the free space it needs, and asks first. Wait until any large install (such
   as Xcode) has finished. You can cancel, and **Remove** deletes a model. Or
   pick any image-capable model you already have, or **Use Demo Instead** (a
   scripted dry run with no model).

   **Measured on this Mac, `qwen3-vl:4b` doesn't work as Freefall's planner
   yet** (SKYDIVE_RESULTS.md): Ollama's default `qwen3-vl:4b` is Qwen's
   thinking build, which mostly used up its reply thinking and sent no
   command, and Qwen3-VL points on a 0–1000 grid while Freefall reads this
   model's clicks as pixels. Until the instruct build
   (`qwen3-vl:4b-instruct`) and the grid setting are tested, use Demo or
   keep Freefall in Dry run.
4. Allow **Speech Recognition** if you want to talk to Freefall. Speech is
   recognized on this Mac only; if this Mac can't do that for your language,
   voice is refused rather than sent to a server.
5. Freefall runs in **Dry run**: it shows what it would do and sends nothing
   to your apps. **Live stays off until the model has passed the reliability
   check**: at least 29 of 32 runs of `scripts/bench-freefall-model.py` on
   target, for the exact weights (digest) installed, read the way Skydive
   Remote reads that model's clicks. The passing results are built into the
   app (`FreefallReliability.records`), so a model you download later, or new
   weights under the same name, start locked. **No model has passed yet**, so
   the Mode picker is greyed out and says how far the model got. Once one
   has, try a harmless task on a test app (Freefall's FixtureApp or TextEdit
   with a scratch document), tick *A dry run on a harmless test app behaved
   as expected*, then switch **Mode** to **Live**. Changing the model, or new
   weights, puts it back to Dry run.

   Each model's clicks are read the way it writes them: Qwen3-VL points on a
   0–1000 grid, so Freefall is told to read its clicks on that grid
   (`FREEFALL_COORDINATE_SPACE=norm1000`, given only to Freefall's service);
   Qwen2.5-VL writes pixels; others use Freefall's default. Settings shows
   which, under the model.

The first time Freefall's executor runs, macOS asks for **Screen & System
Audio Recording** and **Accessibility** for it. Answer those prompts yourself.

While Freefall is selected and a phone is connected, the Mac runs three of
Freefall's own programs as you: its service on a random `127.0.0.1` port (no
other machine can reach it), its executor, and its MCP bridge, all with a
private home folder under your temporary folder and no keys. Deselecting
Freefall or quitting the app stops all three. Because the executor runs inside
Skydive Remote, macOS may treat it as Skydive Remote for Screen Recording and
Accessibility; it acts only while Freefall is selected, and only in Live
mode.

**Approvals.** When Freefall wants to do something it asks about first (a
send, a delete, a risky key or click), the tray on the phone and Settings ▸
System ▸ Agents on the Mac show what it wants to do, with **Approve** and
**Reject**. The executor never sees the request, so nothing answers it but
you. Freefall gives you 60 seconds and treats no answer as **no**; Skydive
Remote stops offering it 2 seconds before that. Stopping the task, locking
the Mac, losing control or quitting answers **no** to anything still open. A
phone without control of the Mac can only Reject.
Freefall's own Control–Space hotkey belongs to its overlay app, which this
setup doesn't run; if you also run Freefall.app, it and Skydive both want
Control–Space, so give one of them another shortcut.

**Talking to Freefall.** Hold to talk on the phone (hands-free is off for
this). When you let go, the Mac turns it into text and puts it in the compose
field. Read it, fix it, then **Send to Freefall**.

**Adding an agent** (Settings ▸ System ▸ Other Agents). An agent is a local
program that speaks MCP over stdio. You need:

- a profile that maps its tools, like `SkydiveKit/Examples/fixture.local.json`
  (start, status, stop; anything else is never called), and
- the program itself, plus any fixed arguments.

**Add Agent…** asks for both. The app records the program's SHA-256 (and any
file arguments'); if the program changes, the agent is disabled until you add
it again. It starts with a minimal environment (no keys) and is checked
against its profile each time it starts: a missing or changed tool turns that
action off. **Add App…** registers an app the phone can bring forward. Both
appear on the phone without updating the iPhone app. To try the mechanism,
build `skydive-fixture-agent` (`swift build --product skydive-fixture-agent`
in `SkydiveKit`) and add it with the example profile.

## 6. Recovery

### Turn sleep back on

1. Mac app: **Settings ▸ System ▸ Availability ▸ Turn Sleep Back On…**, or the same
   button next to *Sleep still disabled · finish on Mac*. It asks for your
   administrator password.
2. Or in Terminal:

   ```bash
   sudo pmset -a disablesleep 0
   ```

3. Check:

   ```bash
   pmset -g | grep SleepDisabled
   ```

   `SleepDisabled 0` (or no line) means normal sleep. Ending availability or
   quitting the app releases the idle-sleep hold, but it does **not** change
   `SleepDisabled`; that always needs step 1 or 2.

### The built-in screen is dark after opening the lid

- Press the brightness-up key. Manual changes always win.
- Or open the app: it restores journaled levels at launch, or use
  **Restore Screen Now**.
- Or, with the app not running:

  ```bash
  SkydiveKit/check.sh recover
  ```

  Shows what the app still owes and the sleep setting. Add `--apply` to put
  back the journaled brightness and default input. It refuses while the app is
  running, and while the lid is closed.

### Live speech shows Live but Skydive hears nothing

- The Mac's log (`~/Library/Logs/Moonlid/opendisplay.log`, or `Moonlid Dev` for a Debug build) has one
  `skydiveMic: press ended` line per press. It holds counts only, never
  audio or words. `deviceMs` is how much speech BlackHole actually played.
  `played`, `concealed` and `underruns` come from the jitter buffer.
  `problem` names anything that stopped playback.
- A `Mac default output changed bluetooth=true` line during a press means
  the AirPods switched to the Mac (section 4, step 7).
- `SkydiveKit/check.sh loopback-selftest` checks everything from decoding
  to BlackHole's input without the phone.
- In Skydive, check its microphone is still BlackHole 2ch (or the Mac's
  default input, if that's what it uses).

### The Mac's default microphone is still BlackHole

**Settings ▸ System ▸ Live Speech from iPhone ▸ Restore**, `skydive-check recover
--apply`, or pick your microphone in **System Settings ▸ Sound ▸ Input**.

### After a crash or restart

- The idle-sleep hold ends with the app's process.
- With **Automatic Recovery** on, brightness and the default microphone are
  put back about a minute after the crash (brightness once the lid is open).
  Without it, they're put back when you open the app again, or with
  `SkydiveKit/check.sh recover --apply`. `check.sh recover` also shows whether
  the helper is running and what it last did.
- At the next launch in the same boot, an active ∞ or timed session resumes
  (a timed one that already passed its deadline ends). After a reboot the old
  record is dropped and nothing resumes on its own.
- A damaged record shows *Recovery needs review* in Settings with a
  **Dismiss** button. It never starts anything.
- `SleepDisabled` is a system setting and survives crashes. Use the steps
  above.

## 7. Remove, forget and revoke

- **Recovery helper**: Settings ▸ System ▸ Automatic Recovery ▸ **Turn Off**,
  or switch it off in System Settings ▸ General ▸ Login Items. Deleting the
  app removes it too. Check that it's gone (use your bundle ID):

  ```bash
  launchctl print gui/$(id -u)/com.yourname.moonlid.mac.recovery
  ```

  "Could not find service" means it's removed. There's no privileged
  service, launch daemon or driver to remove.
- **Forget the phone**: Mac app ▸ Devices ▸ **Forget Device** (see
  `SETUP.md`, *Forgetting and re-pairing a device*). Do the same for the Mac
  on the iPhone.
- **Live speech**: turn off **Allow live speech from …**, untick **Skydive
  heard it**, and press **Restore** if the default input was switched.
- **Mac permissions**: System Settings ▸ Privacy & Security ▸ **Screen & System
  Audio Recording** and **Accessibility**: select the app and remove it. Or
  reset them (use your own bundle ID):

  ```bash
  tccutil reset ScreenCapture com.yourname.moonlid.mac
  ```

  ```bash
  tccutil reset Accessibility com.yourname.moonlid.mac
  ```

- **iPhone permissions**: Settings ▸ Privacy & Security ▸ Microphone and Local
  Network: turn the app off, or delete the app.
- **Agents**: Settings ▸ System ▸ Other Agents ▸ **Remove**. The list is
  `~/Library/Application Support/<bundle id>/Agents/registrations.json`.
- **Freefall**: choose another agent (its programs stop), **Forget Checkout**,
  and **Remove** any model you downloaded. Deleting the app removes its
  built-in Freefall; `~/Library/Caches/SkydiveRemote/freefall-bundle` is only
  needed to build it again. A model you downloaded into your own Ollama
  (`ollama rm qwen3-vl:4b`, `ollama rm qwen3-vl:4b-instruct`) stays until you remove it. The private model server keeps its
  models in `~/Library/Application Support/<bundle id>/Models/`; delete that
  folder to remove them all. Speech Recognition can be turned off in System
  Settings ▸ Privacy & Security ▸ Speech Recognition.
- **BlackHole**: follow its uninstall instructions, or `brew uninstall
  blackhole-2ch` if you installed it that way.
- **App data**: `~/Library/Application Support/SkydiveRemote/` holds the
  change journal and heartbeat. App settings live in the app's own defaults
  domain (`defaults delete com.yourname.moonlid.mac` clears all of them).

## 8. What changed in the fork

| Area | Files |
|---|---|
| New package | `SkydiveKit/` (SkydiveCore, SkydiveAudioCodec, SkydiveMac, SkydivePhone, SkydiveTrayUI, `skydive-check`, `skydive-recovery-agent`) |
| Recovery helper | `MacRecoveryAgent/main.swift` (Xcode target `SkydiveRecoveryAgent`), `Mac/SkydiveRecoveryHelper.swift`, `SkydiveKit/Sources/SkydiveMac/RecoveryAgent.swift` |
| Mac app | `Mac/SkydiveHost.swift`, `Mac/SkydiveSettingsView.swift`; small hooks in `Mac/OpenSidecarMacApp.swift`, `Mac/MacSender.swift`, `Mac/SystemSettingsView.swift`, `Mac/MenuBarQuickView.swift`, `Mac/MenuBarPresenceController.swift` |
| Shared receiver | hooks in `Shared/StreamReceiver.swift`, `Shared/ReceiverUISink.swift` |
| iPhone app | `iOS/SkydivePhoneHost.swift`, `iOS/SkydiveTrayLauncher.swift`; hooks in `iOS/OpenSidecarPhoneApp.swift`, `iOS/ReceiverPictureInPictureController.swift` |
| Project | `project.yml` (SkydiveKit, the helper target and its launchd plist, iPhone microphone string, your bundle IDs, no update feed), `generate.sh` |
| Agents | `SkydiveKit/Sources/SkydiveCore/Agents/` (registry, coordinator, wire messages, the phone's view), `SkydiveKit/Sources/SkydiveAgents/` (MCP client, profiles, registered programs, local models, Freefall), `SkydiveKit/Sources/SkydiveAgentFixture/` and `skydive-fixture-agent`, `SkydiveKit/Examples/fixture.local.json`, `Mac/SkydiveAgentHost.swift`, `Mac/SkydiveAgentSettingsView.swift`, `SkydiveKit/Sources/SkydiveMac/OnDeviceTranscriber.swift` |
| Tools | `tools/skydive-typecheck/` |

On the wire, the fork adds two message types (`skydive`, `skydiveMic`) that
the Mac accepts only from an admitted (paired and accepted) session, through
the same gate as every other input. Unmodified MeowDisplay peers ignore them.
Agent messages are an optional feature inside `skydive`, agreed in its hello:
a phone that doesn't offer it never sees agents and keeps the virtual
microphone only while Skydive or Manual desktop is selected.
See `SKYDIVE_RESULTS.md` for what has and hasn't been tested.
