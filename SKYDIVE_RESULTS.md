# Moonlid: results

The dated record of what was tested on real devices, what the automated tests
cover, and what is still unverified. Entries before the Moonlid section were
recorded under the working name Skydive Remote (bundle IDs and app names
differed; the code is the same lineage).


Recorded 15 December 2026, updated the same afternoon after adding the
recovery helper, in the evening after adding agent selection, Freefall,
local models and adapters, and late in the evening after Freefall approvals,
the bundled Freefall runtime, the BlackHole loopback check and the
`qwen3-vl:4b` benchmark, at 18:15 after signing and installing both apps,
at 18:50 after fixing the lost connection you saw, at 19:00 after the
Wi-Fi run, at 19:40 after finding why your first live speech was
silent, and at 19:55 after your retest. Both apps are signed
with your Personal Team and installed (Mac app in Applications, iPhone app
on your iPhone 17 Pro). The phone is paired, and **streaming ran 10 minutes over the cable, then
10 minutes over Wi-Fi after unplugging it, without a break** (below; the
Wi-Fi was your iPhone's Personal Hotspot). Skydive heard **Play Test
Phrase** through BlackHole, and **live speech from your AirPods now reaches
Skydive** (your retest, below). Control and the closed-lid tests are still *Not
tested*. The automated column covers the logic those tests depend on.

## Moonlid v0.1.0-alpha.1 (15 December 2026, 20:45–23:45)

Three kinds of evidence, kept apart: **on the devices tonight** (the owner
operating the iPhone, logs read on the Mac), **automated** (tests with
simulated clocks, devices and models), and **earlier** (the sections further
down, same code before the rename). The device runs before the rename used
the installed earlier build (*MeowDisplay Dev*, commit `d66c11ca`); the
renamed build's runs are in their own table below.

### On the devices tonight, earlier build (`d66c11ca`), lid open, then closed

Same MacBook Pro (M5, macOS 27.0) and iPhone 17 Pro (iOS 26.5.1), on the
70 W adapter at 100%, USB cable, AirPods Pro on the iPhone, BlackHole 2ch as
the Mac's default input (set by the owner), ChatGPT with Skydive.

| Test | Result | Evidence |
|---|---|---|
| Reconnect after the phone was away | Passed | The Mac had been redialing every 10 s; it was mirroring again as soon as the phone app opened on the cable (21:06). |
| Observe → Control, pointer, scroll, typing | Passed (owner) | The owner asked for control from the tray, the Mac allowed it, and they typed into a blank TextEdit document, moved the pointer and scrolled. The log shows the key events arriving; typed text isn't logged. |
| Disconnect and reconnect from the phone | Passed | 21:09:56.7 explicit disconnect; connected again at 21:09:59.1 (2.3 s). |
| Voice to Skydive, lid open | Passed | 2 presses (2.0 s, 11.3 s): every packet played into BlackHole, 0 gaps, both ended `reason=phone:released`. This is the first device run of the end-of-press fix (`b07a9b1a`): no press needed the Mac's 0.6 s timer. Skydive typed the request into TextEdit, but its speech recognition wrote "Moonlid" as *moonlit*. |
| Longer task, then Stop, lid open | **Not shown** | Skydive typed all 100 numbers. If Stop was pressed it came after the task finished, so this run doesn't show Stop interrupting Skydive. |
| Extend, windows on the phone's display | Passed | Extend started at 21:16:24 (1310×818 pt virtual display); TextEdit and ChatGPT were on it. |
| Stay Awake with Lid Closed | Passed | Turned on by the owner (21:15:12, password entered by them); `SleepDisabled 1` from 21:15:16. |
| Lid closed, on power, no monitor | **Passed, 5 min 58 s** | Lid closed 21:16:05 to 21:22:03 (5 s sampling of `AppleClamshellState`). The stream kept running over USB: the phone showed 116 fps with 0 stalls at 21:19. Heat stayed *nominal*. |
| Voice to Skydive, lid closed | Passed | 2 presses (4.8 s, 2.5 s), all packets played, ended on release. Skydive wrote a 4-sentence paragraph into TextEdit on the virtual display. |
| Stop, lid closed | Reported working by the owner | The paragraph was complete in the document, so the document itself doesn't show an interrupted task. |
| Screen and keyboard light after opening | Restored | Panel 0.947 before; 0.943 then 0.949 after opening (2 and 8 s later). Keyboard light 0 before and after. The app doesn't log whether the panel was actually dark while closed (the panel can't be read while the lid is shut), so "dark while closed" is **not verified**. |
| Turn Sleep Back On, End Availability | Passed | The owner turned sleep back on (password entered by them): `SleepDisabled 0` from 21:26:52, and the app no longer held any sleep assertion. Sleep was off system-wide for 11 min 36 s in all. |
| Microphone afterwards | Unchanged | BlackHole 2ch still the default input; the phone's mic stopped after every press. |

### On the devices tonight, renamed Moonlid build

Mac app built at `26d77372`, iPhone app at `79333f93` (adds Simple controls and
the tray's shortcut hint; the later commits change tests and documents only).
Both installed by `scripts/install.sh` (Release, a new bundle prefix), so the
apps started with no pairing, permissions or settings.

| Test | Result | Evidence |
|---|---|---|
| Installer, Mac and iPhone | Passed | The owner ran `scripts/install.sh`: Moonlid.app in /Applications with its own bundle ID and a valid signature; the iPhone app built, installed and opened. The old app and its pairing were left alone. |
| Pairing with matching codes | Passed | Codes confirmed by the owner at 21:32:14; the phone was recognized without a code after that. |
| Permissions | Passed, by the owner | Screen Recording and Accessibility granted by the owner in System Settings. A grant button pressed through the phone's remote input was refused by the Mac (`SECURITY: … injected input; ignored`, 21:37). |
| Mac desktop on the iPhone, 30 fps cap | Passed | Mirroring over USB and Wi-Fi from 21:37. See the stream comparison below. |
| Voice to Skydive | **Passed** | 22:14:04 and 22:14:09, 1.9 s and 5.9 s presses; 55/56 and 250/251 packets played into BlackHole, both ended `reason=phone:released`. Skydive typed **Hello from Moonlid** into a new TextEdit document. |
| Stop, Freefall preview, Simple controls on the device | Not tested | The owner skipped them. Simple controls and the Freefall preview are covered by automated tests only; Stop on this build is untested. |
| Lid closed on this build | Not tested | Tested on the earlier build above (5 min 58 s); not repeated after the rename. |

**Setup the fresh install needed** (the reasons voice and the shortcut seemed
missing at first, now in the README): turn on *Allow live speech from your
iPhone* and record the BlackHole proof on the Mac; choose the AirPods in the
tray's own settings; choose Skydive in the agent menu (Moonlid starts on Manual
Desktop, which has no Skydive shortcut).

### Stream work: earlier build vs Moonlid's 30 fps default

Same Mac, phone, USB cable and a mostly static desktop, read from the Mac's
`senderPipeline`, `videoWork` and `PHONE-STATS` lines.

| | Earlier build (21:07–21:19) | Moonlid (21:37–22:15) |
|---|---|---|
| Frames encoded per second | 88–114 | 15 (135 of 137 ten-second windows) |
| Frames shown on the phone per second | 116 | 14–15 |
| Stream data rate | 0.5–1.3 Mbps | 0.2–0.8 Mbps (average 0.38) |
| While controlling | not separated | 30 fps cap, 23 fps sent (2 windows) |
| Heat | nominal | nominal throughout |

Moonlid never reached its 5 fps quiet rate in this session: something on the
desktop kept changing, so it held the 15 fps "changing" rate. Typing and
scrolling weren't timed separately. **Battery and energy savings were not
measured** (the Mac was on power and no energy counter was read), so they're
unknown.

### Automated, on the merged Moonlid tree

| Suite | Result |
|---|---|
| SkydiveKit (`SkydiveKit/test.sh`) | 245 passed, 0 failed, 3 skipped (BlackHole hardware test, two opt-in model tests). The two model tests passed separately with `SKYDIVE_OLLAMA_SMOKE=1` against the real `qwen3-vl:4b-instruct`. |
| Mac app (`OpenSidecarMac` scheme, all classes) | **4,706 tests, 3 skipped, 0 failures** (285 s). Includes the new frame-rate cap, heat cap, static-frame skip, activity pacing, rename and link tests. After Simple controls: 4,707 tests, 1 failure (a test pinning the old fresh-phone defaults); that test was updated and its two classes rerun, 140 tests, 0 failures. |
| iOS app | Compiles (generic iOS); no UI tests were run. |
| Type-check (`tools/skydive-typecheck/typecheck-mac.sh`) | OK on the streaming branch. |

## Streaming on the devices

| Test | Result | Notes |
|---|---|---|
| First pairing and stream (18:19) | Failed, fixed | The phone showed the desktop, then *Connection lost*, and never reconnected; the Mac went back to Idle. **Cause** (both logs): you paired over the network, so the session ran over IP on the cable (`route=LAN`), not the USB channel. macOS restarted the Mac app after the Screen Recording grant, as it does. The relaunched app didn't know which cable device that phone was, so it started a cable pairing and both screens showed a code. Accepting it on the phone ended the live stream, which upstream does for any pairing you accept. The Mac's cable pairing path never finished the pairing that accepting it began, so it refused every reconnect (`media auto-connect suppressed reason=pairingInProgress`) until the phone gave up. **Fix** (`cafc064e`): the cable path finishes its pairing on success and failure; an automatic cable pairing that finds the phone already trusted with the same key withdraws before revealing its hello, so no code appears; a pairing hold that never reports back expires after 180 s. Pinning, the code check for new phones and the refusal of a changed key are unchanged. 6 new tests; full Mac suite 4,668 tests, 3 skipped, 0 failures. |
| Mac relaunch while the phone streams on the cable | Passed | 18:46, after clearing the Mac's record of which cable device the phone is: the Mac recognized the phone 8 ms into the attempt, with no code on either screen (phone log: `initiator withdrew before any code — already paired`), and was mirroring again 1.3 s later. |
| 10 minutes over the cable (USB) | Passed (both logs) | 18:36:25 to 18:46:30, opened with no code and no taps: the Mac reconnected by itself in 1.1 s. 3024×1964, USB channel over TCP. Mac: 601 one-second reports, a median of 85 frames sent per second, no network drops, no gaps. iPhone: 601 reports, a median of 84 frames shown per second; only the first second was under 30 (13, at start); 1 stall (a single 83 ms frame gap at 18:43:26); no disconnects. The screen was mostly still, so the bitrate was low (0.6 Mbps median). The phone's own reports (every 5 s): median capture-to-display time 21 ms (95th percentile 25 ms), round trip 1 ms. |
| Unplugging the cable mid-stream | Passed | 18:49:06.690 the cable was unplugged; 49 ms later the Mac was connected again over Wi-Fi (`cable detached … failing over to WiFi`, QUIC handshake 24 ms). Because the Mac's network is the phone's own Personal Hotspot, the app then moved the session to its secure TCP transport, as upstream does on a hotspot. The phone logged a few reconnects within that same second; its one-second reports never stopped. |
| 10 minutes over Wi-Fi | Passed (both logs), on Personal Hotspot | 18:49:06 to 18:59:21, still streaming afterwards. The Mac is joined to your iPhone's Personal Hotspot (`en0`, marked expensive), so this Wi-Fi link is direct between the two devices, not through a router. Mac: 610 one-second reports, a median of 61 frames sent per second (lowest 53), no network drops, no gaps. iPhone: 610 reports, a median of 59 frames shown per second (lowest 52), 5 stalls (single frame gaps of 51 to 56 ms), no gaps over 3 s. Fewer and smaller frames than over the cable on purpose: the hotspot is a Low Data Mode network, so upstream's adaptive mode chose data saver (0.75× size, 2268×1472, 10 Mbps cap, 60 fps). The phone's own reports (every 5 s): median capture-to-display time 16 ms (95th percentile 17 ms, worst report 30 ms), round trip 7 ms. The phone's log was read over the network with `devicectl` (the first try failed part-way; the second worked). **Not tested:** Wi-Fi through a router, and Remote Access over cellular. |

## Live speech on the devices

| Test | Result | Notes |
|---|---|---|
| Skydive hears BlackHole | Passed (you, 19:08–19:10) | With BlackHole 2ch as the Mac's default input, Skydive heard **Play Test Phrase**. |
| First live speech from the AirPods (19:11) | Failed, fixed | The Mac showed Live and its meter moved, but Skydive heard silence. **Cause** (Mac system log): when the press began, the Mac's player started audio on BlackHole, and macOS tells Bluetooth whenever an app starts audio (`BTAudioRoutingRequest … Start`). 0.9 s later macOS connected the AirPods to the Mac (automatic switching), which takes their microphone from the iPhone. 2.4 s in, the Mac's sound output became the AirPods, and the player's audio engine followed it, from BlackHole to the AirPods (`device change from 59 to 186`), then stopped. The meter kept moving because it measured decoded audio, not what reached BlackHole. **Fix:** the player writes to BlackHole by device through its own output-only IOProc, so a change of sound output can't move it. It starts only when the first audio arrives, when the iPhone's AirPods microphone is already in use, not when the press is announced. It stops 0.25 s after release, so the Mac isn't playing while the AirPods sit idle. The meter now shows what BlackHole actually took. If the AirPods still switch, the Mac and the iPhone say so and name the AirPods setting that stops it (setup guide, section 4, step 7). The app never changes that setting. Each press logs one line of counts. |
| Mac side, phone audio to BlackHole's input (no phone) | Passed | `check.sh loopback-selftest`: tone bursts (no words) coded as the phone does (24 kHz capture, 48 kHz 20 ms frames, Opus 24 kbps) and sent at network pace into the live player, then recorded from BlackHole's input. Without jitter: all 159 packets played, BlackHole's input matched the decoded audio sample for sample (correlation 1.000), 0 dropouts in 90 loud 20 ms windows, 0 timing slips, 61 ms from the first packet to sound, output stopped when idle. With 15 ms of jitter: the same, 72 ms. The test phrase's path: correlation 1.000, 0 dropouts. The Mac's sound output stayed on its speakers throughout, and no AirPods moved. |
| Live speech from the AirPods after the fix (19:45–19:47) | Passed (you, both logs) | You confirmed Skydive heard you. 5 hold-to-talk presses, 1.3 s to 40 s long. iPhone: every press used the AirPods microphone (Bluetooth HFP), sent 66, 62, 91, 1,946 and 1,331 packets with none refused, and ended when you let go. Mac: playback into BlackHole began 0.10 to 0.18 s after each press began, and stopped after each. |
| AirPods staying on the iPhone during a press | Passed (Mac system log), once | Through all 5 presses, no Bluetooth connection to the Mac and no change of the Mac's sound output. The logs don't show whether you had changed the AirPods' *Connect to This Mac* setting. |
| End of a press reaching the Mac | Found in your retest, fixed; **not yet seen on the devices** | On release the iPhone switched off its Bluetooth audio session before telling the Mac, and that took about 0.6 s, so the Mac's 0.6 s no-audio timer ended 3 of the 5 presses itself. No speech was lost: everything sent had played by then. Because of that, the Mac's per-press count line was never written. The iPhone now tells the Mac first, and the Mac writes the line however a press ends, with what ended it (`phone:released`, `mac:talk ended`, `mac:phone audio stopped arriving`). |

## Versions

| Item | Version |
|---|---|
| Mac | MacBook Pro, Apple M5, 24 GB (`Mac17,2`), firmware 20457.1.29 |
| macOS | 27.0 (26A428) |
| Toolchain | Xcode 27.3 (27C47), iOS SDK 27.3, Swift 6.4.4, XcodeGen 2.49.1 (upstream pins Xcode 27.1). Signing: an Apple Development certificate on your Personal Team, created by Xcode when you picked the team; the team ID is only in the gitignored `.env`. |
| ChatGPT | 26.1212.21740 installed. Skydive was not opened. |
| MeowDisplay | v2.2.0, commit `6287a60`, fork branch `personal/skydive-remote` (local commits only) |
| Insomnia (adapted code) | commit `3f474ff` |
| Freefall | 0.2.0, commit `a6bd2ef`. Bundled in the Mac app: CPython 3.13.18 (python-build-standalone `20261124`, SHA-256 checked) and 53 hash-locked packages, built from the reviewed checkout by `scripts/bundle-freefall.sh` |
| Ollama | 0.40.22 (Ollama.app on 127.0.0.1:11434), with `qwen3-vl:4b` (digest `a1b29c246319…`, 3.34 GB, Q4_K_M) and `qwen3-vl:4b-instruct` (digest `84f7ed8042fa…`, 3.34 GB, Q4_K_M, 12 min 53 s) downloaded with your approval |
| BlackHole 2ch | 0.7.1, installed by the owner. Skydive heard the test phrase through it as the Mac's default input. |
| Tailscale | 1.104.1 (CLI present; not used) |
| iPhone | iPhone 17 Pro (`iPhone18,1`), iOS 26.5.1 (23F81), paired with this Mac over the cable, Developer Mode on |
| AirPods | AirPods Pro, first used for live speech at 19:11 |
| Power during the run | battery until the model benchmark (54% at the evening check; 29% before it, 13% after it), then the 70 W USB-C adapter; Low Power Mode off; lid open |

## Brief §6 acceptance tests

*Automated* means the SkydiveKit tests with simulated clocks, power, lid,
brightness and audio (run `SkydiveKit/test.sh`). *Device* means the physical
test the brief describes.

| Test | Automated | Device | Notes |
|---|---|---|---|
| Local, Mirror and Extend | Passed (tray logic) | Not tested | `TrayTests`: starts in Observe and sends nothing; inserts once per revision; Submit needs a proven gesture and is cancelled by a context change; Esc×2 is explicit; connection loss disables input. Line breaks, tabs and control characters are refused (`PromptTextTests`). Whether text lands in the Skydive field and Stop works needs the device run. |
| Indefinite mode | Passed (30-day fake clock) | Not tested | `indefiniteNeverExpiresOverThirtyDays`, `healthyHostNeverExpires`. The 60-minute plugged-in run, phone reconnect and lid reopen are pending. |
| Switch duration | Passed | n/a | `oldTimerCannotEndNewerIndefiniteSession`, `switchBackToTimedCleansUpOnce`, `timedDurationAfterSwitchCountsFromSwitch`, `earlyTimerFireRearmsForRealDeadline`. Switching keeps the same hold, so sleep is never briefly re-enabled. |
| Indefinite recovery | Passed (logic, and the helper as a process) | Not tested | Rules: `RecoveryAgentPolicyTests` (an ∞ hold with a healthy app untouched for 30 days; crash, then the 45 s grace, then one restore; relaunch within the grace cancels; a hung app counts as down; stale boot; an overdue timed hold gets a request, then the app is ended; the battery floor and critical heat must persist; the sleep notice is shown once), plus `goneHostGetsGraceThenFails`, `partialWriteThatLandedIsRestored`, `partialWriteThatNeverLandedIsDropped`, `crashWhileDarkIsRecoveredAtLaunch`, `malformedTimedRecordIsRecoveryError`. Real processes on this Mac (see below): the helper restored a journaled brightness after a stand-in app was killed, and ended a stand-in that ignored an overdue deadline. **Not yet verified:** the helper registered as a login item from the built app (needs Xcode and signing), and recovery after a real app crash. `SleepDisabled` is never reverted automatically; the helper only reports it. |
| Lid closed on power, no monitor | n/a | Not tested | Needs the built apps, power and the phone. |
| Physical brightness | Passed (simulated panel and keyboard) | Not tested | `twoDifferentStartingLevels`, `idleDimmedCloseReadingUsesSample`, `manualAdjustmentWhileClosedIsRespected`, `macOSOverwriteDuringWakeIsRetriedOnce`, `restoreFailureStaysVisible`, `crashWhileDarkIsRecoveredAtLaunch`, `neverWritesZeroWithoutARestorableLevel`. On this Mac `check.sh status` read panel 0.453 and keyboard 0.000 without writing. No brightness was changed. |
| Live AirPods voice | Passed (codec, wire, jitter, gates) | Passed (5 presses, 19:45–19:47; Skydive heard you) | `OpusCodecTests` (24 kbps, 20 ms, 48 kHz mono with Apple's Opus encoder, resampling from Bluetooth rates), `JitterBufferTests` (40–80 ms), `MicPacketTests`, `EnvelopeTests`, `MicGateTests`, `LoopbackOutputTests` (writing into the device's buffers, resampling, pacing the jitter buffer under 0–45 ms of jitter, never through an engine that follows the sound output), `AirPodsHandoffTests`, `SkydiveLiveSpeechRoutingTests`, `PhoneMicStopOrderTests`. Skydive heard the test phrase through BlackHole. Live speech from the AirPods failed once, was fixed, and then worked (above). |
| Audio interruptions | Passed (policy) | Not tested | `routeLossStopsAndNeedsExplicitRestart`, `startsMutedAndRequiresSelectedRoute`, `macNotReadyRefuses`, `lockSilencesAndRequiresNewStart`, `watchdogSilencesAndOldGenerationCannotResume`. Calls, app backgrounding and phone lock are handled in `PhoneMicStreamer`, which needs the iOS SDK to build. |
| Phone disconnects while lid stays closed | Passed (tray reconnects in Observe) | Not tested | `connectionLossDisablesInputAndReconnectsInObserve`, `newGenerationResetsAndOldIsStale`. |
| Wi-Fi to cellular and back | n/a | Not tested | Uses upstream's transport and Remote Access unchanged. |
| Power or app failure | Passed (logic) | Not tested | `acOnlyEndsOnUnplug`, `timedExpiresAtDeadlineAndReleasesOnce`, `holdThatWontReleaseIsReported`, `endReportsPendingRestorations`, `sameBootRestartResumesIndefiniteHold`, `sameBootRestartAfterDeadlineEnds`, `staleBootRecordIsDroppedWithoutResuming`. Pre-existing and denied-admin cases use upstream's closed-lid code; the real final sleep state still has to be recorded on the device. |
| Privacy and lock | Passed (wire bounds) | Not tested | The Mac accepts `skydive` and `skydiveMic` only after admission, and drops microphone audio while the Privacy Shield hides content (code review; no Xcode test run). `unwrapRejectsOtherTypesAndJunk`, `micPacketRejectsOversizedAndInvalidFields`. Speech isn't logged or stored (code review). |
| Battery trial | n/a | Not tested | Battery is opt-in, with a 30% reserve (`refusesStartOnBatteryUnlessAllowed`, `reserveIsClamped`). |

| No Pro or keys | Passed (launch plan) | Not tested | `localModeIsLoopbackKeylessAndDryRunFirst`: Freefall's service gets `--decider local`, a loopback Ollama URL, no grounder or pointer service, and no variable ending in `_API_KEY` or `_TOKEN`; the executor and bridge never get keys. `demoIsDryRunOnlyAndCloudNeedsAKey`: cloud isn't offered in the app, and the plan refuses one without a key. The real Freefall service and MCP bridge ran with a scripted planner and no keys (below). The clean-Mac run (pair, guided model setup, a real screen task, stop) needs signing, a model and the phone. |
| Freefall voice | Passed (assembly, routing) | Not tested | `UtteranceAssemblerTests`: hold to talk only; a released press is assembled, a cancelled or cut-off one is discarded; too long, too short or too lossy is refused. `eachAgentGetsItsOwnVoicePath`: Freefall gets text transcribed on the Mac, Skydive the virtual microphone. Transcripts come back to the phone for review and are bound to the agent they were spoken to (`aSwitchClearsTheTranscriptAndAStaleOneIsRefused`). Apple's on-device recognizer refuses rather than falling back to a server; its accuracy and latency on AirPods audio are **not measured**. |
| Agent switching | Passed | Not tested | `AgentCoordinatorTests` (11 switching tests): one agent at a time; a switch pauses input, stops the mic, clears drafts, cancels the task and waits for a terminal state, or shows **Stop unconfirmed** until the owner confirms; late, duplicate and stale-generation requests are refused; a failed prompt is never forwarded; fallbacks need a fresh selection. With the real Freefall service: a dry-run task completed, a slow one was stopped and the stop was confirmed through its status (`FreefallEndToEndTests`). Switching to Skydive in the same session needs the device run. |
| Other agents | Passed (two implementations) | Not tested | The fixture agent (`skydive-fixture-agent`, a second, independent MCP server) runs as a real child process with the example profile `SkydiveKit/Examples/fixture.local.json`: start, status and cancel map; an unmapped `delete_everything` tool is never callable; a missing or changed tool disables that capability; a changed program hash disables the agent; the child gets a minimal environment. Adding one is Mac-only (Settings ▸ Other Agents); the phone sees it without an update. |
| Privacy and approvals | Passed (logic) | Not tested | New Freefall configurations start in Dry run; Live needs a model proven reliable for its exact weights (none is yet) and a fixture check, and resets when the model or its weights change (`liveNeedsAReliableModelAndAFixtureCheck`, `noMeasuredModelMeetsTheBarYet`). Approvals are bound to the task, generation and approval id (`approvalsNameTheExactRequest`, `approvalsMustBeCurrentAndUnexpired`). Lock, no phone, losing control or the master input switch cancel the task and mute (`lockCancelsTheTaskMutesInputAndNothingResumesByItself`). With no executor attached, Freefall's bridge refuses instead of capturing the screen itself (`stopIsVerifiedAndALostExecutorFailsClosed`). Freefall's confirmations reach you: its executor connects through a loopback relay that holds each `confirm.request` for Approve or Reject on the phone or the Mac and sends `confirm.reply` only then. With a stand-in Freefall service (`onlyTheOwnerAnswersAndUnansweredMeansNo`): the executor never saw a request and its own attempt to approve was dropped; a reject, an approve, a lapse (Freefall takes silence as no) and a stop (answered no) each reached the service as expected; a browser-style request (Origin header) was refused, as Freefall's own service does. Not yet seen with a real model in Background mode. Issue 193 is fixed at the pinned commit except for the past participle "purchased". |
| Packaging and compatibility | Passed (builds) | Not tested | Both apps build unsigned with Xcode 27.3. Older phones without agent support keep the virtual microphone only while Skydive or Manual is selected (`anOlderPhoneOnlyEverFeedsTheVirtualMicrophone`). Freefall is bundled: the Mac app carries its runtime in `Contents/Resources/Freefall` (312 MB), so there's no separate Freefall install and no Python environment. The same end-to-end tests pass on the bundled runtime as on the checkout, and again after signing it ad-hoc with the hardened runtime as the build step does. A signed build with your identity hasn't been made. |

Latency (median and 95th percentile over 30 filmed taps): **not measured.**

### Freefall at the pinned commit

Run in a reviewed checkout outside the repository, with Freefall's own
commands:

| Check | Result |
|---|---|
| `make demo` (offline dry run) | Passed |
| `make test` | Python 1948 passed, 27 skipped; Swift 384 passed, 3 skipped |
| `make test-protocol` | Python 10 and Swift 2 passed; the Rust part didn't run (no `cargo` on this Mac) |
| Dry run over MCP reaching the running service | Passed (`observe` returned the stand-in executor's frame) |
| Local model: digest, memory, latency, accuracy | Measured for `qwen3-vl:4b` (below). Not usable as the planner as downloaded. |
| Bundled runtime (`scripts/bundle-freefall.sh`) | Built with Freefall's own packager: runtime SHA-256 ok, 53 hash-locked packages, its smoke import and its build-path leak check passed; 9,375 files, 306 MB |

### Local model: `qwen3-vl:4b` as Freefall's planner

`scripts/bench-freefall-model.py`, run with the bundled runtime against the
existing Ollama. It never captures the screen or sends input: each case is a
synthetic 1280×800 screenshot with known targets (a Save dialog, a toolbar, a
form field, a file list, a settings toggle, a browser shortcut, a search box,
a button in the far corner). The model gets the prompt Freefall's planner
sends on a turn, through Freefall's own provider (thinking off, as Freefall
sets it), and Freefall's parser reads the reply. 8 cases × 2 coordinate
spaces × 2 runs, on battery. Results: `~/Library/Caches/SkydiveRemote/bench/qwen3-vl-4b.json`.

| Measure | Result |
|---|---|
| Model | `qwen3-vl:4b`, digest `a1b29c246319cdcb1f3842f36d29f198f737c0cf516ba1bcba34b1b974e87980`, 3.34 GB, Q4_K_M, 4.0B parameters. Ollama's default tag for this model is Qwen's **thinking** build. |
| Download | 3.34 GB in 17 min 51 s into the existing Ollama; no Ollama setting changed |
| Load | 1.55 s (1.82 s to the first token of a one-token request), straight after the download |
| Memory | 3.68 GB, all on the GPU, 4,096-token context (Ollama `/api/ps`) |
| Prompt | about 2,000 tokens per turn (Freefall's prompt and the screenshot) |
| Accuracy, pixels (Freefall's default for this model) | 2 of 16 (the browser shortcut, twice) |
| Accuracy, Freefall's 0–1000 grid | 3 of 16 (the browser shortcut twice, the Save dialog once) |
| Time to the first command | 10.5–19.3 s, on the 7 replies that had one |
| Whole reply | 18.4 s median, 20.5 s longest |
| Battery | 29% to 13% over the 10-minute run |

25 of 32 replies spent the whole 600-token budget thinking and returned no
command, even though Freefall asks Ollama to turn thinking off. The two
pixel-space clicks that came back (583, 565 and 650, 365) missed in pixels
but land on Save and on the Dark mode switch when read on the 0–1000 grid:
the model writes grid coordinates, so Freefall's `coordinate_space` needs to
be `norm1000` for it. As downloaded, this model isn't usable as Freefall's
planner.

Since then, Skydive Remote tells Freefall how to read each model's clicks
(`FreefallModelProfile`): Qwen3-VL on the 0–1000 grid
(`FREEFALL_COORDINATE_SPACE=norm1000`, given only to Freefall's service),
Qwen2.5-VL in pixels, others Freefall's default. Settings flags Qwen3-VL's
thinking builds. **Live is locked until a model is proven reliable**: it
needs a built-in record for the exact weights showing at least 29 of 32
benchmark runs on target in that coordinate space, besides your fixture
check. No model has one, so Freefall stays in Dry run, and the launch plan
refuses Live without it even if a stored setting says Live.

### Local model: `qwen3-vl:4b-instruct` (Moonlid, 15 Dec 2026, 20:45)

The same benchmark, on Freefall's 0–1000 grid only (the space Moonlid picks
for Qwen3-VL), 4 runs of each of the 8 cases = 32 runs, on power with the lid
open and no stream running. Command:

```sh
"$HOME/Library/Caches/SkydiveRemote/freefall-bundle/Freefall/python/bin/python3" -I -B \
  scripts/bench-freefall-model.py --model qwen3-vl:4b-instruct \
  --spaces norm1000 --repeat 4 --out results.json
```

Results: [`docs/bench/qwen3-vl-4b-instruct-norm1000-2026-12-15.json`](docs/bench/qwen3-vl-4b-instruct-norm1000-2026-12-15.json).

| Measure | Result |
|---|---|
| Model | `qwen3-vl:4b-instruct`, digest `84f7ed8042fa7cdbd902f7dcb7d0370e032095047cc3244179f263b77b5bc318`, 3.34 GB, Q4_K_M, 4.0B parameters, Ollama 0.40.22 on 127.0.0.1 |
| Runs | 32 (8 cases × 4), every reply had a command |
| On target | **25 of 32 (78%)**: Save dialog 4/4, toolbar 4/4, form field 4/4, settings toggle 4/4, browser shortcut 4/4, far-corner button 4/4, file list 1/4 (double-clicked above the file), search box 0/4 (typed without clicking the box first) |
| Cold start | 2.3 s to load |
| Memory | 3.68 GB, all on the GPU, 4,096-token context |
| Time to the first command | 0.38 s median once loaded (2.9–3.8 s on the first, cold round) |
| Whole reply | 0.59 s median, 4.5 s longest |
| Power | the battery controller reported the Mac's draw for one request only (19.9 W, about 0.016 Wh); on power at 100% it mostly reports nothing, so energy per request is **not measured** |

**Verdict: below the gate.** Moonlid lets Freefall act only with a record
for the exact weights showing at least 90% over 32 or more runs (29 of 32).
78% isn't enough, so Freefall stays in Dry run: it shows the action it
proposes and never sends it. The gate wasn't changed. The thinking build
(`qwen3-vl:4b`) was not rerun.

Freefall's Swift tests left preference files named `ai.freefall.app.*-tests`
and `freefall.tests.*` in `~/Library/Preferences`, and empty
`~/Library/Application Support/Freefall` and `~/Library/Logs/Freefall`
folders. They weren't removed.

## Build instructions from the brief

| Item | Result | Notes |
|---|---|---|
| Build and test unmodified targets | Partly | Before any change, all 297 Mac, shared and Mac-receiver sources of v2.2.0 type-checked with `swiftc` (`typecheck-mac.sh --upstream`). The unmodified targets weren't built with Xcode. |
| Build the forked targets | Passed (unsigned) | `OpenSidecarMac` (macOS) and `OpenSidecariOS` (generic iOS) build with Xcode 27.3 and `CODE_SIGNING_ALLOWED=NO`, with no warnings from fork files. One iOS fix was needed for Swift 6.4 (`PhoneMicStreamer` read a notification across actors). `typecheck-mac.sh`: OK. |
| Mac app unit tests (`OpenSidecarMac` scheme) | 4,657 of 4,662 passed; the other 5 now updated and passing | Unsigned, run from a clone outside `~/Documents` (in `~/Documents` the run waits on a macOS privacy prompt for the Documents folder). 3 skipped. The 5 failures were upstream configuration checks expecting upstream's bundle IDs and Sparkle feed (`SparkleConfigurationTests` ×3, `UnifiedMacAppTests` ×2). They now check the fork's intended setup instead: bundle IDs from `BUNDLE_ID_PREFIX`, never upstream's; no update feed and automatic checks off; the receiver unchanged. Those two suites: 44 tests, 0 failures. **Full suite rerun on power at commit `9cb12a6e`: 4,662 tests, 3 skipped, 0 failures** (3 min 30 s). **Again at `cafc064e` with the reconnection fix: 4,668 tests, 3 skipped, 0 failures** (3 min 3 s). **With the live speech fix: 4,671 tests, 3 skipped, 0 failures** (3 min 20 s); SkydiveKit 218 tests, 0 failures, and its opt-in test that plays into the real BlackHole (`SKYDIVE_AUDIO_DEVICE_TESTS=1`) passed. Keychain writes log `-34018` without a signing identity; those tests still passed. |
| Signed builds and install | Passed (in use) | Automatic signing with your Personal Team, Debug, bundle IDs under a personal prefix (`~/Library/Caches/SkydiveRemote/xcode/build-signed.sh`). **Mac**: `MeowDisplay Dev.app` signed with the hardened runtime and its provisioning profile, `codesign --verify --deep --strict` passed, Freefall's runtime inside it signed with the same team; copied to `/Applications` and started. Gatekeeper's assessment rejects a development-signed app, as expected; it runs because it was built here (no quarantine flag). The recovery helper and Start at Login stay off until you turn them on. **iPhone**: built for your phone (its UDID is in the profile) and installed with `devicectl`. A free-team profile lasts 7 days: this one expires **22 December 2026**, after which the app won't open until it's rebuilt and reinstalled. iOS asks you to trust the developer once before the app opens. The iPhone build must run from a copy outside `~/Documents`: inside it, Xcode's asset compiler is refused access to the Documents folder. |
| SkydiveKit tests | Passed | 200 tests in 37 suites (`SkydiveKit/test.sh`), including the original 123. The Freefall end-to-end tests run on the reviewed checkout and on the bundled runtime when each is present. |
| Freefall bundled in the Mac app | Passed (unsigned build; ad-hoc signing checked) | `scripts/bundle-freefall.sh` once, then every Mac build copies the runtime into the app (Embed Freefall step). The unsigned Debug build carries it (312 MB). The signing step, run with an ad-hoc identity: 84 libraries and 2 executables signed with the hardened runtime, `codesign --verify` passed, and the end-to-end tests passed on that copy. |
| Recovery helper: crash | Passed (stand-in app) | SwiftPM build of `skydive-recovery-agent` run against a scratch folder, with `/bin/sleep` as the app writing heartbeats and an indefinite hold. While it was alive, no action. Killed at 15:00:03; the helper restored at 15:00:56 (grace period), confirmed the panel level 2 s later and cleared the journal. The journal entry recorded the panel's current level (0.500) as both the original and the target, so nothing visibly changed. |
| Recovery helper: overdue timed hold | Passed (stand-in app) | Heartbeat with a deadline 3 minutes past. The helper posted the re-check request (a stand-in listener received it); 60 s later it re-verified the process path and sent SIGTERM (exit 143). |
| Recovery helper as a login item | Not tested | Needs the Xcode build: `SMAppService` registration, the *Background Items Added* approval, launch at login, KeepAlive restart. The generated Xcode project embeds `SkydiveRecoveryAgent` in `Contents/MacOS` (signed on copy) and writes `Contents/Library/LaunchAgents/<bundle id>.recovery.plist` (script run with stand-in values: valid plist). |
| Prove Skydive accepts the virtual microphone | Passed (you heard Skydive respond to Play Test Phrase, with BlackHole as the default input) | `check.sh mic-proof --meter` played "Point to the File menu" into BlackHole 2ch only and heard it on BlackHole's input (peak 0.70); a separate listener heard the same. Two fixes were needed on macOS 27: `say` refuses float AIFF, so the phrase is now a CAF file (this also fixes **Play Test Phrase**), and a meter in a second audio engine never got audio, so one engine now plays and listens. You then set BlackHole as the Mac's default input yourself and Skydive heard **Play Test Phrase**. Both the test phrase and `mic-proof` now use live speech's own output path (by device, output only). |
| Read-only Mac probes | Passed | `check.sh status` (lid, panel, brightness, keyboard, power, heat), `check.sh devices`, `check.sh recover` (nothing journaled, `SleepDisabled 0`). |
| No system setting changed silently | Passed (code review) | `SleepDisabled` changes only through upstream's administrator prompt. Switching the default input asks first and is journaled. Nothing changed on this Mac. |
| No privileged service | Passed (code review) | The only background item is the optional user-level recovery helper, off until you turn it on. No launch daemon, driver or administrator rights. It has no network listener and accepts no commands. It works only with the app's heartbeat, change journal and its own status file in `~/Library/Application Support/SkydiveRemote`, and reads `pmset -g`. |
| ChatGPT left alone | Passed | No code reads, changes or calls ChatGPT or OpenAI. It's reached only through the screen and the virtual microphone, as a person would. |

## Not verified on hardware

Treat these as unknown until the device run:

- The built-in panel's brightness reaching 0 with the lid closed. Also
  whether macOS overrides it on wake on this M5 and macOS 27 (the 2-second
  recheck handles one override).
- The keyboard backlight responding to the same calls.
- `CGVirtualDisplay` surviving lid closure without a monitor.
- Whether Skydive's overlay and Stop button appear on the phone's virtual
  display.
- How well Skydive understands speech carried over AirPods' Bluetooth
  microphone (16 or 24 kHz) beyond one session of five presses, and whether
  the AirPods stay on the iPhone every time (one session so far).
- Freefall's real executor connecting through the approval relay. Its input
  tap and screen capture ask macOS for Input Monitoring and Screen
  Recording, so it wasn't run here. Because it runs inside Skydive Remote,
  macOS may apply Skydive Remote's own Screen Recording and Accessibility
  permissions to it.
- A Freefall approval coming from a real model in Background mode, and the
  bundled runtime signed with your own identity.
- Echo when Skydive's voice plays on the Mac while you speak.
- The tray button's position next to upstream's controls on small iPhones.
- While the Mac's Privacy Shield is asking for the login password, the Mac
  drops every Skydive message from the phone, including Turn Off
  Availability and Restore Mac Screen. This is upstream's rule: nothing a
  device sends may change the Mac at that moment. The phone isn't told, so
  such a request simply gets no reply. While the Mac is locked, microphone
  audio is dropped too, and the phone's microphone stops when the Mac
  reports the lock.
- Stop is a two-finger zoom and tap on Skydive's own button. There's no
  programmatic zoom.
