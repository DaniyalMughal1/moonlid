// Offline only. No DiveKit Agent is ever started here: every engine test ends
// in a refusal before `Agent.start`, and the transport is a recording fake.

import AgentPickerMac
import DiveKit
import Foundation
import SkydiveCore
import Testing
@testable import OpenDiveDiveKitBridge

final class RecordingTransport: LiveTransport, @unchecked Sendable {
    let events: AsyncStream<GeminiLive.Event>
    let continuation: AsyncStream<GeminiLive.Event>.Continuation
    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] { lock.withLock { _calls } }

    init() { (events, continuation) = AsyncStream.makeStream(of: GeminiLive.Event.self) }
    private func note(_ call: String) { lock.withLock { _calls.append(call) } }

    func connect() { note("connect") }
    func close(_ reason: String?) { note("close"); continuation.finish() }
    func sendFrame(_ jpeg: Data, text: String?, turnComplete: Bool) { note("frame") }
    func sendAudio(_ pcm: Data) { note("audio") }
    func sendText(_ text: String) { note("text") }
    func respond(id: String, output: String, frame: Data?) { note("respond") }
}

private let finder = OpenDiveTarget(bundleID: "com.apple.finder", pid: 42, displayID: 1)

@MainActor
private func checks(front: FrontApp? = FrontApp(bundleID: "com.apple.finder", pid: 42, name: "Finder", isThisApp: false),
                    pointer: UInt32 = 1, displays: [UInt32] = [1, 7], accessibility: Bool = true, screen: Bool = true,
                    log: TaskLog.Level = .metrics) -> MacChecks {
    MacChecks(frontmost: { front }, displayUnderPointer: { pointer }, activeDisplays: { displays },
              accessibilityGranted: { accessibility }, screenRecordingGranted: { screen }, logLevel: { log })
}

@Suite("Gated transport")
@MainActor
struct GatedTransportTests {
    @Test func nothingReachesTheProviderBeforeConnectAndAudioNever() {
        let inner = RecordingTransport()
        let gate = GatedLiveTransport(inner: inner, gate: { nil })
        gate.sendFrame(Data([1]), text: "x", turnComplete: true)
        gate.sendText("x")
        gate.respond(id: "1", output: "x", frame: nil)
        gate.sendAudio(Data([1, 2]))
        #expect(inner.calls.isEmpty)
        gate.connect()
        gate.sendAudio(Data([1, 2]))
        gate.sendFrame(Data([1]), text: "x", turnComplete: true)
        #expect(inner.calls == ["connect", "frame"])
        #expect(gate.droppedAudio == 2)
        gate.close(nil)
        gate.sendText("late")
        #expect(inner.calls == ["connect", "frame", "close"])
    }

    @Test func aRefusedGateNeverConnectsAndSaysWhy() async {
        let inner = RecordingTransport()
        var opened = 0
        let gate = GatedLiveTransport(inner: inner, gate: { "The app or display changed" }, opened: { opened += 1 })
        gate.connect()
        var seen: [String] = []
        for await event in gate.events {
            if case .closed(let why) = event { seen.append(why) }
        }
        #expect(seen == ["The app or display changed"])
        #expect(inner.calls.isEmpty)
        #expect(opened == 0)
        gate.sendFrame(Data([1]), text: nil, turnComplete: true)
        #expect(inner.calls.isEmpty)
    }

    @Test func anOpenGatePassesProviderEventsThrough() async {
        let inner = RecordingTransport()
        var opened = 0
        let gate = GatedLiveTransport(inner: inner, gate: { nil }, opened: { opened += 1 })
        gate.connect()
        gate.connect()
        #expect(opened == 1)
        #expect(inner.calls == ["connect"])
        inner.continuation.yield(.ready)
        inner.continuation.yield(.closed("bye"))
        var kinds: [String] = []
        for await event in gate.events {
            switch event {
            case .ready: kinds.append("ready")
            case .closed: kinds.append("closed")
            default: kinds.append("other")
            }
        }
        #expect(kinds == ["ready", "closed"])
    }
}

@Suite("Target checks")
@MainActor
struct TargetCheckTests {
    @Test func theStartingAppAndDisplayMustBeTheTarget() {
        #expect(TargetCheck.refusal(finder, scope: .startingAppAndDisplay, stage: .beforeStart, checks: checks()) == nil)
        #expect(TargetCheck.refusal(finder, scope: .startingAppAndDisplay, stage: .beforeStart, checks: checks(pointer: 7)) != nil)
        let safari = FrontApp(bundleID: "com.apple.Safari", pid: 50, name: "Safari", isThisApp: false)
        #expect(TargetCheck.refusal(finder, scope: .startingAppAndDisplay, stage: .beforeStart, checks: checks(front: safari)) != nil)
        // Same bundle, different process (relaunched): not the same target.
        let relaunched = FrontApp(bundleID: "com.apple.finder", pid: 43, name: "Finder", isThisApp: false)
        #expect(TargetCheck.refusal(finder, scope: .startingAppAndDisplay, stage: .beforeStart, checks: checks(front: relaunched)) != nil)
        #expect(TargetCheck.refusal(finder, scope: .startingAppAndDisplay, stage: .beforeStart, checks: checks(front: nil)) != nil)
    }

    @Test func moonlidInFrontIsFineOnlyBeforeFocusReturns() {
        let moonlid = FrontApp(bundleID: "com.moonlid.mac", pid: 9, name: "Moonlid", isThisApp: true)
        #expect(TargetCheck.refusal(finder, scope: .startingAppAndDisplay, stage: .beforeStart, checks: checks(front: moonlid)) == nil)
        #expect(TargetCheck.refusal(finder, scope: .startingAppAndDisplay, stage: .beforeConnect(sharedAppName: "Finder"),
                                    checks: checks(front: moonlid)) != nil)
    }

    @Test func afterFocusReturnsThePinnedAppMustMatch() {
        #expect(TargetCheck.refusal(finder, scope: .startingAppAndDisplay, stage: .beforeConnect(sharedAppName: "Finder"),
                                    checks: checks()) == nil)
        #expect(TargetCheck.refusal(finder, scope: .startingAppAndDisplay, stage: .beforeConnect(sharedAppName: "Safari"),
                                    checks: checks()) != nil)
        #expect(TargetCheck.refusal(finder, scope: .startingAppAndDisplay, stage: .beforeConnect(sharedAppName: nil),
                                    checks: checks()) != nil)
        // Display-only sharing doesn't pin an app, but the app in front still has to be the target.
        #expect(TargetCheck.refusal(finder, scope: .startingDisplay, stage: .beforeConnect(sharedAppName: nil),
                                    checks: checks()) == nil)
    }

    @Test func anExtendDisplayMustStillBeThere() {
        let extend = OpenDiveTarget(bundleID: "com.apple.finder", pid: 42, displayID: 7, isExtendDisplay: true)
        #expect(TargetCheck.refusal(extend, scope: .startingAppAndDisplay, stage: .beforeStart, checks: checks(pointer: 7)) == nil)
        #expect(TargetCheck.refusal(extend, scope: .startingAppAndDisplay, stage: .beforeStart, checks: checks(pointer: 7, displays: [1]))
                == "The Extend display isn't connected. Nothing was sent.")
        #expect(TargetCheck.refusal(extend, scope: .startingAppAndDisplay, stage: .beforeStart, checks: checks(pointer: 1)) != nil)
    }
}

@Suite("DiveKit engine refusals (no Agent is started)")
@MainActor
struct EngineRefusalTests {
    private func engine(_ checks: MacChecks, key: Bool = true) -> (DiveKitOpenDiveEngine, InMemoryCredentialSource, Box) {
        let credentials = InMemoryCredentialSource(key ? OpenDiveCredential("test-placeholder-not-a-key") : nil)
        let made = Box()
        let engine = DiveKitOpenDiveEngine(credentials: credentials, scope: { .startingAppAndDisplay }, checks: checks,
                                           makeTransport: { _, _, _ in made.count += 1; return RecordingTransport() })
        return (engine, credentials, made)
    }

    final class Box { var count = 0 }

    @Test func debugLoggingAndMissingPermissionsBlock() {
        #expect(engine(checks()).0.blockers().isEmpty)
        #expect(engine(checks(log: .debug)).0.blockers().first?.contains("debug logging") == true)
        #expect(engine(checks(accessibility: false)).0.blockers() == ["Allow Accessibility for Moonlid in System Settings"])
        #expect(engine(checks(screen: false)).0.blockers() == ["Allow Screen Recording for Moonlid in System Settings"])
    }

    @Test func everyRefusalHappensBeforeAnythingStartsOrTheKeyIsRead() {
        let cases: [(MacChecks, Bool, OpenDiveTarget)] = [
            (checks(log: .debug), true, finder),
            (checks(accessibility: false), true, finder),
            (checks(pointer: 7), true, finder),
            (checks(front: FrontApp(bundleID: "com.apple.Safari", pid: 50, name: "Safari", isThisApp: false)), true, finder),
            (checks(), false, finder),
            (checks(), true, OpenDiveTarget(bundleID: "self", pid: ProcessInfo.processInfo.processIdentifier, displayID: 1)),
        ]
        for (index, (macChecks, key, target)) in cases.enumerated() {
            let (engine, credentials, made) = engine(macChecks, key: key)
            #expect(throws: AgentError.self, "case \(index)") { try engine.start(task: "x", run: 1, target: target) }
            #expect(credentials.reads == 0, "case \(index)")
            #expect(made.count == 0, "case \(index)")
        }
    }

    @Test func stopAndShutDownWithoutARunAreHarmless() async {
        let (engine, _, _) = engine(checks())
        #expect(await engine.stop(run: 5) == .ended)
        engine.shutDown()
        engine.shutDown()
        #expect(engine.model == "gemini-4-live")
    }
}
