import Foundation
import Testing
@testable import SkydiveCore

@MainActor
final class FakeKeys: TalkKeySink {
    enum Event: Equatable { case press(String), down(String), up(String) }
    var events: [Event] = []
    var refuse = false
    func press(_ combo: KeyCombo, peerID: String) -> Bool { record(.press(combo.symbolLabel)) }
    func down(_ combo: KeyCombo, peerID: String) -> Bool { record(.down(combo.symbolLabel)) }
    func up(_ combo: KeyCombo, peerID: String) -> Bool { record(.up(combo.symbolLabel)) }
    private func record(_ event: Event) -> Bool {
        guard !refuse else { return false }
        events.append(event)
        return true
    }
}

/// One test rig: a focused app, its profile, preconditions, a Core Audio fake behind a real borrower.
@MainActor
final class TalkRig {
    let keys = FakeKeys()
    let delays = FakeDelays()
    let backend: FakeInputBackend
    let borrower: InputBorrower
    var focus: FocusSnapshot? = FocusSnapshot(bundleID: TalkPresets.claudeBundleID, appName: "Claude", pid: 42, windowNumber: 7)
    var profile: TalkProfile? = TalkProfile(bundleID: TalkPresets.claudeBundleID, appName: "Claude", shortcut: .commandD,
                                            behavior: .toggle, pairTested: true)
    var appMic: AppMicState = .unreadable
    /// What a toggle does to the app (when its state is readable).
    var readable = false
    var block: TalkSetupStep?
    var blockKeysOnly: TalkSetupStep?
    var borrowOn = true
    /// The devices the app records from, as macOS would report them (nil: not recording or unreadable).
    var recording: [String]?
    var logs: [String] = []
    var statuses: [TalkStatusMessage] = []
    var audio: [TalkAudioCommand] = []
    var coordinator: FocusedTalkCoordinator!

    init(current: String = "BuiltInMicrophoneDevice",
         precondition: ((String, Bool) -> TalkSetupStep?)? = nil) {
        backend = FakeInputBackend(current: current, devices: [InputBorrowerTests.builtIn, InputBorrowerTests.blackHole])
        borrower = InputBorrower(journal: OwnedChangeJournal(fileURL: tempJournalURL()), backend: backend, scheduler: delays,
                                 bootSessionID: { "boot" })
        coordinator = FocusedTalkCoordinator(keys: keys, borrower: borrower, delays: delays, hooks: .init(
            focus: { [unowned self] in self.focus },
            profile: { [unowned self] snap in self.profile?.bundleID == snap.bundleID ? self.profile : nil },
            precondition: precondition ?? { [unowned self] _, needsKeys in self.block ?? (needsKeys ? self.blockKeysOnly : nil) },
            borrowsInput: { [unowned self] _ in self.borrowOn },
            inputIsLoopback: { [unowned self] in self.backend.current == "BlackHole2ch_UID" },
            micState: { [unowned self] _, _ in self.readable ? self.appMic : .unreadable },
            loopbackUID: { "BlackHole2ch_UID" },
            status: { [unowned self] _, message in self.statuses.append(message) },
            audio: { [unowned self] command in self.audio.append(command) },
            log: { [unowned self] line in self.logs.append(line) },
            appInputDevices: { [unowned self] _ in self.recording }))
    }

    func owner(_ press: UInt32 = 1, peer: String = "phone-a") -> InputBorrower.Owner {
        .init(peerID: peer, connectionGeneration: 3, press: press)
    }

    /// Lets every armed delay run (time passes) until nothing is left.
    func settle() { delays.runUntilIdle() }

    var lastPhase: TalkPhase? { statuses.last?.phase }
}

@MainActor
struct FocusedTalkTests {
    @Test func stableToggleKnownOffIsOnePairPerHold() {
        let rig = TalkRig()
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.keys.events == [.press("⌘D")])
        #expect(rig.backend.current == "BlackHole2ch_UID")
        #expect(rig.lastPhase == .listening)
        #expect(rig.audio == [.hold, .flow])
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events == [.press("⌘D"), .press("⌘D")])
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
        #expect(rig.lastPhase == .ended)
        #expect(rig.statuses.last?.mayStillListen == false)
        // Never Control–Space, Return or anything else.
        #expect(!rig.keys.events.contains { if case .press(let k) = $0 { k != "⌘D" } else { true } })
    }

    /// The log says whether a hold switched the Mac's input and what became of it
    /// at the end: the only way to tell afterwards who left the virtual mic selected.
    @Test func theLogSaysWhatTheHoldDidToTheMacInput() {
        let rig = TalkRig()
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        let switched = rig.logs.filter { $0.contains("input borrowed") || $0.contains("input given back") }
        #expect(switched == ["focusedTalk: input borrowed (switched to the phone)",
                             "focusedTalk: input given back outcome=restored"])
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")

        // Already the virtual mic, and no record of Moonlid choosing it: left as it is, and said so.
        let kept = TalkRig(current: "BlackHole2ch_UID")
        kept.coordinator.begin(kept.owner(), mode: .holdToTalk)
        kept.settle()
        kept.coordinator.end(kept.owner(), .released)
        kept.settle()
        let lines = kept.logs.filter { $0.contains("input borrowed") || $0.contains("input given back") }
        #expect(lines == ["focusedTalk: input borrowed (the phone was already the input; nothing to give back)",
                          "focusedTalk: input given back outcome=nothingToDo"])
        #expect(kept.backend.current == "BlackHole2ch_UID")
    }

    @Test func alreadyListeningGetsZeroChords() {
        let rig = TalkRig()
        rig.readable = true
        rig.appMic = .on
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.lastPhase == .listening && rig.statuses.last?.verified == true)
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
    }

    @Test func readableAppIsVerifiedListening() {
        let rig = TalkRig()
        rig.readable = true
        rig.appMic = .off
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        #expect(rig.keys.events == [.press("⌘D")])
        rig.appMic = .on // the app turned its mic on
        rig.settle()
        #expect(rig.lastPhase == .listening && rig.statuses.last?.verified == true)
    }

    @Test func manualStopIsNeverToggledBack() {
        let rig = TalkRig()
        rig.readable = true
        rig.appMic = .off
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.appMic = .on
        rig.settle()
        rig.appMic = .off // the owner stopped dictation on the Mac
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events == [.press("⌘D")])
    }

    @Test func holdProfileSendsOneDownAndOneMatchedUp() {
        let rig = TalkRig()
        rig.profile?.behavior = .hold
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        rig.coordinator.end(rig.owner(), .unsafe("Connection lost"))
        rig.settle()
        #expect(rig.keys.events == [.down("⌘D"), .up("⌘D")])
    }

    /// Not tested and unreadable: no keys, but the app still hears the phone,
    /// and the phone says how to get one-hold voice.
    @Test func untestedProfileWithUnreadableStateSendsNoKeysButStillTalks() {
        let rig = TalkRig()
        rig.profile?.pairTested = false
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.lastPhase == .listening)
        #expect(rig.statuses.contains { $0.detail.contains("Test") && $0.detail.contains("shortcut") })
        #expect(rig.audio.last == .flow)
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
    }

    /// ⌘D belongs to Skydive's panel, not ChatGPT's main window: until the
    /// owner's test has seen the panel, no keys even when the state is readable.
    @Test func skydiveNeedsItsTestedPanelBeforeAnyKey() {
        let rig = TalkRig()
        rig.focus = FocusSnapshot(bundleID: TalkPresets.chatGPTBundleID, appName: "ChatGPT", pid: 50, windowNumber: 2)
        rig.profile = TalkPresets.suggestion(bundleID: TalkPresets.chatGPTBundleID, appName: "ChatGPT")
        rig.readable = true
        rig.appMic = .off
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.lastPhase == .listening, "audio only until tested")
    }

    @Test func audioOnlyNeedsNoControlAndSendsNoKeys() {
        let rig = TalkRig()
        rig.profile?.behavior = .audioOnly
        rig.blockKeysOnly = .allowControl // Control is off: fine for audio only
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.lastPhase == .listening)
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
    }

    @Test func lostControlBlocksBeforeAnyKey() {
        let rig = TalkRig()
        rig.blockKeysOnly = .allowControl
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.statuses.last?.setup == .allowControl)
        #expect(rig.backend.writes.isEmpty)
    }

    /// An app without a profile still hears the phone (as before v0.3), with
    /// no keys. Terminals stay blocked with the Dictate text hint unless the
    /// owner added one (always audio only).
    @Test func anAppWithoutAProfileGetsAudioOnlyAndNoKeys() {
        let rig = TalkRig()
        rig.focus = FocusSnapshot(bundleID: "com.example.unknown", appName: "Notes", pid: 9, windowNumber: 3)
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.lastPhase == .listening)
        #expect(rig.statuses.last?.target == "Notes · audio only")
        #expect(rig.audio.last == .flow)
        #expect(rig.backend.current == "BlackHole2ch_UID", "System Default apps still hear the phone")
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
    }

    @Test func terminalsWithoutAProfileAreBlockedWithNoKeys() {
        let rig = TalkRig()
        rig.focus = FocusSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", pid: 9)
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.statuses.last?.setup == .addAppOnMac)
        #expect(rig.statuses.last?.detail.contains("Dictate text") == true)
        #expect(rig.backend.writes.isEmpty)
    }

    /// The paired test remembers which kind of window it ran in (Skydive's
    /// panel, say): keys go only to that kind of window afterwards.
    @Test func keysGoOnlyToTheKindOfWindowThatWasTested() {
        let rig = TalkRig()
        rig.profile?.testedWindowKind = .panel
        rig.focus?.windowKind = .standard   // the app's main window, not the tested panel
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.statuses.last?.setup == .focusApp)
        #expect(rig.backend.writes.isEmpty)

        let again = TalkRig()
        again.profile?.testedWindowKind = .panel
        again.focus?.windowKind = .panel
        again.coordinator.begin(again.owner(), mode: .holdToTalk)
        again.settle()
        #expect(again.keys.events == [.press("⌘D")])
    }

    @Test func secureFieldSendsNothing() {
        let rig = TalkRig()
        rig.focus?.secureInput = true
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        #expect(rig.keys.events.isEmpty && rig.statuses.last?.setup == .secureField)
    }

    @Test func earlyReleaseDuringASlowSwitchSendsNoKeysAndRestores() {
        let rig = TalkRig()
        rig.backend.delayWrites = true
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.coordinator.end(rig.owner(), .released)
        rig.backend.land() // the switch lands after release
        rig.backend.land() // and is undone
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
        #expect(rig.audio.last == .discard)
    }

    @Test func focusChangeBeforeDispatchSendsNoKeys() {
        let rig = TalkRig()
        rig.backend.delayWrites = true
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.focus = FocusSnapshot(bundleID: "com.apple.finder", appName: "Finder", pid: 1)
        rig.backend.land() // the switch lands; the recheck sees Finder and ends the press
        rig.backend.land() // the restore lands
        rig.settle()
        #expect(rig.keys.events.isEmpty) // Finder never gets ⌘D (it would duplicate a file)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
    }

    @Test func switchingWindowsMidSpeechNeverRetargetsTheToggle() {
        let rig = TalkRig()
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        rig.focus?.windowNumber = 99 // another window of the same app
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events == [.press("⌘D")])
        #expect(rig.statuses.last?.mayStillListen == true)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
        // Disarmed until the owner resets it.
        rig.focus?.windowNumber = 7
        rig.coordinator.begin(rig.owner(2), mode: .holdToTalk)
        #expect(rig.statuses.last?.setup == .testShortcutOnMac)
        rig.coordinator.resetVoiceState(profileID: rig.profile!.id)
        rig.coordinator.begin(rig.owner(3), mode: .holdToTalk)
        rig.settle()
        #expect(rig.lastPhase == .listening)
    }

    @Test func lockedMacAtTheEndWarnsInsteadOfTyping() {
        let rig = TalkRig()
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        rig.block = .unlockMac
        rig.coordinator.end(rig.owner(), .unsafe("The Mac locked"))
        rig.settle()
        #expect(rig.keys.events == [.press("⌘D")])
        #expect(rig.statuses.last?.mayStillListen == true)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
        #expect(rig.audio.last == .discard)
    }

    @Test func walkAwayMidSentenceSilencesAndRestoresWithoutTheLink() {
        let rig = TalkRig()
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        // No end-of-stream, no stop: the Mac's watchdog or session end fires.
        rig.coordinator.end(rig.owner(), .unsafe("phone audio stopped arriving"))
        #expect(rig.audio.last == .discard)
        rig.settle()
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
        #expect(rig.keys.events == [.press("⌘D"), .press("⌘D")]) // same app and window: closed what it started
        // Next press works with no settings visit.
        rig.coordinator.begin(rig.owner(2), mode: .holdToTalk)
        rig.settle()
        #expect(rig.lastPhase == .listening)
        #expect(rig.backend.current == "BlackHole2ch_UID")
    }

    @Test func duplicateEndsCleanUpOnce() {
        let rig = TalkRig()
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        rig.coordinator.end(rig.owner(), .released)
        rig.coordinator.end(rig.owner(), .released)
        rig.coordinator.end(rig.owner(), .unsafe("watchdog"))
        rig.settle()
        #expect(rig.keys.events == [.press("⌘D"), .press("⌘D")])
        #expect(rig.statuses.filter { $0.phase == .ended }.count == 1)
    }

    @Test func delayedStopFromAnOldPressCannotEndTheNextOne() {
        let rig = TalkRig()
        rig.coordinator.begin(rig.owner(1), mode: .holdToTalk)
        rig.settle()
        rig.coordinator.end(rig.owner(1), .released)
        rig.settle()
        rig.coordinator.begin(rig.owner(2), mode: .holdToTalk)
        rig.settle()
        rig.coordinator.end(rig.owner(1), .released) // late duplicate
        rig.settle()
        #expect(rig.coordinator.activeOwner == rig.owner(2))
        #expect(rig.backend.current == "BlackHole2ch_UID")
    }

    @Test func aSecondPhoneWaitsItsTurn() {
        let rig = TalkRig()
        rig.coordinator.begin(rig.owner(1, peer: "phone-a"), mode: .holdToTalk)
        rig.settle()
        rig.coordinator.begin(rig.owner(1, peer: "phone-b"), mode: .holdToTalk)
        #expect(rig.statuses.last?.setup == .busy)
        #expect(rig.coordinator.activeOwner?.peerID == "phone-a")
        #expect(rig.keys.events == [.press("⌘D")])
    }

    @Test func noInputSwitchWhenTheModeIsOffOrTheAppPicksBlackHole() {
        // The owner already made the virtual microphone the Mac's input: nothing to switch.
        let off = TalkRig(current: "BlackHole2ch_UID")
        off.borrowOn = false
        off.coordinator.begin(off.owner(), mode: .holdToTalk)
        off.settle()
        #expect(off.backend.writes.isEmpty && off.lastPhase == .listening)
        let direct = TalkRig()
        direct.profile?.audioPath = .appSelectsLoopback
        direct.coordinator.begin(direct.owner(), mode: .holdToTalk)
        direct.settle()
        #expect(direct.backend.writes.isEmpty && direct.lastPhase == .listening)
    }

    @Test func legacyAudioOnlyPressBorrowsAndRestores() {
        let rig = TalkRig()
        rig.coordinator.begin(rig.owner(), mode: .handsFree, legacy: true)
        rig.settle()
        #expect(rig.backend.current == "BlackHole2ch_UID")
        #expect(rig.audio == [.hold, .flow])
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
        #expect(rig.keys.events.isEmpty)
    }

    @Test func profileTargetLabelsAreShortAndSafe() {
        #expect(TalkProfile(bundleID: "x", appName: "Claude", shortcut: .commandD, behavior: .toggle).targetLabel == "Claude · ⌘D")
        #expect(TalkProfile(bundleID: "x", appName: "Skydive", shortcut: nil, behavior: .audioOnly).targetLabel == "Skydive · audio only")
        #expect(TalkPresets.suggestion(bundleID: TalkPresets.chatGPTBundleID, appName: "ChatGPT")?.shortcut == .commandD)
        #expect(TalkPresets.suggestion(bundleID: "com.apple.Terminal", appName: "Terminal") == nil)
    }

    @Test func routeForFocusedTalkKeepsTheSelectedAgent() {
        let manual = AgentDescriptor(id: .manual, label: "Manual desktop", kind: .manual, location: .none, capabilities: [])
        #expect(MicRoutePolicy.route(selected: manual, peerKnowsAgents: true, suspended: false, focusedTalk: true) == .focusedApp)
        #expect(MicRoutePolicy.route(selected: manual, peerKnowsAgents: true, suspended: false) != .focusedApp)
        #expect(MicRoutePolicy.route(selected: manual, peerKnowsAgents: true, suspended: true, focusedTalk: true) != .focusedApp)
    }

    @Test func focusedTalkIsNegotiatedOnly() {
        let old = SkydiveHello(features: [.powerStatus, .micStream, .agents])
        #expect(!SkydiveFeatures.negotiate(local: .all, remote: old).contains(.focusedTalk))
        #expect(SkydiveFeatures.negotiate(local: .all, remote: SkydiveHello(features: .all)).contains(.focusedTalk))
        let begin = SkydiveControl.talkBegin(TalkBegin(generation: 5, mode: .holdToTalk))
        #expect(try! SkydiveControl.decode(begin.encoded()) == begin)
    }

    @Test func dictationRoundTripsAndAnOlderBeginMeansAudio() throws {
        let dictate = SkydiveControl.talkBegin(TalkBegin(generation: 6, mode: .holdToTalk, dictate: true))
        #expect(try SkydiveControl.decode(dictate.encoded()) == dictate)
        let text = SkydiveControl.dictation(generation: 6, text: "hello there")
        #expect(try SkydiveControl.decode(text.encoded()) == text)
        // A talkBegin without the field (sent by an earlier build) decodes as audio.
        let plain = try TalkBegin(generation: 7, mode: .holdToTalk).encodedJSON()
        let stripped = try JSONSerialization.jsonObject(with: plain) as! [String: Any]
        #expect(stripped["dictate"] == nil)
        let decoded = try JSONDecoder().decode(TalkBegin.self, from: plain)
        #expect(decoded.dictate == nil)
    }
}

private extension TalkBegin {
    func encodedJSON() throws -> Data { try JSONEncoder().encode(self) }
}

/// An app keeps the microphone its voice session opened with: one that started on
/// the Mac's own microphone hears the room faintly, never the phone.
@MainActor
struct AppInputCheckTests {
    @Test func theCheckNeedsARealReading() {
        let loop = "BlackHole2ch_UID"
        #expect(FocusedTalkCoordinator.inputCheck(devices: nil, loopbackUID: loop) == .unknown)
        #expect(FocusedTalkCoordinator.inputCheck(devices: [], loopbackUID: loop) == .unknown)
        #expect(FocusedTalkCoordinator.inputCheck(devices: [loop], loopbackUID: loop) == .hearsPhone)
        // A voice-processing aggregate resolved to its parts: the phone is among them.
        #expect(FocusedTalkCoordinator.inputCheck(devices: ["BuiltInSpeakerDevice", loop], loopbackUID: loop) == .hearsPhone)
        #expect(FocusedTalkCoordinator.inputCheck(devices: ["BuiltInMicrophoneDevice"], loopbackUID: loop) == .otherMicrophone)
    }

    @Test func anAppOnTheMacMicrophoneIsStoppedAndToldWhy() {
        let rig = TalkRig()
        rig.recording = ["BuiltInMicrophoneDevice"]
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        // Moonlid started it with the toggle, so it toggles it back, and gives the Mac's mic back.
        #expect(rig.keys.events == [.press("⌘D"), .press("⌘D")])
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
        #expect(rig.lastPhase == .ended)
        #expect(rig.statuses.last?.detail == FocusedTalkCoordinator.otherMicrophoneNote("Claude"))
        #expect(rig.audio.last == .discard)
        #expect(rig.logs.contains("focusedTalk: app input=otherMicrophone"))
        // Content-free: no device names in the log or on the phone.
        #expect(!rig.logs.joined().contains("BuiltIn"))
        let shown = rig.statuses.last?.detail ?? ""
        #expect(!shown.isEmpty && !shown.contains("BuiltIn"), "\(shown)")
    }

    @Test func anAppOnThePhoneKeepsTalking() {
        let rig = TalkRig()
        rig.recording = ["BlackHole2ch_UID"]
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.lastPhase == .listening)
        #expect(rig.keys.events == [.press("⌘D")])
        #expect(rig.logs.contains("focusedTalk: app input=phone"))
    }

    @Test func anUnreadableAppIsNeverStoppedOnAGuess() {
        let rig = TalkRig()
        rig.recording = nil
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.lastPhase == .listening)
        #expect(rig.logs.contains("focusedTalk: app input=unknown"))
    }

    @Test func aLateStartIsCheckedOnceMore() {
        let rig = TalkRig()
        rig.recording = nil
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        for _ in 0..<100 where rig.lastPhase != .listening { rig.delays.advance(0.05) }
        #expect(rig.lastPhase == .listening)
        // The first check finds nothing recording yet; then the app starts on the Mac's mic.
        rig.delays.advance(FocusedTalkCoordinator.inputChecks[0] + 0.01)
        #expect(rig.lastPhase == .listening)
        rig.recording = ["BuiltInMicrophoneDevice"]
        rig.settle()
        #expect(rig.lastPhase == .ended)
        #expect(rig.statuses.last?.detail == FocusedTalkCoordinator.otherMicrophoneNote("Claude"))
    }

    @Test func aListenerThatWasAlreadyOnIsLeftAloneButStillExplained() {
        let rig = TalkRig()
        rig.readable = true
        rig.appMic = .on
        rig.recording = ["BuiltInMicrophoneDevice"]
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
        #expect(rig.lastPhase == .ended)
        #expect(rig.statuses.last?.detail == FocusedTalkCoordinator.otherMicrophoneNote("Claude"))
    }

    @Test func aCheckNeverOutlivesItsPress() {
        let rig = TalkRig()
        rig.recording = nil
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        for _ in 0..<100 where rig.lastPhase != .listening { rig.delays.advance(0.05) }
        #expect(rig.lastPhase == .listening)
        rig.coordinator.end(rig.owner(), .released)
        rig.recording = ["BuiltInMicrophoneDevice"]
        rig.settle()
        #expect(!rig.logs.contains("focusedTalk: app input=otherMicrophone"))
        #expect(rig.statuses.last?.detail != FocusedTalkCoordinator.otherMicrophoneNote("Claude"))
    }
}
