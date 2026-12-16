import Foundation
import Testing
@testable import SkydiveCore

@Suite("Hold-to-talk utterances")
struct UtteranceAssemblerTests {
    func packet(_ seq: UInt32, gen: UInt32 = 7) -> MicPacket {
        MicPacket(generation: gen, sequence: seq, timestamp: UInt64(seq) * 960, payload: Data([UInt8(seq & 0xFF), 1, 2]))
    }

    @Test func aReleasedPressBecomesOneUtteranceInOrder() {
        var a = UtteranceAssembler()
        a.begin(generation: 7, mode: .holdToTalk)
        for seq in (0..<30).reversed() { let r1 = a.add(packet(UInt32(seq))); #expect(r1) }
        let r2 = !a.add(packet(3)); #expect(r2)          // duplicate
        let r3 = !a.add(packet(31, gen: 6)); #expect(r3) // older press
        guard case .utterance(let gen, let frames) = a.finish(generation: 7, reason: .released) else {
            Issue.record("expected an utterance")
            return
        }
        #expect(gen == 7)
        #expect(frames.count == 30)
        #expect(frames.first! == Data([0, 1, 2]))
        #expect(!a.isCollecting)
        let r4 = a.finish(generation: 7, reason: .released) == .nothing; #expect(r4) // delivered once
    }

    @Test func interruptedOrPartialSpeechIsThrownAway() {
        for reason: PhoneMicStop in [.userMuted, .routeChanged, .interruption, .backgrounded, .macLocked, .disconnected, .timeout, .revoked] {
            var a = UtteranceAssembler()
            a.begin(generation: 1, mode: .holdToTalk)
            for seq in 0..<40 { a.add(packet(UInt32(seq), gen: 1)) }
            let r5 = a.finish(generation: 1, reason: reason) == .discarded(reason.message); #expect(r5)
            #expect(a.frameCount == 0)
        }
        var a = UtteranceAssembler()
        a.begin(generation: 1, mode: .holdToTalk)
        for seq in 0..<40 { a.add(packet(UInt32(seq), gen: 1)) }
        let r6 = a.begin(generation: 2, mode: .holdToTalk) == .discarded("interrupted by a new start"); #expect(r6)
        let r7 = a.abandon("agent switched") == .nothing; #expect(r7)
    }

    @Test func gapsAreConcealedUnlessTooMuchIsMissing() {
        var a = UtteranceAssembler()
        a.begin(generation: 1, mode: .holdToTalk)
        for seq in 0..<50 where seq % 10 != 5 { a.add(packet(UInt32(seq), gen: 1)) }
        guard case .utterance(_, let frames) = a.finish(generation: 1, reason: .released) else {
            Issue.record("a few lost frames are fine")
            return
        }
        #expect(frames.count == 50)
        #expect(frames.filter { $0 == nil }.count == 5)

        a.begin(generation: 2, mode: .holdToTalk)
        for seq in 0..<50 where seq % 2 == 0 { a.add(packet(UInt32(seq), gen: 2)) }
        let r8 = a.finish(generation: 2, reason: .released) == .discarded("Too much audio was lost on the way; try again"); #expect(r8)
    }

    @Test func tooShortTooLongAndHandsFreeAreRefused() {
        var a = UtteranceAssembler()
        a.begin(generation: 1, mode: .holdToTalk)
        for seq in 0..<5 { a.add(packet(UInt32(seq), gen: 1)) }
        let r9 = a.finish(generation: 1, reason: .released) == .discarded("Too short to transcribe"); #expect(r9)

        var limits = UtteranceAssembler.Limits()
        limits.maxFrames = 100
        var b = UtteranceAssembler(limits: limits)
        b.begin(generation: 1, mode: .holdToTalk)
        for seq in 0..<120 { b.add(packet(UInt32(seq), gen: 1)) }
        let r10 = b.finish(generation: 1, reason: .released) == .discarded("Longer than 2 s; say it in shorter parts"); #expect(r10)

        var c = UtteranceAssembler()
        if case .discarded = c.begin(generation: 1, mode: .handsFree) {} else { Issue.record("hands-free isn't offered yet") }
        let r11 = !c.add(packet(0, gen: 1)); #expect(r11)
    }
}
