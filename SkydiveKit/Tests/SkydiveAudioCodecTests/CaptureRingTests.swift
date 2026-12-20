import Foundation
import Testing
@testable import SkydiveAudioCodec

/// The ring between the realtime microphone callback and the encode queue.
struct CaptureRingTests {
    private func write(_ ring: CaptureRing, _ values: [Float], stride: Int = 1) -> Bool {
        values.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: values.count / stride, stride: stride) }
    }

    @Test func samplesComeOutInOrderAcrossTheWrap() {
        let ring = CaptureRing(capacity: 8)
        var out: [Float] = []
        out.reserveCapacity(ring.capacity)
        #expect(write(ring, [1, 2, 3, 4, 5, 6]))
        #expect(ring.read(into: &out) == 6)
        #expect(out == [1, 2, 3, 4, 5, 6])
        // The next write wraps past the end of the storage.
        #expect(write(ring, [7, 8, 9, 10, 11]))
        #expect(ring.read(into: &out) == 5)
        #expect(out == [7, 8, 9, 10, 11])
        #expect(ring.read(into: &out) == 0)
        #expect(out.isEmpty)
    }

    @Test func aReaderThatFallsBehindLosesTheNewestSamplesAndTheyAreCounted() {
        let ring = CaptureRing(capacity: 4)
        var out: [Float] = []
        #expect(write(ring, [1, 2, 3]))
        #expect(!write(ring, [4, 5, 6]))
        #expect(ring.droppedSamples == 2)
        ring.read(into: &out)
        #expect(out == [1, 2, 3, 4])
    }

    @Test func onlyTheFirstChannelOfInterleavedAudioIsTaken() {
        let ring = CaptureRing(capacity: 8)
        var out: [Float] = []
        #expect(write(ring, [1, -1, 2, -2, 3, -3], stride: 2))
        ring.read(into: &out)
        #expect(out == [1, 2, 3])
    }

    @Test func resetForgetsWhatWasWaiting() {
        let ring = CaptureRing(capacity: 4)
        var out: [Float] = []
        #expect(write(ring, [1, 2]))
        ring.reset()
        #expect(ring.read(into: &out) == 0)
        #expect(write(ring, [3, 4, 5, 6]))
        ring.read(into: &out)
        #expect(out == [3, 4, 5, 6])
    }
}
