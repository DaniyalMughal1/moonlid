import Foundation
import Testing
@testable import SkydiveCore

/// One press's frames, sent from the capture queue: after the start, in order, the end of
/// stream last, and nothing after it.
struct MicSendGateTests {
    private final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Data] = []
        var accepts = true
        var sent: [Data] { lock.withLock { frames } }
        func send(_ data: Data) -> Bool {
            lock.withLock {
                guard accepts else { return false }
                frames.append(data)
                return true
            }
        }
    }

    private func frame(_ n: UInt8) -> Data { Data([n]) }

    @Test func framesBeforeTheStartWaitThenGoFirstInOrder() {
        let wire = Wire()
        let gate = MicSendGate(send: { wire.send($0) })
        gate.offer(frame(1))
        gate.offer(frame(2))
        #expect(wire.sent.isEmpty)
        gate.open()
        gate.offer(frame(3))
        #expect(wire.sent == [frame(1), frame(2), frame(3)])
        #expect(gate.counts == (3, 0))
    }

    @Test func theEndOfStreamIsLastAndNothingFollowsIt() {
        let wire = Wire()
        let gate = MicSendGate(send: { wire.send($0) })
        gate.open()
        gate.offer(frame(1))
        gate.close(last: frame(0xFF))
        gate.offer(frame(2))           // still on the capture queue after the press ended
        gate.close(last: frame(0xFE))  // a second close sends nothing
        #expect(wire.sent == [frame(1), frame(0xFF)])
    }

    @Test func aPressThatEndsBeforeItsStartSendsOnlyTheEnd() {
        let wire = Wire()
        let gate = MicSendGate(send: { wire.send($0) })
        gate.offer(frame(1))
        gate.close(last: frame(0xFF))
        gate.open()
        #expect(wire.sent == [frame(0xFF)])
    }

    @Test func waitingIsBoundedAndAFullConnectionIsCounted() {
        let wire = Wire()
        let gate = MicSendGate(send: { wire.send($0) })
        for n in 0..<(MicSendGate.heldLimit + 3) { gate.offer(frame(UInt8(n))) }
        gate.open()
        #expect(wire.sent.count == MicSendGate.heldLimit)
        wire.accepts = false
        gate.offer(frame(200))
        #expect(gate.counts == (MicSendGate.heldLimit, 4))
    }

    @Test func framesFromAnotherThreadAreNeverSentAfterTheEnd() async {
        let wire = Wire()
        let gate = MicSendGate(send: { wire.send($0) })
        gate.open()
        let end = frame(0xFF)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for n in 0..<200 { gate.offer(Data([UInt8(n % 200)])) } }
            group.addTask { gate.close(last: end) }
        }
        let sent = wire.sent
        #expect(sent.last == end)
        #expect(sent.filter { $0 == end }.count == 1)
    }
}
