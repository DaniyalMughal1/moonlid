@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import SkydiveAudioCodec
@testable import SkydiveCore

struct OpusCodecTests {
    func tone(frame: Int, frequency: Float = 440, amplitude: Float = 0.3) -> [Float] {
        (0..<OpusFormat.frameSamples).map { i in
            let t = Float(frame * OpusFormat.frameSamples + i) / Float(OpusFormat.sampleRate)
            return sin(2 * .pi * frequency * t) * amplitude
        }
    }

    @Test func twentyMillisecondFramesAreSmallAt24kbps() throws {
        let encoder = try OpusFrameEncoder()
        var sizes: [Int] = []
        for frame in 0..<50 {
            if let packet = try encoder.encode(tone(frame: frame)) { sizes.append(packet.count) }
        }
        #expect(sizes.count >= 48)
        let average = Double(sizes.reduce(0, +)) / Double(sizes.count)
        // 24 kbps * 20 ms = 60 bytes nominal.
        #expect(average > 20 && average < 150, "average \(average)")
        #expect(sizes.allSatisfy { $0 <= MicPacket.maxPayload })
    }

    @Test func roundTripThroughPacketsAndJitterBuffer() throws {
        let encoder = try OpusFrameEncoder()
        let decoder = try OpusFrameDecoder()
        var buffer = JitterBuffer()
        var sequence: UInt32 = 0
        var decoded: [Float] = []
        func drainOne() throws {
            switch buffer.pull() {
            case .frame(let packet): decoded += try decoder.decode(packet.payload)
            case .conceal: decoded += decoder.conceal()
            case .silence: break
            }
        }
        // Real time: one frame arrives per 20 ms tick, one frame is played per tick.
        for frame in 0..<25 {
            if let payload = try encoder.encode(tone(frame: frame)) {
                let wire = try MicPacket(generation: 9, sequence: sequence, timestamp: UInt64(sequence) * 960, payload: payload).encoded()
                buffer.insert(try MicPacket.decode(wire))
                sequence += 1
            }
            try drainOne()
        }
        for _ in 0..<10 { try drainOne() }
        #expect(buffer.stats.trimmed == 0)
        #expect(decoded.count > 20 * OpusFormat.frameSamples)
        // The tone survives: steady-state peak near the input amplitude.
        let tail = Array(decoded.suffix(OpusFormat.frameSamples * 10))
        let peak = peakLevel(tail)
        #expect(peak > 0.15 && peak < 0.5, "peak \(peak)")
    }

    @Test func accumulatorResamplesHFPRateToExactFrames() throws {
        let hfp = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let accumulator = FrameAccumulator()
        var frames: [[Float]] = []
        for _ in 0..<10 {
            let buffer = AVAudioPCMBuffer(pcmFormat: hfp, frameCapacity: 1600)!
            buffer.frameLength = 1600 // 100 ms
            for i in 0..<1600 { buffer.floatChannelData![0][i] = sin(Float(i) * 0.1) * 0.2 }
            frames += try accumulator.append(buffer)
        }
        // ~1 s of audio at 48 kHz in 960-sample frames.
        #expect(frames.count >= 47 && frames.count <= 50, "\(frames.count)")
        #expect(frames.allSatisfy { $0.count == OpusFormat.frameSamples })
    }

    @Test func theLastPartialFrameIsKeptAndPaddedWithSilence() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let accumulator = FrameAccumulator()
        #expect(accumulator.flush() == nil)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1300)!
        buffer.frameLength = 1300 // one frame and 340 samples
        for i in 0..<1300 { buffer.floatChannelData![0][i] = 0.5 }
        #expect(try accumulator.append(buffer).count == 1)
        // The end of the last word: 340 samples, then silence to a whole frame. It encodes.
        let last = try #require(accumulator.flush())
        #expect(last.count == OpusFormat.frameSamples)
        #expect(last.prefix(340).allSatisfy { $0 == 0.5 })
        #expect(last.dropFirst(340).allSatisfy { $0 == 0 })
        #expect(try OpusFrameEncoder().encode(last) != nil)
        #expect(accumulator.flush() == nil)
    }

    @Test func wrongFrameSizeIsRefused() throws {
        let encoder = try OpusFrameEncoder()
        #expect(throws: OpusCodecError.wrongFrameSize(100)) { try encoder.encode([Float](repeating: 0, count: 100)) }
    }
}
