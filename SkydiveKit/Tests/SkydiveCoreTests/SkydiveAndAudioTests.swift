import Foundation
import Testing
@testable import SkydiveCore

struct PromptTextTests {
    @Test func acceptsUnicodeUnchanged() throws {
        let text = "  pine47 — café 🌲 東京  "
        let reviewed = try PromptText.review(text, revision: 3).get()
        #expect(reviewed.text == text)
        #expect(reviewed.revision == 3)
    }

    @Test(arguments: ["a\nb", "a\rb", "a\u{2028}b", "a\u{0085}b", "a\u{000B}b"])
    func rejectsLineBreaks(_ text: String) {
        #expect(PromptText.review(text, revision: 1) == .failure(.lineBreak))
    }

    @Test func rejectsTabAndControls() {
        #expect(PromptText.review("a\tb", revision: 1) == .failure(.tab))
        #expect(PromptText.review("a\u{1B}b", revision: 1) == .failure(.controlCharacter(0x1B)))
        #expect(PromptText.review("a\u{7F}b", revision: 1) == .failure(.controlCharacter(0x7F)))
        #expect(PromptText.review("   ", revision: 1) == .failure(.empty))
    }
}

struct TrayTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func controlled(gesture: SubmitGesture? = .returnKey) -> SkydiveTrayState {
        var s = SkydiveTrayState(settings: .init(submitGesture: gesture))
        _ = s.handle(.setMode(.control), now: t0)
        _ = s.handle(.controlAuthorized(true), now: t0)
        return s
    }

    @Test func startsInObserveAndSendsNothing() {
        var s = SkydiveTrayState()
        #expect(s.mode == .observe)
        let r1 = s.handle(.tapShortcut, now: t0)
        #expect(r1.isEmpty)
        _ = s.handle(.draftEdited("pine47"), now: t0)
        let r2 = s.handle(.tapInsert, now: t0)
        #expect(r2.isEmpty)
    }

    @Test func fullInsertThenSubmitFlow() {
        var s = controlled()
        let r3 = s.handle(.tapShortcut, now: t0)
        #expect(r3 == [.sendKey(.controlSpace)])
        _ = s.handle(.draftEdited("Type one to twenty"), now: t0)
        #expect(!s.insertEnabled, "needs a focusing tap first")
        _ = s.handle(.tapForwarded, now: t0)
        let rev = s.draftRevision
        let r4 = s.handle(.tapInsert, now: t0)
        #expect(r4 == [.insertText(revision: rev, text: "Type one to twenty")])
        #expect(!s.submitEnabled, "not until the insert is confirmed")
        _ = s.handle(.insertReported(revision: rev, delivered: true), now: t0)
        #expect(s.submitEnabled)
        let r5 = s.handle(.tapSubmit, now: t0)
        #expect(r5 == [.sendKey(.returnKey)])
        #expect(!s.submitEnabled, "one submit per insert")
        let r6 = s.handle(.tapSubmit, now: t0)
        #expect(r6.isEmpty)
    }

    @Test func insertIsNeverResentForSameRevision() {
        var s = controlled()
        _ = s.handle(.draftEdited("pine47"), now: t0)
        _ = s.handle(.tapForwarded, now: t0)
        let r7 = s.handle(.tapInsert, now: t0)
        #expect(r7.count == 1)
        let r8 = s.handle(.tapInsert, now: t0)
        #expect(r8.isEmpty)
        _ = s.handle(.insertReported(revision: s.draftRevision, delivered: nil), now: t0)
        let r9 = s.handle(.tapInsert, now: t0)
        #expect(r9.isEmpty, "uncertain delivery is not retried")
        #expect(!s.submitEnabled)
        _ = s.handle(.draftEdited("pine48"), now: t0)
        let r10 = s.handle(.tapInsert, now: t0)
        #expect(r10.count == 1, "an edit makes a new revision")
    }

    @Test func contextChangeCancelsPendingSubmit() {
        var s = controlled()
        _ = s.handle(.draftEdited("x"), now: t0)
        _ = s.handle(.tapForwarded, now: t0)
        _ = s.handle(.tapInsert, now: t0)
        _ = s.handle(.insertReported(revision: s.draftRevision, delivered: true), now: t0)
        _ = s.handle(.contextChanged, now: t0)
        #expect(!s.submitEnabled)
        let r11 = s.handle(.tapSubmit, now: t0)
        #expect(r11.isEmpty)
    }

    @Test func submitNeedsProvenGesture() {
        var s = controlled(gesture: nil)
        _ = s.handle(.draftEdited("x"), now: t0)
        _ = s.handle(.tapForwarded, now: t0)
        _ = s.handle(.tapInsert, now: t0)
        _ = s.handle(.insertReported(revision: s.draftRevision, delivered: true), now: t0)
        #expect(!s.submitEnabled)
        #expect(s.submitDisabledReason?.contains("submit gesture") == true)
    }

    @Test func connectionLossDisablesInputAndReconnectsInObserve() {
        var s = controlled()
        _ = s.handle(.draftEdited("x"), now: t0)
        _ = s.handle(.tapForwarded, now: t0)
        _ = s.handle(.tapInsert, now: t0)
        _ = s.handle(.connectionLost, now: t0)
        #expect(s.statusLine == "Connection lost · Skydive status unknown")
        #expect(s.insert == .uncertain(s.draftRevision))
        let r12 = s.handle(.tapShortcut, now: t0)
        #expect(r12.isEmpty)
        _ = s.handle(.connectionRestored, now: t0)
        #expect(s.mode == .observe)
    }

    @Test func shortcutHasCooldown() {
        var s = controlled()
        let r13 = s.handle(.tapShortcut, now: t0)
        #expect(r13.count == 1)
        let r14 = s.handle(.tapShortcut, now: t0.addingTimeInterval(0.5))
        #expect(r14.isEmpty)
        let r15 = s.handle(.tapShortcut, now: t0.addingTimeInterval(2))
        #expect(r15.count == 1)
    }

    @Test func escapeTwiceIsExplicit() {
        var s = controlled()
        let r16 = s.handle(.tapEscapeTwice, now: t0)
        #expect(r16 == [.escapeTwice])
        #expect(s.note?.contains("clear a draft") == true)
    }

    @Test func revokedControlStopsInput() {
        var s = controlled()
        _ = s.handle(.controlAuthorized(false), now: t0)
        #expect(!s.canSendInput)
        let r17 = s.handle(.tapEscapeTwice, now: t0)
        #expect(r17.isEmpty)
    }

    @Test func comboLabels() {
        #expect(KeyCombo.controlSpace.label == "Control–Space")
    }
}

struct MicPacketTests {
    @Test func roundTrip() throws {
        let p = MicPacket(endOfStream: true, generation: 0xDEADBEEF, sequence: 77, timestamp: 1 << 40, payload: Data([1, 2, 3]))
        let decoded = try MicPacket.decode(try p.encoded())
        #expect(decoded == p)
    }

    @Test func rejectsBadInput() throws {
        #expect(throws: MicPacket.DecodeError.tooShort) { try MicPacket.decode(Data([1, 0])) }
        var bad = try MicPacket(generation: 1, sequence: 1, timestamp: 0, payload: Data([9])).encoded()
        bad[0] = 2
        #expect(throws: MicPacket.DecodeError.unsupportedVersion(2)) { try MicPacket.decode(bad) }
        let good = try MicPacket(generation: 1, sequence: 1, timestamp: 0, payload: Data([9, 9])).encoded()
        #expect(throws: MicPacket.DecodeError.lengthMismatch) { try MicPacket.decode(good.dropLast()) }
        #expect(throws: MicPacket.DecodeError.payloadTooLarge) {
            try MicPacket(generation: 1, sequence: 1, timestamp: 0, payload: Data(count: 2000)).encoded()
        }
    }
}

struct JitterBufferTests {
    func packet(_ seq: UInt32, gen: UInt32 = 1, eos: Bool = false) -> MicPacket {
        MicPacket(endOfStream: eos, generation: gen, sequence: seq, timestamp: UInt64(seq) * 960, payload: Data([UInt8(seq & 0xFF)]))
    }

    /// One-hold Talk's pre-roll arrives all at once: without an allowance the
    /// oldest frames (the first words) would be trimmed as stale.
    @Test func preRollPlaysInFullWithItsAllowance() {
        var plain = JitterBuffer()
        for seq in 0..<25 { plain.insert(packet(UInt32(seq))) }
        #expect(plain.stats.trimmed > 0)

        var jb = JitterBuffer()
        jb.allowBacklog(0.5, forGeneration: 1)
        for seq in 0..<25 { jb.insert(packet(UInt32(seq))) }
        #expect(jb.stats.trimmed == 0)
        var first: MicPacket?
        for _ in 0..<5 { if case .frame(let f) = jb.pull() { first = first ?? f } }
        #expect(first?.sequence == 0, "the first word plays first")
    }

    @Test func preRollAllowanceIsBoundedAndPerPress() {
        var jb = JitterBuffer()
        jb.allowBacklog(60, forGeneration: 1)   // asks for a minute
        for seq in 0..<200 { jb.insert(packet(UInt32(seq))) }
        #expect(jb.bufferedFrames <= Int(((0.2 + JitterBuffer.maximumBacklog) / 0.02).rounded()))
        // The next press gets the normal limit.
        for seq in 0..<25 { jb.insert(packet(UInt32(seq), gen: 2)) }
        #expect(jb.bufferedFrames <= 10)
    }

    @Test func prebuffersThenPlaysInOrder() {
        var jb = JitterBuffer()
        jb.insert(packet(1))
        let r18 = jb.pull()
        #expect(r18 == .silence, "below 40 ms")
        jb.insert(packet(0))
        let r19 = jb.pull()
        #expect(r19 == .frame(packet(0)))
        let r20 = jb.pull()
        #expect(r20 == .frame(packet(1)))
    }

    @Test func dropsLateAndDuplicate() {
        var jb = JitterBuffer()
        jb.insert(packet(0)); jb.insert(packet(1)); jb.insert(packet(2))
        _ = jb.pull(); _ = jb.pull()
        let r21 = jb.insert(packet(0))
        #expect(r21 == .late)
        let r22 = jb.insert(packet(2))
        #expect(r22 == .duplicate)
    }

    @Test func concealsGap() {
        var jb = JitterBuffer()
        jb.insert(packet(0)); jb.insert(packet(2)); jb.insert(packet(3))
        let r23 = jb.pull()
        #expect(r23 == .frame(packet(0)))
        let r24 = jb.pull()
        #expect(r24 == .conceal)
        let r25 = jb.pull()
        #expect(r25 == .frame(packet(2)))
    }

    @Test func newGenerationResetsAndOldIsStale() {
        var jb = JitterBuffer()
        jb.insert(packet(0, gen: 5)); jb.insert(packet(1, gen: 5))
        let r26 = jb.insert(packet(0, gen: 6))
        #expect(r26 == .newGeneration)
        let r27 = jb.insert(packet(2, gen: 5))
        #expect(r27 == .staleGeneration)
        #expect(jb.bufferedFrames == 1)
    }

    @Test func trimsToMaxLatency() {
        var jb = JitterBuffer()
        for seq in 0..<30 { jb.insert(packet(UInt32(seq))) }
        #expect(jb.bufferedFrames <= 10)
        #expect(jb.stats.trimmed >= 20)
        if case .frame(let first) = jb.pull() { #expect(first.sequence >= 20) } else { Issue.record("expected frame") }
    }

    @Test func underrunGrowsTargetUpTo80ms() {
        var jb = JitterBuffer()
        for round in 0..<5 {
            let base = UInt32(round * 4)
            for seq in base..<(base + 4) { jb.insert(packet(seq)) }
            var pulls = 0
            while jb.pull() != .silence, pulls < 20 { pulls += 1 }
            #expect(pulls == 4)
        }
        #expect(jb.targetDelay <= 0.080 + 1e-9)
        #expect(jb.targetDelay >= 0.080 - 1e-9)
        #expect(jb.stats.underruns >= 2)
    }

    @Test func endOfStreamDrainsWithoutGrowingDelay() {
        var jb = JitterBuffer()
        jb.insert(packet(0, eos: true))
        let r28 = jb.pull()
        #expect(r28 == .frame(packet(0, eos: true)))
        let r29 = jb.pull()
        #expect(r29 == .silence)
        #expect(jb.targetDelay == 0.040)
    }
}

struct MicGateTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func ready() -> MacMicGate {
        var g = MacMicGate()
        g.update(negotiated: true, consent: true, proven: true, devicePresent: true, macLocked: false)
        return g
    }

    @Test func blockedUntilEveryPrecondition() {
        var g = MacMicGate()
        let r101 = g.start(generation: 1, now: t0)
        #expect(!r101)
        g.update(negotiated: true, consent: true, proven: false, devicePresent: true, macLocked: false)
        #expect(g.state == .blocked(.loopbackNotProven))
        let r102 = g.start(generation: 1, now: t0)
        #expect(!r102)
        g.update(negotiated: true, consent: true, proven: true, devicePresent: true, macLocked: false)
        let r30 = g.start(generation: 1, now: t0)
        #expect(r30)
    }

    @Test func watchdogSilencesAndOldGenerationCannotResume() {
        var g = ready()
        let r31 = g.start(generation: 10, now: t0)
        #expect(r31)
        let p = MicPacket(generation: 10, sequence: 0, timestamp: 0, payload: Data([1]))
        let r32 = g.accept(p, now: t0)
        #expect(r32)
        let r103 = g.checkWatchdog(now: t0.addingTimeInterval(0.3))
        #expect(!r103)
        let r33 = g.checkWatchdog(now: t0.addingTimeInterval(1))
        #expect(r33)
        let r104 = g.accept(p, now: t0.addingTimeInterval(1.1))
        #expect(!r104, "silenced generation stays silent")
        let r105 = g.start(generation: 10, now: t0.addingTimeInterval(2))
        #expect(!r105, "no replay of an old generation")
        let r34 = g.start(generation: 11, now: t0.addingTimeInterval(2))
        #expect(r34)
    }

    @Test func lockSilencesAndRequiresNewStart() {
        var g = ready()
        _ = g.start(generation: 1, now: t0)
        g.update(negotiated: true, consent: true, proven: true, devicePresent: true, macLocked: true)
        #expect(g.state == .blocked(.macLocked))
        g.update(negotiated: true, consent: true, proven: true, devicePresent: true, macLocked: false)
        #expect(g.state == .idle, "unlock does not resume audio")
    }

    @Test func otherGenerationPacketsIgnored() {
        var g = ready()
        _ = g.start(generation: 3, now: t0)
        let r106 = g.accept(MicPacket(generation: 2, sequence: 0, timestamp: 0, payload: Data([1])), now: t0)
        #expect(!r106)
    }
}

struct PhoneMicPolicyTests {
    let airpods = AudioRouteInfo(inputUID: "AirPods-UID", inputName: "AirPods Pro", inputKind: .bluetoothHFP, outputName: "AirPods Pro")
    let phoneMic = AudioRouteInfo(inputUID: "Built-In Microphone", inputName: "iPhone Microphone", inputKind: .builtInMic, outputName: "Speaker")

    @Test func startsMutedAndRequiresSelectedRoute() {
        var p = PhoneMicPolicy(selectedInputUID: "AirPods-UID", seed: 100)
        #expect(p.state == .muted(nil))
        let r35 = p.start(.handsFree, route: phoneMic, macReady: .success(()))
        #expect(r35 == .failure(.wrongRoute(actual: "iPhone Microphone")))
        #expect(p.state == .muted(.wrongRoute))
        let r36 = p.start(.handsFree, route: airpods, macReady: .success(()))
        #expect(r36 == .success(100))
    }

    @Test func routeLossStopsAndNeedsExplicitRestart() {
        var p = PhoneMicPolicy(selectedInputUID: "AirPods-UID", seed: 7)
        _ = p.start(.holdToTalk, route: airpods, macReady: .success(()))
        let r37 = p.routeChanged(phoneMic)
        #expect(r37 == 7)
        #expect(p.state == .muted(.routeChanged))
        let r38 = p.start(.holdToTalk, route: airpods, macReady: .success(()))
        #expect(r38 == .success(8), "new generation")
    }

    @Test func macNotReadyRefuses() {
        var p = PhoneMicPolicy(selectedInputUID: "AirPods-UID", seed: 1)
        let r39 = p.start(.handsFree, route: airpods, macReady: .failure(.noConsent))
        #expect(r39 == .failure(.macNotReady(MacMicBlock.noConsent.message)))
        #expect(!p.state.isLive)
    }

    @Test func noSelectionRefuses() {
        var p = PhoneMicPolicy(selectedInputUID: nil, seed: 1)
        let r40 = p.start(.handsFree, route: airpods, macReady: .success(()))
        #expect(r40 == .failure(.noInputSelected))
    }
}

struct WireTests {
    @Test func negotiationIsIntersectionAndVersioned() {
        #expect(SkydiveFeatures.negotiate(local: .all, remote: nil) == [])
        #expect(SkydiveFeatures.negotiate(local: .all, remote: SkydiveHello(features: [.powerStatus])) == [.powerStatus])
        #expect(SkydiveFeatures.negotiate(local: [.powerStatus], remote: SkydiveHello(features: .all)) == [.powerStatus])
        #expect(SkydiveFeatures.negotiate(local: .all, remote: SkydiveHello(version: 99, features: .all)) == [])
        // Unknown future bits are ignored.
        let future = SkydiveHello(version: 1, features: SkydiveFeatures(rawValue: 0xFFFF_FFFF))
        #expect(SkydiveFeatures.negotiate(local: .all, remote: future) == .all)
    }

    @Test func controlRoundTrips() throws {
        let status = PowerStatusMessage(mode: .untilStopped, since: Date(timeIntervalSince1970: 1_800_000_000), deadline: nil, pending: [],
                                        power: acPower, sleep: SleepStateReport(idleHoldActive: true, closedLid: .disabledByThisApp, lidClosed: true),
                                        panel: "Dark", keyboard: "Dark", display: "MeowDisplay (virtual)", streaming: "Streaming", mic: "Ready", lastEnd: nil)
        for message in [SkydiveControl.powerStatus(status), .availability(.endAvailability(requestID: UUID())),
                        .micControl(.start(generation: 4, mode: .handsFree)), .hello(SkydiveHello(features: .all))] {
            #expect(try SkydiveControl.decode(message.encoded()) == message)
        }
        #expect(status.headline(now: Date(), time: { _ in "09:30" }) == "∞ · Available since 09:30")
    }
}
