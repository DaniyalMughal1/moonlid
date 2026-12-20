import Foundation
import Testing
@testable import SkydiveCore

/// A host like the Mac's SkydiveHost: per-phone facts, nil when the phone's session is gone.
final class FakeTalkHost {
    var phones: [String: TalkPreconditionFacts] = [:]
    func facts(_ peerID: String) -> TalkPreconditionFacts? { phones[peerID] }
    /// The shape of the Mac's own check: nil when ready.
    func check(peerID: String, needsKeys: Bool) -> TalkSetupStep? {
        TalkPrecondition.firstMissing(facts(peerID), needsKeys: needsKeys)
    }

    static let ready = TalkPreconditionFacts(negotiated: true, macLocked: false, loopbackPresent: true, loopbackProven: true,
                                             liveSpeechAllowed: true, controlAllowed: true, accessibilityTrusted: true)
}

struct TalkPreconditionTests {
    @Test func aReadyPhoneGetsNil() {
        #expect(TalkPrecondition.firstMissing(FakeTalkHost.ready, needsKeys: true) == nil)
        #expect(TalkPrecondition.firstMissing(FakeTalkHost.ready, needsKeys: false) == nil)
    }

    @Test func eachGapKeepsItsOwnStep() {
        func step(_ change: (inout TalkPreconditionFacts) -> Void, keys: Bool = true) -> TalkSetupStep? {
            var facts = FakeTalkHost.ready
            change(&facts)
            return TalkPrecondition.firstMissing(facts, needsKeys: keys)
        }
        #expect(step { $0.negotiated = false } == .unsupported)
        #expect(step { $0.macLocked = true } == .unlockMac)
        #expect(step { $0.loopbackPresent = false } == .loopbackMissing)
        #expect(step { $0.loopbackProven = false } == .proveLoopback)
        #expect(step { $0.liveSpeechAllowed = false } == .allowMicOnMac)
        #expect(step { $0.controlAllowed = false } == .allowControl)
        #expect(step { $0.accessibilityTrusted = false } == .grantAccessibility)
        // Audio only never needs Control or Accessibility.
        #expect(step({ $0.controlAllowed = false; $0.accessibilityTrusted = false }, keys: false) == nil)
        // The first missing step only, in order.
        #expect(step { $0.liveSpeechAllowed = false; $0.controlAllowed = false } == .allowMicOnMac)
    }

    @Test func onlyAMissingNegotiationSuggestsAnUpdate() {
        var everythingElseMissing = TalkPreconditionFacts(negotiated: true, macLocked: true, loopbackPresent: false,
                                                          loopbackProven: false, liveSpeechAllowed: false,
                                                          controlAllowed: false, accessibilityTrusted: false)
        #expect(TalkPrecondition.firstMissing(everythingElseMissing, needsKeys: true) != .unsupported)
        everythingElseMissing.negotiated = false
        #expect(TalkPrecondition.firstMissing(everythingElseMissing, needsKeys: true) == .unsupported)
        #expect(TalkPrecondition.firstMissing(nil, needsKeys: false) == .reconnect)
    }

    @Test func theHostHookPassesReadyThroughAsNil() {
        let host = FakeTalkHost()
        host.phones["phone-a"] = FakeTalkHost.ready
        let hook = TalkPrecondition.hook(host) { host, peerID in host.facts(peerID) }
        #expect(hook("phone-a", true) == nil)
        #expect(hook("phone-a", false) == nil)
        host.phones["phone-a"]?.controlAllowed = false
        #expect(hook("phone-a", true) == .allowControl)
        #expect(hook("phone-a", false) == nil)
        // A phone the Mac no longer has fails safe, without suggesting an update.
        #expect(hook("phone-b", false) == .reconnect)
    }

    @Test func aHostThatIsGoneFailsSafe() {
        var host: FakeTalkHost? = FakeTalkHost()
        host?.phones["phone-a"] = FakeTalkHost.ready
        let hook = TalkPrecondition.hook(host!) { host, peerID in host.facts(peerID) }
        host = nil
        #expect(hook("phone-a", false) == .reconnect)
        #expect(hook("phone-a", true) == .reconnect)
    }

    /// The shipped bug, kept as a check: optional chaining flattens the host's
    /// `TalkSetupStep?`, so `?? .unsupported` also replaces nil (ready).
    @Test func theOldOptionalChainingTurnedReadyIntoUnsupported() {
        let host: FakeTalkHost? = FakeTalkHost()
        host?.phones["phone-a"] = FakeTalkHost.ready
        // Exactly the old closure in SkydiveHost.talkHooks().
        let old: (String, Bool) -> TalkSetupStep? = { [weak host] peerID, needsKeys in
            host?.check(peerID: peerID, needsKeys: needsKeys) ?? .unsupported
        }
        #expect(old("phone-a", true) == .unsupported)
        #expect(TalkPrecondition.hook(host!) { $0.facts($1) }("phone-a", true) == nil)
    }
}

@MainActor
struct TalkPreconditionCoordinatorTests {
    private func rig(_ host: FakeTalkHost) -> TalkRig {
        TalkRig(precondition: TalkPrecondition.hook(host) { host, peerID in host.facts(peerID) })
    }

    /// End to end through the real adapter: a ready phone presses ⌘D once,
    /// switches the input, listens, and on release toggles back and restores.
    @Test func aReadyPhoneTalksThroughTheRealHook() {
        let host = FakeTalkHost()
        host.phones["phone-a"] = FakeTalkHost.ready
        let rig = rig(host)
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.statuses.allSatisfy { $0.setup != .unsupported })
        #expect(rig.lastPhase == .listening)
        #expect(rig.keys.events == [.press("⌘D")])
        #expect(rig.backend.current == "BlackHole2ch_UID")
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events == [.press("⌘D"), .press("⌘D")])
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
        #expect(rig.lastPhase == .ended && rig.statuses.last?.mayStillListen == false)
    }

    @Test func missingControlKeepsItsReasonAndPressesNothing() {
        let host = FakeTalkHost()
        var facts = FakeTalkHost.ready
        facts.controlAllowed = false
        host.phones["phone-a"] = facts
        let rig = rig(host)
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.lastPhase == .blocked && rig.statuses.last?.setup == .allowControl)
        #expect(rig.keys.events.isEmpty && rig.backend.writes.isEmpty)
    }

    @Test func aPhoneTheMacNoLongerHasIsRefusedSafely() {
        let rig = rig(FakeTalkHost())
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.statuses.last?.setup == .reconnect)
        #expect(rig.keys.events.isEmpty && rig.backend.writes.isEmpty)
    }

    /// Control lost mid-press: the release can't press the toggle back, so it
    /// says the app may still be listening instead of pretending it stopped.
    @Test func controlLostBeforeReleaseNeverTogglesBlindly() {
        let host = FakeTalkHost()
        host.phones["phone-a"] = FakeTalkHost.ready
        let rig = rig(host)
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        host.phones["phone-a"]?.controlAllowed = false
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events == [.press("⌘D")])
        #expect(rig.statuses.last?.mayStillListen == true)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
    }
}

@MainActor
struct TalkRouteTests {
    /// Switch off and the Mac's input is its own microphone: the app would hear
    /// the room. Nothing is pressed or switched; the phone gets the one step.
    @Test func switchOffWithTheRoomMicIsBlockedBeforeAnyKey() {
        let rig = TalkRig()
        rig.borrowOn = false
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.lastPhase == .blocked && rig.statuses.last?.setup == .switchInput)
        #expect(rig.keys.events.isEmpty && rig.backend.writes.isEmpty)
        #expect(rig.audio.last == .discard)
    }

    @Test func switchOffForAnAppWithoutAProfileIsBlockedToo() {
        let rig = TalkRig()
        rig.borrowOn = false
        rig.profile = nil
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.statuses.last?.setup == .switchInput)
        #expect(rig.backend.writes.isEmpty)
    }

    /// The earlier gap comes first: only the first missing step is shown.
    @Test func anEarlierGapIsShownBeforeTheSwitch() {
        let rig = TalkRig()
        rig.borrowOn = false
        rig.block = .allowMicOnMac
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.statuses.last?.setup == .allowMicOnMac)
    }

    @Test func theSwitchFailingEndsThePressWithItsReason() {
        let rig = TalkRig()
        rig.backend.refuseWrites = true
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.statuses.last?.setup == .inputSwitchFailed)
        #expect(rig.keys.events.isEmpty)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
    }

    /// Untested shortcut: audio only, and the listening line says what's missing.
    @Test func audioOnlyKeepsSayingWhatWouldStartTheApp() {
        let rig = TalkRig()
        rig.profile?.pairTested = false
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.lastPhase == .listening)
        #expect(rig.statuses.last?.detail.contains("paired shortcut") == true)
    }
}

struct TalkSetupWireTests {
    @Test func newStepsReachOnlyPhonesThatKnowThem() {
        let old: SkydiveFeatures = [.micStream, .focusedTalk, .listenerRecovery]
        #expect(TalkSetupStep.switchInput.compatible(with: old) == .inputSwitchFailed)
        #expect(TalkSetupStep.reconnect.compatible(with: old) == .busy)
        #expect(TalkSetupStep.allowControl.compatible(with: old) == .allowControl)
        #expect(TalkSetupStep.switchInput.compatible(with: .all) == .switchInput)
    }

    @Test func anUnknownStepStillDeliversTheStatus() throws {
        let json = #"{"generation":3,"phase":"blocked","detail":"Do the new thing","verified":false,"mayStillListen":false,"setup":"somethingNewer"}"#
        let status = try JSONDecoder().decode(TalkStatusMessage.self, from: Data(json.utf8))
        #expect(status.phase == .blocked && status.detail == "Do the new thing" && status.setup == nil)
        var round = TalkStatusMessage(generation: 1, phase: .blocked, target: nil, detail: "x", setup: .switchInput)
        round.held = true
        let back = try JSONDecoder().decode(TalkStatusMessage.self, from: JSONEncoder().encode(round))
        #expect(back == round)
    }

    @Test func talkSetupRequestRoundTrips() throws {
        let request = SkydiveControl.talkSetup(.enableInputSwitch(requestID: UUID()))
        #expect(try SkydiveControl.decode(request.encoded()) == request)
        #expect(SkydiveFeatures.all.talksToFocusedApp)
        #expect(!SkydiveFeatures([.focusedTalk]).talksToFocusedApp)
    }
}
