import Foundation
import Testing
@testable import SkydiveCore

/// Skydive's microphone control as the coordinator sees it: a timeline of
/// what the control shows, and what each press does. Only the control the
/// panel shows can be pressed (as the real reader re-checks before pressing).
@MainActor
final class FakeSkydive: SkydiveMicProbing {
    var running = true
    var pid: Int32 = 900
    var launched = Date(timeIntervalSince1970: 1_000)
    /// What the control shows now.
    var state: SkydiveMicReading = .idle
    /// Read in order before `state`; each read that pops one makes it the new state.
    var timeline: [SkydiveMicReading] = []
    var presses: [SkydiveMicControl] = []
    var refuse = false
    var capture: AppMicState = .off
    var reads = 0
    var reveals = 0
    /// What the control shows once the panel was opened in the background (nil: no change).
    var afterReveal: SkydiveMicReading?
    /// What a press leads to (read after read). Default: start connects then goes live, cancel and mute go idle.
    var afterPress: (SkydiveMicControl) -> [SkydiveMicReading] = { control in
        switch control {
        case .start: [.connecting, .connecting, .live]
        case .cancel, .mute: [.idle]
        }
    }

    func target() -> SkydiveTarget? { running ? SkydiveTarget(pid: pid, launchedAt: launched) : nil }

    func read() -> SkydiveMicReading {
        guard running else { return .notRunning }
        reads += 1
        if !timeline.isEmpty { state = timeline.removeFirst() }
        return state
    }

    func press(_ control: SkydiveMicControl, in target: SkydiveTarget) -> Bool {
        guard running, target == self.target(), !refuse else { return false }
        let shows: SkydiveMicReading = switch control {
        case .start: .idle
        case .cancel: .connecting
        case .mute: .live
        }
        guard state == shows else { return false }
        presses.append(control)
        timeline = afterPress(control)
        return true
    }

    func capturing(_ target: SkydiveTarget) -> AppMicState { capture }

    func reveal(_ target: SkydiveTarget) {
        guard running, target == self.target() else { return }
        reveals += 1
        if let afterReveal { timeline = [state, afterReveal] }
    }
}

/// Skydive is the agent; the focused app is whatever it works in (Finder here), or its own panel.
@MainActor
final class SkydiveRig {
    let keys = FakeKeys()
    let delays = FakeDelays()
    let backend: FakeInputBackend
    let borrower: InputBorrower
    let skydive = FakeSkydive()
    var focus: FocusSnapshot? = FocusSnapshot(bundleID: "com.apple.finder", appName: "Finder", pid: 77, windowNumber: 3)
    var skydiveProfile = TalkProfile(bundleID: SkydiveApp.bundleID, appName: "Skydive", shortcut: .commandD, behavior: .toggle)
    var agentIsSkydive = true
    var block: TalkSetupStep?
    var mayAct = true
    var borrowOn = true
    var statuses: [TalkStatusMessage] = []
    var audio: [TalkAudioCommand] = []
    var holds: [SkydiveHold?] = []
    /// What each process records from (by pid), and which processes the input check asked about.
    var recording: [Int32: [String]] = [:]
    var inputReads: [FocusSnapshot] = []
    /// Seconds of speech still queued on the Mac when a release asks.
    var pendingAudio: TimeInterval = 0
    var coordinator: FocusedTalkCoordinator!

    init() {
        backend = FakeInputBackend(current: "BuiltInMicrophoneDevice", devices: [InputBorrowerTests.builtIn, InputBorrowerTests.blackHole])
        borrower = InputBorrower(journal: OwnedChangeJournal(fileURL: tempJournalURL()), backend: backend, scheduler: delays,
                                 bootSessionID: { "boot" })
        coordinator = FocusedTalkCoordinator(keys: keys, borrower: borrower, delays: delays, hooks: .init(
            focus: { [unowned self] in self.focus },
            profile: { [unowned self] snap in SkydiveApp.isSkydive(snap.bundleID) ? self.skydiveProfile : nil },
            precondition: { [unowned self] _, _ in self.block },
            borrowsInput: { [unowned self] _ in self.borrowOn },
            micState: { _, _ in .unreadable },
            loopbackUID: { "BlackHole2ch_UID" },
            status: { [unowned self] _, message in self.statuses.append(message) },
            audio: { [unowned self] command in self.audio.append(command) },
            skydive: skydive,
            agentProfile: { [unowned self] in self.agentIsSkydive ? self.skydiveProfile : nil },
            mayAct: { [unowned self] _ in self.mayAct },
            holdChanged: { [unowned self] hold in self.holds.append(hold) },
            appInputDevices: { [unowned self] snap in
                self.inputReads.append(snap)
                return self.recording[snap.pid]
            },
            pendingAudio: { [unowned self] in self.pendingAudio }))
        borrower.onOwnerOverride = { [unowned self] owner in self.coordinator.inputOverridden(owner) }
    }

    func owner(_ press: UInt32 = 1, peer: String = "phone-a") -> InputBorrower.Owner {
        .init(peerID: peer, connectionGeneration: 3, press: press)
    }

    func hold(_ press: UInt32 = 1) {
        coordinator.begin(owner(press), mode: .holdToTalk)
    }

    func release(_ press: UInt32 = 1) {
        coordinator.end(owner(press), .released)
    }

    /// Time passes (virtual seconds).
    func wait(_ seconds: TimeInterval) { delays.advance(seconds) }

    var input: String? { backend.current }
    var last: TalkStatusMessage? { statuses.last }
    /// Nothing but Skydive's own microphone control was ever pressed: no keys (⌘D, ⌃Space, Esc, Return).
    var onlyMicControl: Bool { keys.events.isEmpty }
}

@MainActor
struct SkydiveVoiceTests {
    // MARK: Hold and release

    @Test func holdStartsSkydiveOnceConnectsThenMutesAndRestores() {
        let rig = SkydiveRig()
        rig.hold()
        #expect(rig.skydive.presses == [.start])
        #expect(rig.input == "BlackHole2ch_UID")
        #expect(rig.statuses.contains { $0.phase == .preparing && $0.detail.contains("Connecting") })
        #expect(!rig.audio.contains(.flow)) // nothing reaches Skydive until it reports listening
        rig.wait(1)
        #expect(rig.last?.phase == .listening && rig.last?.verified == true)
        #expect(rig.audio == [.hold, .flow])
        rig.release()
        rig.wait(0.2)
        #expect(rig.input == "BlackHole2ch_UID") // the last audio plays out first
        rig.wait(2)
        #expect(rig.skydive.presses == [.start, .mute])
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.last?.phase == .ended && rig.last?.verified == true && rig.last?.mayStillListen == false)
        #expect(rig.onlyMicControl)
        #expect(rig.coordinator.hold == nil)
    }

    /// The owner's case: Claude is in front with no Talk setup of its own, and
    /// Skydive's is set up. The hold is Skydive's: its microphone control, the
    /// phone's input, and never "Claude · audio only".
    @Test func claudeInFrontStillTalksToSkydive() {
        let rig = SkydiveRig()
        rig.focus = FocusSnapshot(bundleID: TalkPresets.claudeBundleID, appName: "Claude", pid: 77, windowNumber: 3)
        rig.hold()
        #expect(rig.skydive.presses == [.start])
        #expect(rig.input == "BlackHole2ch_UID")
        rig.wait(1)
        #expect(rig.last?.phase == .listening && rig.last?.target == "Skydive · ⌘D")
        #expect(!rig.statuses.contains { ($0.target ?? "").contains("Claude") })
        #expect(rig.onlyMicControl)
        rig.release()
        rig.wait(2)
        #expect(rig.skydive.presses == [.start, .mute])
        #expect(rig.input == "BuiltInMicrophoneDevice")
    }

    /// Skydive's route reads no app's recording device: macOS never says which one Skydive
    /// uses, and the app in front (Claude here) has nothing to do with the hold.
    @Test func skydivesRouteReadsNoRecordingDevice() {
        let rig = SkydiveRig()
        rig.focus = FocusSnapshot(bundleID: TalkPresets.claudeBundleID, appName: "Claude", pid: 77, windowNumber: 3)
        rig.recording = [77: ["BuiltInMicrophoneDevice"], rig.skydive.pid: ["BuiltInMicrophoneDevice"]]
        rig.hold()
        rig.wait(1)
        rig.wait(2)
        #expect(rig.inputReads.isEmpty)
        #expect(rig.coordinator.phase == .listening)
    }

    @Test func fastPressReleaseCancelsThePendingConnection() {
        let rig = SkydiveRig()
        rig.skydive.afterPress = { $0 == .start ? [.connecting, .connecting, .connecting, .connecting, .connecting] : [.idle] }
        rig.hold()
        rig.release()
        rig.wait(0.3)
        #expect(rig.skydive.presses == [.start, .cancel])
        // A cancelled connection may still go live: a longer run of "off" before the mic comes back.
        rig.wait(0.5)
        #expect(rig.input == "BlackHole2ch_UID")
        rig.wait(2)
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(!rig.audio.contains(.flow))
        #expect(rig.onlyMicControl)
    }

    @Test func cancelCrossingALateListeningEventMutesOnce() {
        let rig = SkydiveRig()
        rig.skydive.afterPress = { control in
            switch control {
            case .start: [.connecting, .connecting, .connecting, .connecting]
            // The cancel crosses the connection going live.
            case .cancel: [.connecting, .live, .live]
            case .mute: [.idle]
            }
        }
        rig.hold()
        rig.release()
        rig.wait(4)
        #expect(rig.skydive.presses == [.start, .cancel, .mute])
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.coordinator.hold == nil)
    }

    @Test func aSecondLateActivationIsNeverChasedAndTheInputIsHeld() {
        let rig = SkydiveRig()
        rig.skydive.afterPress = { control in
            switch control {
            case .start: [.connecting, .live]
            case .mute: [.idle, .idle, .live, .live, .live, .live]  // goes live again by itself
            case .cancel: [.idle]
            }
        }
        rig.hold()
        rig.wait(1)
        rig.release()
        rig.wait(6)
        #expect(rig.skydive.presses == [.start, .mute]) // no blind second mute, never a start
        #expect(rig.input == "BlackHole2ch_UID")         // the room isn't exposed
        #expect(rig.coordinator.hold?.inputHeld == true)
        #expect(rig.last?.held == true && rig.last?.mayStillListen == true)
        #expect(rig.last?.detail.hasPrefix("Phone muted · Check Skydive") == true)
    }

    // MARK: Recovery

    @Test func retryWhileAlreadyMutedPressesNothingThenRestores() {
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.skydive.refuse = true // the mute doesn't take
        rig.release()
        rig.wait(6)
        #expect(rig.coordinator.hold != nil && rig.input == "BlackHole2ch_UID")
        // The owner muted Skydive in its panel; Retry finds it already off.
        rig.skydive.refuse = false
        rig.skydive.state = .idle
        let pressesBefore = rig.skydive.presses
        #expect(rig.coordinator.retrySkydiveMute(by: nil) == .checking)
        rig.wait(1)
        #expect(rig.skydive.presses == pressesBefore)
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.coordinator.hold == nil && rig.holds.last == .some(nil))
    }

    @Test func retryMutePressesOnceAndRestores() {
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.mayAct = false // locked at release: nothing may be pressed
        rig.release()
        rig.wait(6)
        #expect(rig.skydive.presses == [.start])
        #expect(rig.coordinator.hold?.inputHeld == true)
        // Passive rechecks while held never press.
        rig.wait(10)
        #expect(rig.skydive.presses == [.start])
        rig.mayAct = true // unlocked: the owner retries
        #expect(rig.coordinator.retrySkydiveMute(by: nil) == .pressed(.mute))
        rig.wait(1)
        #expect(rig.skydive.presses == [.start, .mute])
        #expect(rig.input == "BuiltInMicrophoneDevice")
    }

    @Test func retryDuringTheReleasesOwnCheckPressesNothingMore() {
        let rig = SkydiveRig()
        rig.skydive.afterPress = { $0 == .start ? [.connecting, .live] : [.live, .live, .live, .idle] }
        rig.hold()
        rig.wait(1)
        rig.release()
        rig.wait(0.3) // mute pressed, still showing live
        #expect(rig.coordinator.retrySkydiveMute(by: nil) == .pressed(.mute))
        #expect(rig.coordinator.retrySkydiveMute(by: nil) == .pressed(.mute))
        rig.wait(3)
        #expect(rig.skydive.presses == [.start, .mute])
        #expect(rig.input == "BuiltInMicrophoneDevice")
    }

    @Test func quitPressesAtMostOnceAndOnlyAnOffControl() {
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.skydive.refuse = true
        rig.release()
        rig.wait(6)
        #expect(!rig.coordinator.heldSkydiveConfirmedOff())
        rig.skydive.refuse = false
        rig.skydive.afterPress = { _ in [.live] } // the press doesn't take
        rig.coordinator.prepareForQuit()
        rig.coordinator.prepareForQuit()
        #expect(rig.skydive.presses == [.start, .mute])
        #expect(!rig.coordinator.heldSkydiveConfirmedOff())
        rig.skydive.state = .idle
        rig.skydive.timeline = []
        #expect(rig.coordinator.heldSkydiveConfirmedOff())
    }

    @Test func restoreNowPutsTheMicBackWithAWarning() {
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.skydive.refuse = true
        rig.release()
        rig.wait(6)
        #expect(rig.coordinator.restoreHeldInput())
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.last?.mayStillListen == true && rig.last?.detail.contains("hear the room") == true)
        #expect(rig.coordinator.hold == nil)
    }

    @Test func holdFinishesWhenSkydiveQuits() {
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.skydive.refuse = true
        rig.release()
        rig.wait(6)
        rig.skydive.running = false
        rig.wait(3)
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.coordinator.hold == nil)
    }

    @Test func manualInputChangeWinsOverAHold() {
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.skydive.refuse = true
        rig.release()
        rig.wait(6)
        #expect(rig.coordinator.hold != nil)
        rig.backend.ownerPicks("BuiltInMicrophoneDevice2")
        #expect(rig.coordinator.hold == nil)
        #expect(rig.input == "BuiltInMicrophoneDevice2") // never overwritten
        rig.skydive.running = false
        rig.wait(5)
        #expect(rig.input == "BuiltInMicrophoneDevice2")
        #expect(rig.last?.detail.contains("chose another microphone") == true)
    }

    @Test func noListenerStartedMeansNoDelay() {
        // Skydive was already listening: Moonlid leaves it on and gives the mic straight back (its earlier state).
        let rig = SkydiveRig()
        rig.skydive.state = .live
        rig.hold()
        #expect(rig.last?.phase == .listening && rig.last?.verified == true)
        rig.release()
        rig.wait(0.3)
        #expect(rig.skydive.presses.isEmpty)
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.last?.detail.contains("already listening") == true && rig.last?.mayStillListen == true)
    }

    @Test func independentRoutingIsNotHeld() {
        // Skydive set to BlackHole in its own settings: the Mac's input never moves, so nothing to hold.
        let rig = SkydiveRig()
        rig.skydiveProfile.audioPath = .appSelectsLoopback
        rig.hold()
        rig.wait(1)
        rig.skydive.refuse = true
        rig.release()
        rig.wait(6)
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.coordinator.hold == nil)
        #expect(rig.last?.held == nil && rig.last?.mayStillListen == true)
    }

    // MARK: Changed or localized UI

    @Test func unreadableControlOutsideItsPanelPressesNothing() {
        for why in [SkydiveMicUnknown.unsupportedLanguage, .ambiguous, .timedOut, .noAccessibility] {
            let rig = SkydiveRig()
            rig.skydive.state = .unknown(why)
            rig.hold()
            #expect(rig.last?.phase == .blocked)
            #expect(rig.skydive.presses.isEmpty && rig.keys.events.isEmpty)
            #expect(rig.skydive.reveals == 0) // opening the panel can't fix these
            #expect(rig.input == "BuiltInMicrophoneDevice")
        }
    }

    @Test func aHiddenPanelIsOpenedInTheBackgroundThenSkydiveStarts() {
        for why in [SkydiveMicUnknown.noPanel, .noControl] {
            let rig = SkydiveRig() // Finder in front: you're away from the Mac
            rig.skydive.state = .unknown(why)
            rig.skydive.afterReveal = .idle
            rig.hold()
            #expect(rig.skydive.reveals == 1)
            #expect(rig.skydive.presses.isEmpty) // nothing pressed until the control can be read
            rig.wait(1.5)
            #expect(rig.skydive.presses == [.start])
            #expect(rig.last?.phase == .listening && rig.last?.verified == true)
            #expect(rig.keys.events.isEmpty)
            rig.release()
            rig.wait(3)
            #expect(rig.skydive.presses == [.start, .mute])
            #expect(rig.input == "BuiltInMicrophoneDevice")
        }
    }

    @Test func aPanelThatStaysHiddenIsRefusedOnceAndPressesNothing() {
        let rig = SkydiveRig()
        rig.skydive.state = .unknown(.noPanel)
        rig.hold()
        rig.wait(3)
        #expect(rig.skydive.reveals == 1) // opened once, never again for this press
        #expect(rig.last?.phase == .blocked && rig.last?.setup == .focusApp)
        #expect(rig.last?.detail.contains("Bring Skydive's panel to the front") == true)
        #expect(rig.skydive.presses.isEmpty && rig.keys.events.isEmpty)
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.audio.last == .discard)
    }

    @Test func unreadableControlInTheTestedPanelFallsBackToTheTestedShortcutOnly() {
        let rig = SkydiveRig()
        rig.skydive.state = .unknown(.noControl)
        rig.skydiveProfile.pairTested = true
        rig.skydiveProfile.testedWindowKind = .panel
        rig.focus = FocusSnapshot(bundleID: SkydiveApp.bundleID, appName: "Skydive", pid: 900, windowNumber: 9, windowKind: .panel)
        rig.hold()
        rig.wait(1)
        #expect(rig.keys.events == [.press("⌘D")])
        #expect(rig.skydive.presses.isEmpty) // exactly one start method
        rig.release()
        rig.wait(1)
        #expect(rig.keys.events == [.press("⌘D"), .press("⌘D")])
    }

    @Test func untestedShortcutFallbackIsAudioOnly() {
        let rig = SkydiveRig()
        rig.skydive.state = .unknown(.noControl)
        rig.focus = FocusSnapshot(bundleID: SkydiveApp.bundleID, appName: "Skydive", pid: 900, windowNumber: 9, windowKind: .panel)
        rig.hold()
        rig.wait(1)
        #expect(rig.keys.events.isEmpty && rig.skydive.presses.isEmpty)
        #expect(rig.statuses.contains { $0.phase == .preparing && $0.detail.contains("No keys") })
        #expect(rig.last?.phase == .listening && rig.last?.verified == false)
    }

    // MARK: Ownership across presses

    @Test func twoRapidHoldsStartOnceAndNeverReactivate() {
        let rig = SkydiveRig()
        rig.hold(1)
        rig.wait(1)
        rig.release(1)
        rig.wait(0.1) // still draining
        rig.hold(2)
        rig.wait(0.5)
        #expect(rig.skydive.presses == [.start]) // no mute in between, no second start
        #expect(rig.last?.phase == .listening && rig.last?.generation == 2)
        rig.release(2)
        rig.wait(2)
        #expect(rig.skydive.presses == [.start, .mute])
        #expect(rig.input == "BuiltInMicrophoneDevice")
    }

    @Test func aHoldDuringTheLastReleasesCheckWaitsForItAndStaleChecksDontTouchIt() {
        let rig = SkydiveRig()
        rig.hold(1)
        rig.wait(1)
        rig.release(1)
        rig.wait(0.3) // mute pressed, check running
        #expect(rig.coordinator.verifyingSkydive)
        rig.hold(2)
        #expect(rig.skydive.presses == [.start, .mute]) // waits, no blind start
        rig.wait(1)
        // The old check confirmed off without restoring under the new press, then the new press started once.
        #expect(rig.skydive.presses == [.start, .mute, .start])
        #expect(rig.input == "BlackHole2ch_UID")
        rig.wait(1)
        #expect(rig.last?.phase == .listening && rig.last?.generation == 2)
        #expect(!rig.statuses.contains { $0.generation == 2 && $0.phase == .ended })
        rig.release(2)
        rig.wait(2)
        #expect(rig.skydive.presses == [.start, .mute, .start, .mute])
        #expect(rig.input == "BuiltInMicrophoneDevice")
    }

    @Test func droppedStopIsContinuedByTheNextPress() {
        let rig = SkydiveRig()
        rig.hold(1)
        rig.wait(1)
        // The stop for press 1 never arrived; the phone holds again.
        rig.hold(2)
        rig.wait(0.5)
        #expect(rig.skydive.presses == [.start])
        #expect(rig.last?.phase == .listening && rig.last?.generation == 2)
    }

    @Test func disconnectDuringStartCleansUpWithoutThePhone() {
        let rig = SkydiveRig()
        rig.skydive.afterPress = { $0 == .start ? [.connecting, .connecting, .connecting, .connecting] : [.idle] }
        rig.hold()
        // What the Mac does on a lost connection: no stop from the phone.
        rig.coordinator.end(rig.owner(), .unsafe("Connection lost"))
        rig.wait(3)
        #expect(rig.skydive.presses == [.start, .cancel])
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.audio.last == .discard)
    }

    @Test func watchdogEndMutesAndRestores() {
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.coordinator.end(rig.owner(), .unsafe("The phone's audio stopped arriving"))
        rig.wait(2)
        #expect(rig.skydive.presses == [.start, .mute])
        #expect(rig.input == "BuiltInMicrophoneDevice")
    }

    @Test func revokedControlStopsPressingButNeverExposesTheRoom() {
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.mayAct = false // Control turned off for this phone on the Mac
        rig.coordinator.end(rig.owner(), .unsafe("Control was turned off"))
        rig.wait(6)
        #expect(rig.skydive.presses == [.start])
        #expect(rig.input == "BlackHole2ch_UID")
        #expect(rig.coordinator.heldStatus(for: "phone-a")?.held == true)
        #expect(rig.coordinator.heldStatus(for: "phone-b") == nil)
    }

    @Test func theMacsOwnRetryWorksAfterThePhonesControlWasWithdrawn() {
        let rig = SkydiveRig()
        var withdrawn: Set<String> = []
        rig.coordinator = FocusedTalkCoordinator(keys: rig.keys, borrower: rig.borrower, delays: rig.delays, hooks: .init(
            focus: { [unowned rig] in rig.focus }, profile: { _ in nil }, precondition: { _, _ in nil },
            borrowsInput: { _ in true }, micState: { _, _ in .unreadable }, loopbackUID: { "BlackHole2ch_UID" },
            status: { [unowned rig] _, m in rig.statuses.append(m) }, audio: { _ in }, skydive: rig.skydive,
            agentProfile: { [unowned rig] in rig.skydiveProfile },
            mayAct: { owner in owner.map { !withdrawn.contains($0.peerID) } ?? true }))
        rig.hold()
        rig.wait(1)
        withdrawn.insert("phone-a")
        rig.coordinator.end(rig.owner(), .unsafe("Control was turned off"))
        rig.wait(6)
        #expect(rig.skydive.presses == [.start])
        #expect(rig.coordinator.hold != nil)
        // The phone can't make Moonlid press anymore; the owner at the Mac can.
        if case .refused = rig.coordinator.retrySkydiveMute(by: rig.owner(0)) {} else { Issue.record("phone retry should be refused") }
        #expect(rig.coordinator.retrySkydiveMute(by: nil) == .pressed(.mute))
        rig.wait(1)
        #expect(rig.input == "BuiltInMicrophoneDevice")
    }

    @Test func nothingStartsOnReconnectOrWhileHeld() {
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.skydive.refuse = true
        rig.release()
        rig.wait(6)
        let presses = rig.skydive.presses
        // A reconnect only re-sends the held line; time passes; no press, no start.
        _ = rig.coordinator.heldStatus(for: "phone-a")
        rig.wait(30)
        #expect(rig.skydive.presses == presses)
        #expect(rig.input == "BlackHole2ch_UID")
    }

    @Test func aRunningTaskSurvivesRelease() {
        // The task is Skydive's business: release only ever touches the microphone control.
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.release()
        rig.wait(2)
        #expect(Set(rig.skydive.presses).isSubset(of: [.start, .mute, .cancel]))
        #expect(rig.skydive.presses.filter { $0 == .start }.count == 1)
        #expect(rig.keys.events.isEmpty)
    }

    @Test func skydiveRelaunchIsANewTarget() {
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        rig.skydive.refuse = true
        rig.release()
        rig.wait(0.3)
        rig.skydive.launched = Date(timeIntervalSince1970: 2_000) // relaunched: the old listener is gone
        rig.skydive.refuse = false
        rig.wait(3)
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.skydive.presses == [.start]) // nothing pressed in the new process
    }

    @Test func claudeKeepsItsOwnDictationWhileSkydiveIsTheAgent() {
        let rig = SkydiveRig()
        rig.focus = FocusSnapshot(bundleID: TalkPresets.claudeBundleID, appName: "Claude", pid: 42, windowNumber: 7)
        let claude = TalkProfile(bundleID: TalkPresets.claudeBundleID, appName: "Claude", shortcut: .commandD,
                                 behavior: .toggle, pairTested: true)
        let skydive = rig.skydiveProfile
        rig.coordinator = FocusedTalkCoordinator(keys: rig.keys, borrower: rig.borrower, delays: rig.delays, hooks: .init(
            focus: { [unowned rig] in rig.focus },
            profile: { snap in snap.bundleID == claude.bundleID ? claude : nil },
            precondition: { _, _ in nil }, borrowsInput: { _ in true }, micState: { _, _ in .unreadable },
            loopbackUID: { "BlackHole2ch_UID" }, status: { [unowned rig] _, m in rig.statuses.append(m) },
            audio: { _ in }, skydive: rig.skydive, agentProfile: { skydive }))
        rig.hold()
        rig.wait(1)
        #expect(rig.keys.events == [.press("⌘D")])
        #expect(rig.skydive.presses.isEmpty)
    }

    // MARK: Pieces

    @Test func labelsAreExactEnglishHints() {
        #expect(SkydiveMicLabels.control(forLabel: "Mute microphone") == .mute)
        #expect(SkydiveMicLabels.control(forLabel: "  speak to Skydive ") == .start)
        #expect(SkydiveMicLabels.control(forLabel: "Unmute microphone") == .start)
        #expect(SkydiveMicLabels.control(forLabel: "Cancel voice connection") == .cancel)
        #expect(SkydiveMicLabels.control(forLabel: "Couper le micro") == nil)
        #expect(SkydiveMicLabels.control(forLabel: "Stop") == nil)
        #expect(SkydiveMicLabels.control(forLabel: "Mute microphone and stop task") == nil)
        #expect(SkydiveMicLabels.reading(for: []) == .unknown(.noControl))
        #expect(SkydiveMicLabels.reading(for: [.cancel, .mute]) == .unknown(.ambiguous))
        #expect(SkydiveMicLabels.reading(for: [.start, .mute]) == .live)
        #expect(SkydiveMicLabels.supports(appLocalization: nil))
        #expect(SkydiveMicLabels.supports(appLocalization: "en-GB"))
        #expect(!SkydiveMicLabels.supports(appLocalization: "fr"))
        #expect(SkydiveMicReading.idle.offControl == nil && SkydiveMicReading.live.offControl == .mute)
        #expect(SkydiveApp.isSkydive("com.openai.codex") && !SkydiveApp.isSkydive("com.anthropic.claudefordesktop"))
    }

    @Test func verifierNeedsAStableRun() {
        var verifier = SkydiveOffVerifier(required: 4)
        for reading in [SkydiveMicReading.idle, .idle, .live, .idle, .idle, .idle] {
            #expect(verifier.add(reading) == .waiting)
        }
        #expect(verifier.add(.idle) == .confirmedOff)
        var quits = SkydiveOffVerifier(required: 12)
        #expect(quits.add(.notRunning) == .confirmedOff)
        var never = SkydiveOffVerifier(required: 4, limit: 6)
        for _ in 0..<5 { #expect(never.add(.unknown(.timedOut)) == .waiting) }
        #expect(never.add(.live) == .failed)
    }

    @Test func pathLineTellsSilenceFromAStall() {
        #expect(MicPathLine.stage(phoneLive: true, phoneLevel: 0.3, macArriving: false, macLevel: 0) == .stalled)
        #expect(MicPathLine.stage(phoneLive: true, phoneLevel: 0, macArriving: true, macLevel: 0) == .silent)
        #expect(MicPathLine.stage(phoneLive: true, phoneLevel: 0.3, macArriving: true, macLevel: 0.2) == .flowing)
        #expect(MicPathLine.stage(phoneLive: true, phoneLevel: 0.3, macArriving: nil, macLevel: 0.2) == .flowing)
        #expect(MicPathLine.describe(phoneLive: false, phoneLevel: 0, macArriving: true, macLevel: 0, listener: nil) == nil)
        #expect(MicPathLine.describe(phoneLive: true, phoneLevel: 0.3, macArriving: true, macLevel: 0.2,
                                     listener: ("Skydive", true)) == "iPhone mic on · reaching the Mac · Skydive listening")
        #expect(MicPathLine.describe(phoneLive: true, phoneLevel: 0, macArriving: true, macLevel: 0,
                                     listener: ("Skydive", false)) == "iPhone mic on · reaching the Mac · quiet · Skydive not confirmed")
        #expect(MicPathLine.describe(phoneLive: true, phoneLevel: 0, macArriving: nil, macLevel: 0, listener: nil) == "iPhone mic on")
    }

    @Test func recoveryIsGatedForOlderPhones() throws {
        let old = SkydiveHello(features: [.powerStatus, .availabilityControl, .micStream, .agents, .focusedTalk])
        #expect(!SkydiveFeatures.negotiate(local: .all, remote: old).contains(.listenerRecovery))
        #expect(SkydiveFeatures.negotiate(local: .all, remote: SkydiveHello(features: .all)).contains(.listenerRecovery))
        // A status without the new field (an older Mac) still decodes; the field is optional both ways.
        var held = TalkStatusMessage(generation: 4, phase: .ended, target: nil, detail: "x", mayStillListen: true)
        held.held = true
        let data = try JSONEncoder().encode(held)
        let decoded = try JSONDecoder().decode(TalkStatusMessage.self, from: data)
        #expect(decoded.held == true)
        let older = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var stripped = older
        stripped.removeValue(forKey: "held")
        let plain = try JSONDecoder().decode(TalkStatusMessage.self, from: JSONSerialization.data(withJSONObject: stripped))
        #expect(plain.held == nil)
        let request = SkydiveControl.listenerRecovery(.retryMute(requestID: UUID()))
        let wrapped = try #require(SkydiveEnvelope.wrap(request))
        #expect(SkydiveEnvelope.unwrap(wrapped) == request)
    }

    // MARK: The end of a press, and a late talkBegin

    @Test func releaseWaitsForQueuedSpeechBeforeMuting() {
        #expect(FocusedTalkCoordinator.releaseDrain(pending: 0) == FocusedTalkCoordinator.releaseDrain)
        #expect(abs(FocusedTalkCoordinator.releaseDrain(pending: 1.2) - 1.3) < 1e-9)
        #expect(FocusedTalkCoordinator.releaseDrain(pending: 9) == FocusedTalkCoordinator.maxReleaseDrain)
        let rig = SkydiveRig()
        rig.hold()
        rig.wait(1)
        #expect(rig.last?.phase == .listening)
        // The press runs 1.2 s behind (audio held while Skydive connected): all of it plays first.
        rig.pendingAudio = 1.2
        rig.release()
        rig.wait(1.0)
        #expect(rig.skydive.presses == [.start])
        #expect(!rig.audio.contains(.discard))
        #expect(rig.input == "BlackHole2ch_UID")
        rig.wait(3)
        #expect(rig.skydive.presses == [.start, .mute])
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.last?.phase == .ended)
    }

    @Test func aLateTalkBeginTurnsTheAudioOnlyPressIntoASkydivePress() {
        let rig = SkydiveRig()
        // No talkBegin within the Mac's wait: the press started audio-only.
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk, legacy: true)
        rig.wait(0.1)
        #expect(rig.audio == [.hold, .flow])
        #expect(rig.skydive.presses.isEmpty)
        #expect(rig.input == "BlackHole2ch_UID")
        // Then the phone's talkBegin lands: Skydive is started, not ignored as a duplicate.
        rig.hold()
        #expect(rig.skydive.presses == [.start])
        #expect(rig.audio == [.hold, .flow, .hold])
        rig.wait(1)
        #expect(rig.last?.phase == .listening && rig.last?.verified == true)
        #expect(rig.audio == [.hold, .flow, .hold, .flow])
        // A repeated talkBegin is still a duplicate.
        rig.hold()
        #expect(rig.skydive.presses == [.start])
        rig.release()
        rig.wait(3)
        #expect(rig.skydive.presses == [.start, .mute])
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.onlyMicControl)
    }

    @Test func aLateTalkBeginWhileTheInputIsStillSwitchingStartsSkydiveOnce() {
        let rig = SkydiveRig()
        rig.backend.delayWrites = true
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk, legacy: true)
        rig.hold()
        #expect(rig.skydive.presses.isEmpty) // the switch hasn't landed yet
        rig.backend.land()
        #expect(rig.skydive.presses == [.start])
        rig.wait(1.5)
        #expect(rig.skydive.presses == [.start])
        #expect(rig.last?.phase == .listening)
    }

    @Test func aLateDictateBeginGivesTheInputBackWithoutEndingThePhonesPress() {
        let rig = SkydiveRig()
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk, legacy: true)
        rig.wait(0.1)
        #expect(rig.input == "BlackHole2ch_UID")
        let statuses = rig.statuses.count
        rig.coordinator.withdrawLegacy(rig.owner())
        #expect(rig.coordinator.activeOwner == nil)
        #expect(rig.input == "BuiltInMicrophoneDevice")
        #expect(rig.audio.last == .discard)
        #expect(rig.statuses.count == statuses) // no "ended": the phone keeps its microphone for Dictate
        #expect(rig.skydive.presses.isEmpty)
        // Only a press that started audio-only is withdrawn.
        rig.hold()
        rig.wait(1)
        rig.coordinator.withdrawLegacy(rig.owner())
        #expect(rig.coordinator.activeOwner != nil)
    }
}
