# Moonlid setup and recovery

Start with the [installation instructions](../../README.md#install-with-your-coding-agent). This guide covers optional components, agent selection, and recovery.

## 1. Requirements

- Mac with macOS 14 or later and an iPhone with iOS 16.4 or later. Brightness controls require macOS 26 or 27.
- Xcode 27.1 or later, XcodeGen, an Apple account in Xcode, and a USB data cable.
- For Skydive, enable it in ChatGPT on the Mac. Live speech uses [BlackHole 2ch](https://existential.audio/blackhole/) and AirPods connected to the iPhone.
- Apple silicon: the Mac apps build for arm64 only.
- For local previews, add the Freefall runtime and [Ollama](https://ollama.com/) with a vision model.

## 2. Build

Keep the source outside iCloud Drive. Run `scripts/install.sh --check` from the repository folder to inspect your setup. The installer keeps signing settings in an ignored local file.

### Optional Freefall runtime

From the Moonlid source folder, use a separate, clean checkout of [Freefall](https://github.com/walidboulanouar/freefall). Its packager needs Swift and Python 3.11 or later. The helper verifies the pinned revision before building.

```sh
git clone https://github.com/walidboulanouar/freefall.git ../moonlid-freefall
git -C ../moonlid-freefall checkout --detach a6bd2ef7f8ec3f9546e16b10a73d0e1864678286
scripts/bundle-freefall.sh ../moonlid-freefall
scripts/install.sh --mac
```

The next Mac build embeds the runtime. Install Ollama separately and select a model under **Settings → System → Freefall**. Skip this section for Manual Desktop or Skydive.

### Optional OpenDive build (Mac only)

The standard build has no OpenDive code, no Gemini key use and no network fetch for it. To build the Mac app with OpenDive's engine linked in:

```sh
BUNDLE_ID_PREFIX=com.yourname.moonlid xcodegen generate --spec project-opendive.yml
```

That writes `MoonlidOpenDive.xcodeproj` and fetches OpenDive at the one revision pinned in `Integrations/AgentPicker/Bridge/Package.swift`. Even in this build, OpenDive's real actions stay off: see [OpenDive](#opendive-optional-real-actions-off) below. The iPhone app never includes it.

## 3. First run (lid open, on power)

1. Plug the Mac in and keep it on a hard, ventilated surface.
2. Open the Mac app. Grant **Screen & System Audio Recording** and
   **Accessibility** when asked (`SETUP.md` explains each).
3. Open the iPhone app, pair over your home Wi-Fi, and compare the
   verification code on both screens.
4. On the Mac, allow input for this phone only. Leave clipboard, files and
   lock-screen control off.
5. For a separate desktop, choose **Extend** and move the windows you want to control onto the iPhone display.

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
   **BlackHole 2ch**. If it only uses the Mac's default input (System
   Default), turn on **Settings ▸ System ▸ Live Speech from iPhone ▸ Switch
   Mac input while talking** for your iPhone. This is the recommended
   one-time setup: from then on the Mac's input becomes BlackHole only while
   you hold Talk (or until you mute hands-free), and your normal microphone
   comes back as soon as the press ends, including when the phone drops off
   Wi-Fi, the Mac sleeps or the app quits. Nothing switches on pairing,
   connecting, opening the tray or a text-only route. While a press is live,
   any other app using System Default also hears the phone.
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

**Menu bar**: one click on the crescent shows the current keep-awake session
first, and works with no phone connected:

- **Current Session**: "Indefinite · Since 7:30 PM", "24 min left · Ends at
  8:00 PM", or the condition ("While Safari Is Running"), with "Started on
  Mac" when known. Idle, it says "No active keep-awake session". Warnings that
  need you (sleep still off for the whole Mac, brightness or microphone not
  restored, a safety stop) stay listed with their buttons.
- **Allow Display Sleep** (on by default). Unchecked, a separate assertion
  keeps the display on for this session only; it's released when you check
  it, end the session, on a safety stop and when Moonlid quits.
- **Allow Sleep When Lid Closes** shows macOS's real sleep setting (MacBooks
  only). Unchecking asks first, then asks for an administrator password: it
  turns off sleep for the whole Mac until you turn it back on, and isn't tied
  to the session. Starting a timer never changes it.
- **Screen Saver Timing…** opens Lock Screen settings. Moonlid doesn't change
  the screen saver, locking or any global setting.
- **End Current Session** releases Moonlid's hold. Phones stay connected.
- **Start New Session**: Indefinitely, Minutes (5–45), Hours (1–12), Other
  Time / Until… (a length or an end time, up to 24 hours, saying when it's
  tomorrow), **While App Is Running** (ends when that app instance quits) and
  **While File Is Downloading…** (pick a `.download`, `.crdownload` or
  `.part` file in progress; ends when it finishes, is cancelled or removed, or
  makes no progress for 30 minutes, never counted as finished). Starting
  another replaces the current session with the same hold.
- Then connected devices, **Quick Settings** (Use This Mac as a Display,
  battery, darkening with the lid closed), **Settings…**, **About Moonlid**,
  **Moonlid Help** and **Quit Moonlid**.

While a session is on or something still needs restoring, the item stays
visible even if you turned the icon off.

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

### Talk into the Mac's focused app

A round mic button sits near the lower right of the stream. Hold it to talk
into the app in front on the Mac; lift to stop. The tray's **Hold to Talk**
is the same press. The phone starts capturing first; only then does the Mac
look at its focused app, and only the Mac decides what to press, from the
profiles you set up on the Mac. The phone never sends a key, an app name or a
script.

**Settings ▸ System ▸ Talk to the Focused App** (on the Mac) holds one profile
per app:

| Behavior | What one hold does |
|---|---|
| Toggle | Presses the app's voice shortcut once to start (only if the app isn't already listening) and once after you let go (only if Moonlid started it). |
| Hold | Holds the shortcut down while you hold Talk, releases it when you let go. |
| Start only | Presses it once to start; the app decides when to stop. |
| Audio only | No keys. For apps that are always listening, and terminals you add. |

An app without a profile, or one whose shortcut isn't tested yet, still hears
the phone (audio only, no keys), and the iPhone says what to set up for
one-hold voice. A terminal without a profile gets nothing and the iPhone
suggests Dictate text.

Moonlid presses keys only for a held press, only into the app and window that
were in front when you started, only with **Control** allowed for that phone
and **Accessibility** granted on the Mac, and never while the Mac is locked or
a password field has secure input on. It never presses Return and never
pastes. Whether an app is capturing audio is read from macOS's own audio
system (macOS 14.2 or later), not from the app's buttons. If that can't be
read, a toggle is pressed only after you've tested it (below).

Your first words aren't lost while the app starts listening: the Mac holds up
to 2 seconds of them in memory and plays them in once the app is ready.

**Set up Skydive: Listen only while held (recommended)**

Skydive listens only while you hold the mic button. With Skydive selected as
the agent, Moonlid presses Skydive's own microphone button through macOS
Accessibility when you press: once, and only if Skydive shows its microphone
off. The phone shows **Connecting** until Skydive itself shows it's listening.
When you let go, the phone mutes at once, and Moonlid cancels the connection
it started or presses Skydive's mute button, never any other button. It then
checks several times that Skydive's microphone stays off before your Mac
microphone comes back. A task Skydive is already working on keeps going after
you let go; Moonlid doesn't cancel it, close the panel or press Return.

Moonlid finds that button by its English label in the running Skydive app
(com.openai.sky.dive) only, and reads only button labels: never the
conversation, text fields or anything else in the panel. If Skydive runs in
another language, or its buttons change, Moonlid treats the state as unknown
and presses nothing there. The tested ⌘D below is then the fallback, and only
with Skydive's panel itself in front. There's no ChatGPT
sign-in, token or API key to give Moonlid, and nothing starts listening when
Moonlid opens, connects or reconnects. The agent picker (section 5, Agents)
walks through these steps one at a time with one button each.

1. Open Skydive on the Mac (its own app in current versions, part of ChatGPT
   in older ones) and start it in **Typing** (or with its microphone muted),
   not listening.
2. Finish section 4 (BlackHole, the test phrase, **Allow live speech**), and
   turn on **Switch Mac input while talking** unless Skydive is set to
   BlackHole itself.
2. Allow **Control** for your iPhone on the Mac, and grant Moonlid
   **Accessibility** (System Settings ▸ Privacy & Security ▸ Accessibility).
3. **Talk to the Focused App ▸ Add App ▸ Skydive**. It suggests
   ⌘D, Toggle. If your ChatGPT version uses a different voice shortcut, click
   the shortcut and press the one it uses. Save.
4. Open Skydive's panel (⌃Space) with its voice **off**, then **Test Paired
   Shortcut…**: **Press to Start**, confirm it started listening, **Press to
   Stop**, confirm it stopped, then **Use This Shortcut**. If either step
   didn't work, answer **No**. Until the test passes, Talk sends audio only to
   ChatGPT and never presses ⌘D, because ⌘D means voice only in Skydive's
   panel. After it passes, ⌘D goes only to the same kind of window you tested
   in.
5. On the iPhone, bring Skydive's panel to the front on the Mac and hold the
   mic button.

If Skydive was already listening on its own when you set it up, the picker
offers **Mute Skydive Once**: one press of Skydive's own mute (or cancel)
button, never its start button, then the same few-second check. When that
button can't be read, it falls back to one press of the tested ⌘D, only when
macOS reports Skydive capturing audio and its tested panel is in front, then a
read-back. If it's still listening afterwards, Moonlid says so and doesn't
press again; turn it off in the panel. A Skydive that was already listening
when you pressed Talk is left on when you let go, and the phone says so.

**If Skydive can't be confirmed off.** Switching your Mac back to its own
microphone while Skydive might still be listening would let it hear the room.
So the phone stays muted, the Mac keeps the virtual microphone (silent), and
both say **Phone muted · Check Skydive**. Moonlid keeps checking quietly,
without pressing anything, and gives your microphone back as soon as Skydive
shows its microphone off or quits. Until then you can choose:

- **Retry Mute** (Mac, or the iPhone with Control): presses Skydive's mute or
  cancel button once more, never start, then checks again.
- **Restore Mac Microphone Now** (Mac) or **Restore Mac Mic** (iPhone):
  after a warning, your Mac microphone comes back even though Skydive may
  still hear the room.

Both stay on the Mac while the phone is disconnected, and a reconnecting phone
shows them again. Nothing starts listening on reconnect. If you pick another
microphone yourself in the meantime, yours wins and Moonlid restores nothing
over it. Quitting Moonlid while this shows tries one mute, and if Skydive
still isn't confirmed off, asks before giving your microphone back.

While a hold is live, the iPhone shows how far your voice gets: **iPhone mic
on**, **reaching the Mac** (or **nothing is reaching the Mac**, a stall, not
silence), and whether Skydive confirmed it's listening.

**Check Skydive Mic** (Mac: the picker or Skydive's row under **Talk to the
Focused App**; iPhone: under the Talk line after an uncertain press) reads
whether Skydive is capturing audio. It never presses a key. When macOS says
it's off, Moonlid's ⌘D is allowed again.

**Hands-free** is a separate choice. The phone asks each time you turn it on:
it sends your voice until you tap **Mute**, Moonlid presses no shortcut for
it, and anything listening on the Mac keeps listening the whole time.

Moonlid doesn't measure or promise usage. A task that continues after you
let go can still use your ChatGPT allowance, and so can a Skydive that you
(or something else) left listening.

**Set up Claude (desktop app)**

1. Steps 1 and 2 above (Claude follows the Mac's default input).
2. **Add App ▸ Claude**. It suggests ⌘D, Toggle; record a different shortcut if
   your Claude version uses one. Save.
3. **Test Paired Shortcut…** with Claude's voice off, exactly as for Skydive.
4. Bring Claude to the front and hold the mic button.

**Terminals (Claude Code and others)**: always audio only, because Moonlid
can't tell which program inside the terminal has the focus. Use **Dictate
text** instead.

**Dictate text** (in the iPhone's Skydive tray, when the Mac offers Talk): a
press is turned into text on the Mac, with on-device recognition only, and
comes back into the tray's text field. Check or edit it, then **Insert** it
on the Mac as usual. Nothing is typed, pasted or submitted until you do.
Allow **Speech Recognition** once under **Talk to the Focused App ▸ Dictate
text** on the Mac.

### Agents

The tray works with one agent at a time. The Mac owns the list; the phone
shows what the Mac allows and sends only an agent's name, never a command,
path, model or address.

| Agent | Where it thinks | What the phone does |
|---|---|---|
| **Skydive** | in ChatGPT on this Mac | The tray as above: shortcut, Insert/Submit, Stop on Skydive's own button, voice through the virtual microphone. Offered once you tick *Skydive is set up in ChatGPT on this Mac*. |
| **Manual desktop** | nowhere | No agent: you drive the Mac. |

| **Freefall (preview)** | on this Mac, with a local model | **Send to Freefall** with a reviewed request, **Stop**, and hold-to-talk transcribed on the Mac. No account, key or cloud service. |
| **OpenDive** | Google's Gemini (cloud) | Optional Mac build only, and its real actions are off (below). Try the offline demo in the picker. |
| **Agents you add** | wherever that program runs | Send and Stop, if its profile maps them. |
| **Apps you add** | in that app | **Open** brings the app forward; you use it yourself. |
**Choosing.** Mac: **Getting Started ▸ Choose how you work ▸ Choose…** (shown
after Screen Recording is allowed; pairing and using the Mac by hand never
wait for it), or Settings ▸ System ▸ **Agent ▸ Choose Agent…**. The picker
shows Skydive, Freefall, OpenDive and Just my Mac, with **Add another agent**
under Advanced, and for each the next thing to set up with one button.
Opening the picker starts nothing: no listener, model, server or Google
connection. iPhone: the agent menu at the top of the tray (Control mode, with
the Mac's input allowed); it lists only what the Mac it's connected to
offers, so two Macs can each keep their own choice. Each Mac remembers its
choice; existing setups keep theirs after an update, and nobody is asked
again on launch. Switching pauses input, stops the microphone, clears the
compose field and stops the current task, then waits until the agent reports
it stopped. If it can't confirm that, the tray shows **Stop unconfirmed**:
look at the Mac, and only once the task has really stopped tap **It Stopped**
(or **I Checked: It Stopped** on the Mac). If an agent fails, the tray offers
others, but your request isn't passed along; choose and send it again.

**Pauses.** Locking the Mac, having no phone connected, turning off the
phone's control or the Mac's master input switch cancels the running task and
mutes speech. Nothing resumes by itself. Keeping the Mac available doesn't
let a task continue.

## 6. Recovery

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

4. Allow **Speech Recognition** if you want to talk to Freefall. Speech is
   recognized on this Mac only; if this Mac can't do that for your language,
   voice is refused rather than sent to a server.
5. Use **Dry run** to see what the local model proposes. This preview leaves your desktop unchanged.

The first time Freefall's executor runs, macOS asks for **Screen & System
Audio Recording** and **Accessibility** for it. Answer those prompts yourself.

While Freefall is selected and a phone is connected, the Mac runs three of
Freefall's own programs as you: its service on a random `127.0.0.1` port (no
other machine can reach it), its executor, and its MCP bridge, all with a
private home folder under your temporary folder and no keys. Deselecting
Freefall or quitting the app stops all three. Because the executor runs inside
Moonlid, macOS may treat it as Moonlid for Screen Recording and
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

### OpenDive (optional, real actions off)

OpenDive is an agent that runs on Google's Gemini: it would send your typed
task and screenshots of the Mac to Google, click and type on the real
desktop, and Google may charge your API account. It isn't covered by
Freefall's on-this-Mac promise.

- **Standard build:** the picker offers only the **offline demo**: a
  simulated request, approval and stop with a fake engine. No key, permission
  or network is used and nothing happens on the Mac.
- **Optional build** (section 2): the picker also shows **Review what
  OpenDive shares** and the permissions. It doesn't ask for a Gemini key yet,
  because nothing could use one; when it does, the key goes into one Keychain
  item of Moonlid's own (this Mac only, never synced, logged or sent to the
  phone), and **Remove Gemini Key** deletes it. **Turn On** stays
  unavailable, labelled *Not verified yet*: Moonlid doesn't run OpenDive's real
  actions until a supervised run on a Mac has shown that it acts only in the
  app and display you sent from, its screenshots cover only what you chose,
  its input stays within what you allowed, **Stop** cancels everything queued,
  what reaches Google matches what Moonlid tells you, and held keys are
  released when it stops. Nothing is sent to Google until then.

When it is turned on in a later version, speech still goes through Moonlid's
on-Mac transcription, your edit, and an explicit **Send to OpenDive**: no
audio upload, no continuous listening and no change of the Mac's input.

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

**Settings ▸ System ▸ Live Speech from iPhone ▸ Restore Mac Microphone Now**
(it works while the iPhone is disconnected), the same button in the menu bar
item, `skydive-check recover --apply`, or pick your microphone in **System
Settings ▸ Sound ▸ Input**. The settings show the Mac's actual input and any
restore still pending.

If the input is BlackHole and Moonlid has no record of switching it (for
example after updating from an earlier version), it asks once for your
normal microphone, suggesting the built-in one. Pick it, or **Keep the
Virtual Microphone** if you chose BlackHole on purpose. Moonlid never guesses
the old microphone, and if you pick another input yourself during a press, it
leaves your choice alone.

### Talk says the app may still be listening

The Mac couldn't confirm the app stopped (for example the focus moved, the
key was refused, or the phone disconnected mid-hold). Check the app on the
Mac and turn its voice off there, then **Talk to the Focused App ▸ Reset
Voice State** for that app. Until then Moonlid won't press its shortcut
again, not even after a reconnect.

For Skydive, **Check Skydive Mic** (on the iPhone under the Talk line, or on
the Mac) reads whether it's still listening (its microphone button, or
whether macOS reports it capturing audio) and allows ⌘D again once it's off.
From the iPhone this needs Control allowed for that phone. **Mute Skydive
Once** on the Mac presses Skydive's mute button once (⌘D only when that
button can't be read, and only in its tested panel). If neither can be read,
check its panel yourself. When the phone shows **Phone muted · Check
Skydive**, see *If Skydive can't be confirmed off* above.

### Talk is blocked

The iPhone shows the first thing to fix: unlock the Mac, allow live speech,
prove the virtual microphone, allow Control, grant Accessibility, add the app
on the Mac, test its shortcut, or leave a password field. Nothing was sent to
the app.

### The iPhone lost the Mac after leaving Wi-Fi

When the iPhone is back on the Mac's network it reconnects by itself: it
retries when the network returns, when the Mac shows up nearby again (after
it wakes, say) and when you come back to the app. While it's off the network the
stream says *Waiting for Wi-Fi*. **Retry now** on the stream, or **Connect**
on the Mac's row on Home, asks that same Mac to connect again. It never
switches to a different Mac.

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
| Mac app | `Mac/SkydiveHost.swift`, `Mac/SkydiveSettingsView.swift`; small hooks in `Mac/OpenSidecarMacApp.swift`, `Mac/MacSender.swift`, `Mac/SystemSettingsView.swift`, `Mac/KeepAwakeMenu*.swift`, `Mac/MenuBarPresenceController.swift` |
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
