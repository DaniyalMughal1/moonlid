// skydive-check: checks for the Skydive setup. Only `recover --apply` changes
// anything, and only what this app journaled (brightness, default input).
//
//   swift run skydive-check status     lid, panel, brightness readability, keyboard backlight, power, heat
//   swift run skydive-check devices    audio devices and the loopback driver
//   swift run skydive-check mic-proof [--uid BlackHole2ch_UID] [--phrase "Point to the File menu"] [--repeat 3] [--meter]
//   swift run skydive-check recover [--apply]   what the app still owes, and put it back if the app isn't running
//   swift run skydive-check loopback-selftest [--uid UID] [--jitter MS]   phone-coded tones through the live path, recorded back
//
// mic-proof is the "prove the last step first" check from the build brief:
// it plays a known, harmless spoken phrase into the loopback driver's output
// (by device UID) so Skydive can hear it on the driver's input, and meters
// that input. System output and default input are left unchanged.
@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import os
import SkydiveCore
import SkydiveMac

func usage() -> Never {
    print("""
    usage:
      skydive-check status
      skydive-check devices
      skydive-check mic-proof [--uid UID] [--phrase TEXT] [--repeat N] [--gap SECONDS] [--meter]
      skydive-check recover [--apply]
      skydive-check loopback-selftest [--uid UID] [--jitter MS]
    """)
    exit(2)
}

func option(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func list() {
    let defaultInput = CoreAudioDevices.defaultInput()?.uid
    print("Audio devices (in = input channels, out = output channels):")
    for device in CoreAudioDevices.all() {
        let marks = [device.uid == defaultInput ? "default input" : nil,
                     device.uid == CoreAudioDevices.blackHole2chUID ? "loopback" : nil].compactMap { $0 }
        print("  \(device.name)  [\(device.uid)]  in \(device.inputChannels) · out \(device.outputChannels)\(marks.isEmpty ? "" : "  ← " + marks.joined(separator: ", "))")
    }
    if CoreAudioDevices.usableLoopback(uid: CoreAudioDevices.blackHole2chUID) == nil {
        print("\nBlackHole 2ch is not installed. Install it yourself (see SKYDIVE_SETUP.md); this tool never installs drivers.")
    }
}

func play(uid: String, phrase: String, repeats: Int, gap: Double, meter: Bool) throws {
    guard let device = CoreAudioDevices.usableLoopback(uid: uid) else {
        print("No usable loopback device with UID \(uid). Run `skydive-check devices`.")
        exit(1)
    }
    let url = try LoopbackPhrasePlayer.synthesize(phrase)
    defer { try? FileManager.default.removeItem(at: url) }
    let samples = try LoopbackPhrasePlayer.samples(of: url)
    var loudest: Float = 0

    // The same output-only path the app uses for live speech and its test phrase.
    print("Playing \"\(phrase)\" into \(device.name) only. System output and default input are unchanged.")
    print("In Skydive: pick \(device.name) as its input if offered; otherwise set it as the Mac's input in System Settings ▸ Sound for this test only, then set it back.")
    for round in 1...max(1, repeats) {
        let recorder = meter ? try LoopbackRecorder(device: device, seconds: Double(samples.count) / 48_000 + 2) : nil
        recorder?.start()
        try LoopbackPhrasePlayer.playBlocking(uid: uid, samples: samples)
        if let recorder {
            let peak = recorder.stop().reduce(Float(0)) { max($0, abs($1)) }
            loudest = max(loudest, peak)
            print(String(format: "  round %d: %@'s input peaked at %.2f", round, device.name as NSString, peak))
        } else {
            print("  round \(round) played")
        }
        if round < repeats { Thread.sleep(forTimeInterval: gap) }
    }
    if meter {
        print(loudest > 0.01
              ? String(format: "Loopback confirmed: %@ carried the phrase back to its input (peak %.2f).", device.name, loudest)
              : "The meter stayed silent: nothing came back on \(device.name)'s input. Check Microphone access for this app.")
    }
}

@MainActor
func status() {
    let os = ProcessInfo.processInfo.operatingSystemVersion
    print("macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · boot \(BootSession.current().prefix(8))…")
    let lid = LidMonitor()
    print("Lid (AppleClamshellState): \(lid.read())")
    let panel = DisplayPower.panelContext()
    print("Built-in panel: \(panel.builtInOnline ? "online" : "not online")\(panel.builtInAsleep ? ", asleep" : "")")
    if let ext = LidMonitor.externalDisplayAttached(excluding: []) { print("External display attached: \(ext)") }
    let display = BuiltInDisplayBacklight()
    if let why = display.refusal {
        print("Panel brightness control: unavailable — \(why)")
    } else {
        let value = (try? display.read()).map { String(format: "%.3f", $0) } ?? "unreadable"
        print("Panel brightness control: available · reads \(value) · trusted now: \(display.readIsTrusted)")
    }
    let keyboard = BuiltInKeyboardBacklight()
    if let why = keyboard.refusal {
        print("Keyboard backlight control: unavailable — \(why)")
    } else if !keyboard.isPresent {
        print("Keyboard backlight: none found")
    } else {
        let value = (try? keyboard.read()).map { String(format: "%.3f", $0) } ?? "unreadable"
        print("Keyboard backlight control: available · reads \(value) · trusted now: \(keyboard.readIsTrusted)")
    }
    let power = PowerSources.snapshot()
    print("Power: \(power.sourceLabel) · battery \(power.batteryPercent.map { "\($0)%" } ?? "n/a") · thermal \(power.thermal)")
    print("Seconds since local input: \(Int(UserInput.secondsSinceLastInput()))")
    print("Nothing was changed.")
}

// MARK: recover

@MainActor
func recover(apply: Bool) {
    let paths = RecoveryPaths.standard
    let journal = OwnedChangeJournal(fileURL: paths.journal)
    if let problem = journal.loadError { print("Journal: \(problem)") }
    let beat = HeartbeatFile.read(paths.heartbeat)
    let hostAlive = beat.map { HostProcess.isHost(pid: $0.pid, expectedPath: $0.hostPath) } ?? false
    let health = HostHealthPolicy.evaluate(
        beat, now: Date(), currentBoot: BootSession.current(),
        processAlive: { pid in HostProcess.isHost(pid: pid, expectedPath: beat?.hostPath) },
        firstSeenDownAt: beat?.beatAt)
    print("Moonlid app: \(health)")
    if let agent = RecoveryAgentStatus.read(paths.agentStatus) {
        let alive = HostProcess.isHost(pid: agent.pid, expectedPath: nil)
        print("Recovery helper: \(alive ? "running" : "not running") · last check \(agent.checkedAt.formatted()) · \(agent.lastAction ?? "no action yet")")
    } else {
        print("Recovery helper: has never run")
    }

    let entries = journal.outstanding()
    if entries.isEmpty {
        print("Nothing journaled: no brightness or default-input change is waiting to be put back.")
    }
    for entry in entries {
        print("  \(entry.kind.rawValue): \(entry.original) → \(entry.target) · \(entry.phase) · since \(entry.createdAt.formatted())")
    }
    switch SleepSetting.disabled() {
    case true?: print("Sleep: disabled (SleepDisabled = 1). Turn it back on in the app, or run: sudo pmset -a disablesleep 0")
    case false?: print("Sleep: normal (SleepDisabled = 0)")
    case nil: print("Sleep: couldn't read pmset")
    }

    guard apply, !entries.isEmpty else {
        if !entries.isEmpty { print("Run again with --apply to put these back.") }
        return
    }
    switch health {
    case .healthy, .restartGrace, .idle where hostAlive:
        // `.idle` with the app still there: it writes no heartbeat while the recovery helper is off.
        print("The app is running (or just restarted): use Restore Brightness / Restore Microphone in its Settings instead.")
        return
    case .failed, .staleBoot, .idle:
        break
    }
    var finished = false
    RecoveryRunner(journal: journal).run(reason: "skydive-check recover") { report in
        for line in report.lines { print("  \(line)") }
        print(report.remaining == 0 ? "Everything journaled was put back." : "\(report.remaining) item(s) remain; see above.")
        finished = true
    }
    while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "status":
    MainActor.assumeIsolated { status() }
case "devices":
    list()
case "recover":
    MainActor.assumeIsolated { recover(apply: args.contains("--apply")) }
case "mic-proof":
    do {
        try play(uid: option("--uid", in: args) ?? CoreAudioDevices.blackHole2chUID,
                 phrase: option("--phrase", in: args) ?? "Point to the File menu",
                 repeats: Int(option("--repeat", in: args) ?? "1") ?? 1,
                 gap: Double(option("--gap", in: args) ?? "4") ?? 4,
                 meter: args.contains("--meter"))
    } catch {
        print("Failed: \(error.localizedDescription)")
        exit(1)
    }
case "loopback-selftest":
    do {
        let ok = try loopbackSelfTest(uid: option("--uid", in: args) ?? CoreAudioDevices.blackHole2chUID,
                                      jitterMs: Int(option("--jitter", in: args) ?? "0") ?? 0)
        exit(ok ? 0 : 1)
    } catch {
        print("Failed: \(error.localizedDescription)")
        exit(1)
    }
default:
    usage()
}
