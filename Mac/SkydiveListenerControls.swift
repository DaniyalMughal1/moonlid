// Moonlid (GPL-3.0): "Listen only while held" for Skydive, on the Mac. What
// one-hold voice needs (from the live-speech and Talk settings), and the
// owner's recovery actions: Check Skydive Mic (reads, never presses) and
// Mute Skydive Once (Skydive's own mute or cancel control once, never start;
// the tested ⌘D toggle only when that control can't be read). They run only
// at the owner's click on this Mac.

import AgentPickerCore
import AppKit
import SkydiveCore
import SkydiveMac

extension SkydiveHost {
    /// Skydive's Talk profile (Skydive's own app, or ChatGPT's in older builds), if the owner added one.
    var skydiveTalkProfile: TalkProfile? { talkProfiles.profiles.first { SkydiveApp.isSkydive($0.bundleID) } }

    /// The app that owns Skydive's panel and microphone: the standalone Skydive app when
    /// it runs (26.1214 and later), otherwise ChatGPT (older builds hosted the panel).
    private var skydiveApp: NSRunningApplication? {
        for id in [SkydiveApp.bundleID] + SkydiveApp.chatGPTBundleIDs.sorted() {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { !$0.isTerminated }) {
                return app
            }
        }
        return nil
    }

    /// Whether Skydive runs, and whether it is listening: its own control when
    /// readable, else whether macOS reports the process capturing audio.
    func skydiveMicState() -> (running: Bool, state: AppMicState) {
        guard let app = skydiveApp, let id = app.bundleIdentifier else { return (false, .off) }
        if id == SkydiveApp.bundleID {
            switch skydiveReader.read() {
            case .live, .connecting: return (true, .on)
            case .idle: return (true, .off)
            case .notRunning: return (false, .off)
            case .unknown: break
            }
        }
        return (true, AppAudioInputReader.state(bundleID: id, pid: app.processIdentifier))
    }

    /// For the paired test: whether the profile's app is listening, read on this Mac.
    func testMicState(_ profile: TalkProfile) -> AppMicState {
        if SkydiveApp.isSkydive(profile.bundleID) {
            let mic = skydiveMicState()
            return mic.running ? mic.state : .off
        }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: profile.bundleID)
            .first(where: { !$0.isTerminated }) else { return .off }
        return AppAudioInputReader.state(bundleID: profile.bundleID, pid: app.processIdentifier)
    }

    /// After a passed test: Skydive keeps a muted voice connection on the microphone it
    /// opened with (the Mac's own, during a test), and a later hold would resume it there.
    func testLeftOpenNote(_ profile: TalkProfile) -> String? {
        guard SkydiveApp.isSkydive(profile.bundleID), skydiveReader.mutedConnectionOpen() == true else { return nil }
        return "Skydive kept this test's voice connection open, muted, on the Mac's own microphone. "
            + "End that voice session in Skydive before your first hold, so the hold starts a new one that hears your iPhone."
    }

    func skydiveVoiceReport(accessibility: Bool) -> SkydiveVoiceReport {
        let profile = skydiveTalkProfile
        let profileState: SkydiveVoiceReport.Profile
        if let profile {
            if profile.behavior != .toggle || profile.shortcut?.hidUsage == nil {
                profileState = .notToggle(profile.behavior.label)
            } else if !profile.pairTested || profile.testedWindowKind == nil {
                profileState = .untested
            } else {
                profileState = .tested
            }
        } else {
            profileState = .missing
        }
        let mic = skydiveMicState()
        let listener: SkydiveVoiceReport.Listener
        if let profile, isTalkDisarmed(profile.id) {
            listener = .uncertain
        } else if !mic.running {
            listener = .off
        } else {
            listener = switch mic.state {
            case .on: .on
            case .off: .off
            case .unreadable: .unreadable
            }
        }
        return SkydiveVoiceReport(
            loopbackInstalled: loopbackDevice != nil, proofPassed: proofIsCurrent,
            phoneAllowed: micConsent.values.contains(true),
            hearsPhone: borrowInput.values.contains(true) || profile?.audioPath == .appSelectsLoopback,
            accessibility: accessibility, profile: profileState, listener: listener, appRunning: mic.running)
    }

    /// "Set Up Hold to Talk": Skydive's suggested ⌘D toggle. An existing profile
    /// that isn't that toggle becomes it, untested again. Nothing is pressed.
    @discardableResult
    func setUpSkydiveTalk() -> TalkProfile {
        // The standalone Skydive app when it's installed, else ChatGPT (older builds).
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: SkydiveApp.bundleID) != nil
            || !NSRunningApplication.runningApplications(withBundleIdentifier: SkydiveApp.bundleID).isEmpty
        let bundleID = installed ? SkydiveApp.bundleID : TalkPresets.chatGPTBundleID
        guard var profile = TalkPresets.suggestion(bundleID: bundleID, appName: "Skydive") else {
            preconditionFailure("Skydive has a Talk preset")
        }
        if let existing = skydiveTalkProfile {
            if existing.behavior == .toggle, existing.shortcut?.hidUsage != nil { return existing }
            profile.id = existing.id
            profile.audioPath = existing.audioPath
            profile.createdAt = existing.createdAt
        }
        saveTalkProfile(profile)
        return profile
    }

    /// Reads Skydive's microphone and re-arms a disarmed toggle only on what macOS reports. Presses nothing.
    func checkSkydiveMic(rearm: Bool = true) -> String {
        let mic = skydiveMicState()
        let finding = ListenerCheck.check(running: mic.running, state: mic.state)
        if rearm, ListenerCheck.rearms(finding), let profile = skydiveTalkProfile, isTalkDisarmed(profile.id) {
            resetVoiceState(id: profile.id)
        }
        Log.info("skydive: mic check finding=\(finding)")
        return ListenerCheck.message(finding, appName: "Skydive")
    }

    /// Skydive's own mute (or cancel) control once, never start, then a verified
    /// check; only when that control can't be read, at most one press of the tested
    /// toggle in its tested panel, then one read-back. Never a second press.
    func muteSkydiveOnce() async -> String {
        if skydiveReader.target() != nil, skydiveReader.read().isKnown {
            if case .refused(let why) = talk.retrySkydiveMute(by: nil) { return why }
            // The same bounded check as after a release (about 4 s at most), then what Skydive reports.
            for _ in 0..<48 where talk.verifyingSkydive { try? await Task.sleep(for: .milliseconds(125)) }
            if talk.hold != nil { return SkydiveHold.heldDetail }
            switch skydiveReader.read() {
            case .idle, .notRunning: return "Skydive's microphone is off."
            case .live, .connecting: return "Skydive still shows its microphone on. Turn it off in its panel."
            case .unknown(let why): return "Pressed once, but Skydive's control can't be read now (\(FocusedTalkCoordinator.phrase(why))). Check its panel."
            }
        }
        let name = "Skydive"
        let profile = skydiveTalkProfile
        // Before anything comes forward: only a Skydive that reports listening.
        let before = skydiveMicState()
        if let refusal = ListenerCheck.muteRefusalBeforeFocus(profile: profile, running: before.running, state: before.state,
                                                              accessibility: AXIsProcessTrusted()) {
            return refusal.message(appName: name)
        }
        guard let app = skydiveApp, let profile, let combo = profile.shortcut, let into = app.bundleIdentifier else {
            return ListenerCheck.MuteRefusal.notRunning.message(appName: name)
        }
        app.activate()
        try? await Task.sleep(for: .milliseconds(400))
        // Again at the moment of the press: same app, tested window kind, still listening.
        let now = skydiveMicState()
        if let refusal = ListenerCheck.muteRefusal(profile: profile, running: now.running, state: now.state,
                                                   focus: FocusedAppReader.snapshot(), accessibility: AXIsProcessTrusted()) {
            return refusal.message(appName: name)
        }
        if let refused = LocalShortcutTester.press(combo, into: into) {
            Log.info("skydive: mute once refused (\(refused))")
            return "Nothing was pressed. Turn Skydive's voice off in its panel."
        }
        try? await Task.sleep(for: .milliseconds(600))
        let outcome = ListenerCheck.afterMute(skydiveMicState().state)
        if outcome == .muted, isTalkDisarmed(profile.id) { resetVoiceState(id: profile.id) }
        Log.info("skydive: mute once outcome=\(outcome)")
        return ListenerCheck.message(outcome, appName: name)
    }
}
