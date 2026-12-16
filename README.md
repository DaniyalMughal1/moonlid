<p align="center">
  <img src="docs/assets/icon.png" width="112" alt="Moonlid icon: a cream crescent under a dark lid">
</p>
<h1 align="center">Moonlid</h1>
<p align="center"><b>A remote for the agent on your Mac.</b></p>
<p align="center">Watch the AI agent work on your Mac's screen from your iPhone, talk to it through
your AirPods, and stop it. Native Mac and iPhone apps, built on MeowDisplay.</p>
<p align="center">Works with <b>OpenAI's Skydive</b> (in the ChatGPT Mac app) · a local open-source agent, Freefall, in preview · or just your desktop</p>
<p align="center">
  <a href="#install-with-your-coding-agent">Install</a> ·
  <a href="#what-works-today">What works</a> ·
  <a href="#power-sleep-and-the-closed-lid">Lid closed</a> ·
  <a href="#voice">Voice</a> ·
  <a href="#recovery">Recovery</a> ·
  <a href="SECURITY.md">Security</a>
</p>
<p align="center">
  <img src="https://img.shields.io/badge/license-GPL--3.0-2A2E38?style=flat-square" alt="License GPL-3.0">
  <img src="https://img.shields.io/badge/macOS-14%2B-2A2E38?style=flat-square" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/iOS-16.4%2B-2A2E38?style=flat-square" alt="iOS 16.4 or later">
  <img src="https://img.shields.io/badge/status-alpha%2C%20experimental-D9431F?style=flat-square" alt="Status: alpha, experimental">
</p>

> **Keep the Mac on power, on a hard, ventilated surface. Never run it closed in a bag.**
> Moonlid is an experimental alpha. Closed-lid use is **experimental**: it relies on macOS's
> system-wide `SleepDisabled` setting, which you approve with your password and which can stay
> on if Moonlid crashes. [Recovery](#recovery) shows how to turn sleep back on.

## Install with your coding agent

Paste this into Claude Code, Codex or another coding agent on your Mac:

```text
Install Moonlid from https://github.com/DaniyalMughal1/moonlid at tag v0.1.0-alpha.1 on this Mac. Clone into a fresh local folder under ~/Developer, inspect the installer and run its --check. Explain missing dependencies and what will change. Build and launch the Mac app, then help me sign and install the iPhone app with my own Xcode team. Ask before privileged changes, additional software or large downloads. Let me handle Apple sign-in, trust, Developer Mode and permission dialogs. Guide me one phone step at a time until I see my desktop and can control it. Ask whether I want Skydive, a local model or just the desktop. Test my choice with a harmless task. Explain how to stop, restore sleep and uninstall. Report what you verified and any steps left.
```

There is no App Store, TestFlight or download build. Both apps are built from source and
signed with **your own** Apple team. A free Personal Team works, with Apple's limits (below).

## What works today

Moonlid v0.1.0-alpha.1 was tested on one MacBook Pro (Apple M5, macOS 27.0) and one
iPhone 17 Pro (iOS 26.5.1), built with Xcode 27.3. "Earlier build" means the same code
under its earlier personal name, before the Moonlid rename. See
[SKYDIVE_RESULTS.md](SKYDIVE_RESULTS.md) for the full, dated log.

| Feature | Status |
|---|---|
| Pairing (matching codes), Mac desktop on the iPhone | Works. Earlier build: 10 minutes over USB and 10 over the iPhone's Personal Hotspot without a break |
| Remote pointer, scroll and typing from the iPhone | Works (tested on the earlier build; the renamed build was paired and streamed but not re-tested for input) |
| Live speech from AirPods into Skydive (via BlackHole 2ch) | Works. On this build Skydive typed *Hello from Moonlid* from speech. Needs BlackHole, the Mac's per-iPhone switch, and the AirPods chosen in the tray |
| Closed lid, no monitor, on power | **Experimental.** Worked once on the earlier build: 6 minutes closed on power over USB, stream live, Skydive answered by voice. Not repeated on the renamed build |
| Screen and keyboard backlight dark while closed, restored on open | Restored on open (earlier build). Dark while closed isn't verified: the panel can't be read with the lid shut |
| Freefall (open-source agent, local model, no account) | **Preview only.** The tested model, `qwen3-vl:4b-instruct`, hit the target 25/32 times (78%). Moonlid needs 90% over 32+ runs before it lets Freefall act on your Mac, so Freefall shows what it *would* do and never does it |
| Wi-Fi through a router, Remote Access over cellular, battery life | Not tested |
| Stop from the iPhone (Stop on Screen, then Skydive's own Stop) | Reported working on the earlier build; not re-tested on this build |
| Simple controls (keyboard, agent and Settings only) | New in this alpha; on by default for new installs. Covered by tests, not checked by eye on a device |
| 30 fps default stream with an optional 60 | Works. On a mostly static desktop the Mac encoded 15 frames a second instead of 88–114 and sent 0.2–0.8 Mbps instead of 0.5–1.3. Battery savings not measured |

Honest limits: Moonlid can't confirm that Skydive stopped unless it sees it, so it says
*Stop sent* and lets you check the screen. It never resubmits a request to a different agent.

## How it works

- **Mac app** (menu bar): streams your Mac's screen to the iPhone over your network or the
  cable, accepts input only from a paired iPhone you allow, keeps the Mac available for as
  long as you choose, darkens the built-in screen while the lid is closed, and runs the agent
  you pick: Skydive, Freefall, an agent you add on the Mac, or none (Manual desktop).
- **iPhone app**: shows the Mac's screen. A tray holds the agent controls: Observe or Control,
  Talk (hold to talk; the microphone starts muted every time), Insert then a separate Submit,
  and Stop.
- **Skydive** is OpenAI's agent in the ChatGPT Mac app. Moonlid drives only its visible UI and
  its keyboard shortcut, and feeds your voice through a virtual microphone. It never reads
  ChatGPT's data or credentials and never calls OpenAI services. Skydive needs an eligible
  ChatGPT plan; Moonlid isn't affiliated with or endorsed by OpenAI.
- **Freefall** is an open-source computer-use agent bundled into the Mac app with a local model
  through Ollama, on this Mac only (loopback), with no account. Speech is transcribed on the Mac.

## Requirements

| Item | Needed for | Notes |
|---|---|---|
| A Mac on macOS 14 or later (Apple silicon recommended) | everything | Tested on macOS 27.0. Screen and keyboard-backlight control is enabled only on macOS 26 and 27, where it was measured |
| Xcode 27.1 or later, opened once | building | Tested with 27.3. The Command Line Tools alone can't build the apps |
| [XcodeGen](https://github.com/yonaskolb/XcodeGen) | generating the Xcode project | `brew install xcodegen` |
| An Apple ID added to Xcode (free Personal Team is fine) | signing | |
| iPhone on iOS 16.4 or later, and a cable | the receiver | Tested on iOS 26.5.1 |
| ChatGPT for Mac with Skydive | the Skydive agent (optional) | |
| [BlackHole 2ch](https://existential.audio/blackhole/) | speaking to Skydive (optional) | You install it; Moonlid only detects it |
| [Ollama](https://ollama.com) and a vision model | Freefall (optional) | Moonlid only uses the server on 127.0.0.1 and never changes its settings |

## Install by hand

1. **Get the source** (outside iCloud-synced folders such as `~/Documents`):
   ```bash
   git clone --branch v0.1.0-alpha.1 https://github.com/DaniyalMughal1/moonlid ~/Developer/moonlid
   cd ~/Developer/moonlid
   ```
2. **Check what's there.** Nothing is changed:
   ```bash
   scripts/install.sh --check
   ```
3. **Build and install the Mac app.** It asks before writing `.env` (your team and a bundle ID
   prefix unique to it), builds into `~/Library/Caches/Moonlid`, copies `Moonlid.app` into
   `/Applications` and opens it:
   ```bash
   scripts/install.sh --mac
   ```
   On first use, macOS asks for **Screen & System Audio Recording** and **Accessibility**
   (System Settings ▸ Privacy & Security). You approve those yourself.
4. **Prepare the iPhone** (once):
   1. Connect it to the Mac with a cable, unlock it, and tap **Trust** on the phone.
   2. Open Xcode ▸ Window ▸ Devices and Simulators with the phone connected. This pairs it with
      Xcode, which makes the Developer Mode switch appear.
   3. On the iPhone: **Settings ▸ Privacy & Security ▸ Developer Mode**, turn it on, restart,
      then confirm **Turn On** after the restart.
5. **Install the iPhone app** (phone unlocked, on the cable):
   ```bash
   scripts/install.sh --iphone
   ```
   The first build registers the phone with your team. If the phone says it doesn't trust the
   developer: **Settings ▸ General ▸ VPN & Device Management**, pick your Apple ID, **Trust**.
   If signing fails, open `MeowDisplay.xcodeproj` in Xcode (the project keeps its upstream name),
   select the **OpenSidecariOS** target ▸ **Signing & Capabilities**, choose your team, and
   press **Run** once. Then run the script again.
6. **Pair**: open Moonlid on both. Allow **Local Network** on the iPhone. The Mac shows a code;
   accept only if it matches the phone's. Then, on the Mac, allow input for this phone.

**Free Personal Team limits**: an app you install stops opening after **7 days**. Run
`scripts/install.sh --iphone` again to refresh it. Apple also caps new app IDs per week.

Building by hand instead: `./generate.sh` (reads `.env`), then build the **OpenSidecarMac**
and **OpenSidecariOS** schemes in Xcode.

## First run

1. Plug the Mac in. Leave the lid open.
2. In the iPhone app, start in **Observe**. Tap **Control** to ask the Mac for input. The Mac's
   consent rules decide.
3. Check pointer, scroll and typing on a blank TextEdit document.
4. Pick an agent in the tray: **Skydive**, **Freefall** (preview), or **Manual desktop**.
   Moonlid starts on Manual desktop, so Skydive's shortcut button only appears once you
   choose Skydive.
5. Try something harmless, such as asking it to type *Hello from Moonlid* into the blank
   document. Then try **Stop**.
6. The iPhone starts with **Simple Controls**: just the keyboard, the agent button and
   Settings. Turn it off at the top of the phone's Settings for modifier keys, shortcuts,
   zoom and the Dock.

## Voice

The iPhone streams your voice only while you hold **Talk** (or turn on hands-free). It starts
muted every time and stops on release, AirPods removal, a call, leaving the app, locking the
phone, a disconnect or the Mac locking. Nothing is recorded or kept.

Voice is off until you turn on three things, once:

1. **On the Mac**: Moonlid ▸ Settings ▸ System ▸ **Live Speech from iPhone**. Choose BlackHole
   2ch, click **Play Test Phrase** while Skydive listens, and turn on **Skydive heard it** if
   it did. Then turn on **Allow live speech from** your iPhone.
2. **On the iPhone**: in the agent tray's own settings (its gear), choose your AirPods under
   **Microphone ▸ Input**. Moonlid listens only through the microphone you chose.
3. Allow the **Microphone** when iOS asks, the first time you hold Talk.

- **Skydive**: the Mac plays your voice into BlackHole 2ch. Choose BlackHole 2ch as Skydive's
  (or the Mac's) input yourself. On the AirPods' settings on the Mac, set **Connect to This
  Mac** to **When Last Connected to This Mac**, or macOS may move the AirPods to the Mac
  mid-sentence. Moonlid warns you if that happens.
- **Freefall**: your speech is transcribed on the Mac into an editable draft. You review it,
  then tap Send.

## Power, sleep and the closed lid

- **Availability** (Mac ▸ Settings ▸ System ▸ Availability): ∞ or a timer, started by you. It
  holds idle sleep only, and ends when the time runs out or you end it.
- A MacBook with its lid closed and no monitor sleeps regardless. Keeping it awake needs
  **Stay Awake with Lid Closed**, which turns on macOS's system-wide `SleepDisabled`. You
  approve it with your administrator password. It stays on after Moonlid quits or crashes
  until you choose **Turn Sleep Back On**. Moonlid always shows its real state.
- Defaults: availability runs on power only. Battery use is opt-in and ends at a 30% reserve.
  Critical heat always ends it, and serious heat lowers the stream's frame rate.
- While the lid is closed, the built-in screen and keyboard backlight are set to zero and put
  back when you open it.

## Recovery

- **Turn sleep back on**: Moonlid ▸ Settings ▸ System ▸ Availability ▸ **Turn Sleep Back On**.
  Or run this in Terminal yourself:
  ```bash
  sudo pmset -a disablesleep 0
  ```
  Check it with `pmset -g | grep SleepDisabled` (no line, or `0`, means normal sleep).
- **Screen still dark after opening the lid**: press the brightness keys, or reopen Moonlid. It
  restores the saved levels.
- **Skydive hears nothing**: see [SKYDIVE_SETUP.md](SKYDIVE_SETUP.md#6-recovery).
- **The phone says Connection lost**: Moonlid reconnects by itself. Agent status shows as
  unknown until it does, and nothing resumes on its own.
- The optional **Automatic Recovery** helper (Settings ▸ System) puts brightness and the
  microphone back if the app crashes. It can't turn sleep back on, because that needs your
  password.

Full setup, recovery and troubleshooting: [SKYDIVE_SETUP.md](SKYDIVE_SETUP.md).

## Uninstall

```bash
scripts/install.sh --uninstall
```

It lists what Moonlid left and asks before removing each item: the app, its macOS
permissions and the build cache. Turn sleep back on first if it's off. On the iPhone, touch and
hold Moonlid ▸ **Remove App**.

## Privacy and security

No accounts, no analytics, no cloud relay. The screen goes only to your paired iPhone,
end-to-end encrypted with pinned keys after you compare the codes. Input is off until you allow
it, per device. Speech is never stored. See [PRIVACY.md](PRIVACY.md) and
[SECURITY.md](SECURITY.md). Report vulnerabilities privately via GitHub's **Security ▸
Report a vulnerability** on this repository.

## Credits and license

Moonlid is an independent GPL-3.0 fork of [MeowDisplay](https://github.com/raiseCatError/meowdisplay)
v2.2.0. Its screen streaming, pairing, remote input and virtual display build on MeowDisplay and
[OpenDisplay](https://github.com/peetzweg/opendisplay) by Philip Poloczek. Moonlid adds the phone
agent controls, voice routing and availability workflow. It was modified from MeowDisplay
v2.2.0 (commit `6287a60`) in December 2026. See [LICENSE](LICENSE) and
[third-party notices](THIRD_PARTY_NOTICES.md), which also cover Insomnia, Freefall and the other
components.

Moonlid isn't affiliated with or endorsed by MeowDisplay, OpenDisplay, OpenAI, Apple or the
authors of the other components. Skydive and ChatGPT are OpenAI's. Documents inherited from
MeowDisplay (such as `ARCHITECTURE.md`, `PROTOCOL.md` and `SETUP.md`) describe the streaming
base and still use its name.

This program comes with ABSOLUTELY NO WARRANTY. It's free software, and you're welcome to
redistribute it under the terms of the GNU General Public License v3.0.
