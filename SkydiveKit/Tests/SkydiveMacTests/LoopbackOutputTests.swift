import CoreAudio
import Foundation
import Testing
@testable import SkydiveAudioCodec
@testable import SkydiveCore
@testable import SkydiveMac

/// An AudioBufferList this test owns, shaped like what a device's IOProc gets.
private final class OwnedBuffers {
    let list: UnsafeMutableAudioBufferListPointer
    private var storage: [UnsafeMutablePointer<Float>] = []
    let channels: Int
    let frames: Int

    init(buffers: Int, channelsPerBuffer: Int, frames: Int) {
        channels = channelsPerBuffer
        self.frames = frames
        list = AudioBufferList.allocate(maximumBuffers: buffers)
        for index in 0..<buffers {
            let data = UnsafeMutablePointer<Float>.allocate(capacity: frames * channelsPerBuffer)
            data.initialize(repeating: 9, count: frames * channelsPerBuffer) // stale garbage the fill must overwrite
            storage.append(data)
            list[index] = AudioBuffer(mNumberChannels: UInt32(channelsPerBuffer),
                                      mDataByteSize: UInt32(frames * channelsPerBuffer * MemoryLayout<Float>.size), mData: data)
        }
    }

    func samples(_ buffer: Int) -> [Float] { Array(UnsafeBufferPointer(start: storage[buffer], count: frames * channels)) }

    deinit {
        for data in storage { data.deallocate() }
        free(list.unsafeMutablePointer)
    }
}

struct LoopbackRingTests {
    @Test func interleavedStereoGetsEachSampleOnBothChannelsThenSilence() {
        let ring = LoopbackRing(capacity: 100)
        ring.write([0.1, 0.2, -0.3])
        let buffers = OwnedBuffers(buffers: 1, channelsPerBuffer: 2, frames: 5)
        ring.fill(buffers.list)
        #expect(buffers.samples(0) == [0.1, 0.1, 0.2, 0.2, -0.3, -0.3, 0, 0, 0, 0])
        let stats = ring.snapshot()
        #expect(stats.callbacks == 1 && stats.framesPlayed == 3 && stats.framesPadded == 2 && stats.framesDropped == 0)
        #expect(ring.takePeak() == Float(0.3))
        #expect(ring.takePeak() == 0)
        #expect(ring.buffered == 0)
    }

    @Test func separateChannelBuffersEachGetTheSamples() {
        let ring = LoopbackRing(capacity: 100)
        ring.write([0.5, -0.25])
        let buffers = OwnedBuffers(buffers: 2, channelsPerBuffer: 1, frames: 4)
        ring.fill(buffers.list)
        #expect(buffers.samples(0) == [0.5, -0.25, 0, 0])
        #expect(buffers.samples(1) == [0.5, -0.25, 0, 0])
        #expect(ring.snapshot().framesPlayed == 2)
    }

    @Test func aFullQueueDropsTheOldestAudio() {
        let ring = LoopbackRing(capacity: 3)
        ring.write([1, 2, 3, 4, 5])
        #expect(ring.snapshot().framesDropped == 2)
        let buffers = OwnedBuffers(buffers: 1, channelsPerBuffer: 1, frames: 3)
        ring.fill(buffers.list)
        #expect(buffers.samples(0) == [3, 4, 5])
    }

    @Test func clearDropsWhatIsQueued() {
        let ring = LoopbackRing(capacity: 10)
        ring.write([0.4, 0.4])
        ring.clear()
        let buffers = OwnedBuffers(buffers: 1, channelsPerBuffer: 2, frames: 2)
        ring.fill(buffers.list)
        #expect(buffers.samples(0) == [0, 0, 0, 0])
        #expect(ring.takePeak() == 0)
    }

    @Test func playbackSpansCallsInOrder() {
        let ring = LoopbackRing(capacity: 10)
        ring.write([1, 2, 3, 4, 5])
        let first = OwnedBuffers(buffers: 1, channelsPerBuffer: 1, frames: 2)
        let second = OwnedBuffers(buffers: 1, channelsPerBuffer: 1, frames: 4)
        ring.fill(first.list)
        ring.fill(second.list)
        #expect(first.samples(0) == [1, 2])
        #expect(second.samples(0) == [3, 4, 5, 0])
    }
}

struct MonoResamplerTests {
    @Test func convertsToTheDeviceRateAndKeepsThePitch() throws {
        let resampler = try #require(MonoResampler(from: 48_000, to: 44_100))
        let tone = (0..<48_000).map { Float(0.5 * sin(2 * Double.pi * 1_000 * Double($0) / 48_000)) }
        var out: [Float] = []
        for start in stride(from: 0, to: tone.count, by: 960) {
            out += resampler.process(Array(tone[start..<min(start + 960, tone.count)]))
        }
        #expect(abs(out.count - 44_100) < 300)
        // Count rising zero crossings over the middle half second: 1 kHz means ~500.
        let middle = Array(out[11_025..<33_075])
        let rising = zip(middle, middle.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        #expect(abs(rising - 500) <= 3)
    }

    @Test func sameRateNeedsNoResampler() throws {
        // LoopbackOutput skips conversion at 48 kHz; a converter at 1:1 still round-trips length.
        let resampler = try #require(MonoResampler(from: 48_000, to: 48_000))
        #expect(resampler.ratio == 1)
    }
}

struct LoopbackPlayoutTests {
    @Test func leadIsOneFrameForUsualDeviceBuffers() {
        #expect(LoopbackPlayout(deviceCycleSeconds: 512.0 / 48_000).lead == LoopbackPlayout.frameSeconds)
        #expect(LoopbackPlayout(deviceCycleSeconds: 256.0 / 48_000).lead == LoopbackPlayout.frameSeconds)
        // A big IO buffer needs a bigger lead, or each cycle would run short.
        let big = LoopbackPlayout(deviceCycleSeconds: 1024.0 / 48_000)
        #expect(big.lead > 1024.0 / 48_000 + LoopbackPlayout.pumpSeconds)
    }

    @Test func stopsOnlyWhenRunningDrainedAndIdle() {
        #expect(LoopbackPlayout.shouldStop(running: true, queuedSeconds: 0, secondsSinceAudio: 1.5))
        #expect(!LoopbackPlayout.shouldStop(running: true, queuedSeconds: 0.02, secondsSinceAudio: 1.5))
        #expect(!LoopbackPlayout.shouldStop(running: true, queuedSeconds: 0, secondsSinceAudio: 0.3))
        #expect(!LoopbackPlayout.shouldStop(running: false, queuedSeconds: 0, secondsSinceAudio: 9))
    }

    struct Run { var padded = 0; var stats = JitterBuffer.Stats() }

    /// Phone packets every 20 ms with up to `jitterMs` of network delay; the
    /// device takes 512 frames per cycle at 48 kHz; the pump runs every 5 ms.
    /// Counts the silence the device had to play while speech was still due.
    static func simulate(playout: LoopbackPlayout, packets: Int = 250, jitterMs: Int = 15, seed: UInt64 = 7) -> Run {
        var rng = seed
        func nextJitter() -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 33) % UInt64(jitterMs * 1_000 + 1))
        }
        var arrivals = (0..<packets).map { (time: $0 * 20_000 + nextJitter(), sequence: UInt32($0)) }
        arrivals.sort { $0.time < $1.time }
        var jitter = JitterBuffer()
        var queued = 0 // frames waiting for the device
        var started = false
        var run = Run()
        var nextArrival = 0
        let cycle = 512
        let cycleMicros = 1_000_000 * cycle / 48_000
        var nextCycle = 0
        let end = packets * 20_000 + 500_000
        var now = 0
        while now < end {
            while nextArrival < arrivals.count, arrivals[nextArrival].time <= now {
                // The phone marks its last packet, so running out after it isn't an underrun.
                let sequence = arrivals[nextArrival].sequence
                jitter.insert(MicPacket(endOfStream: Int(sequence) == packets - 1, generation: 1, sequence: sequence,
                                        timestamp: UInt64(sequence) * 960, payload: Data([1])))
                nextArrival += 1
            }
            if now >= nextCycle {
                nextCycle += cycleMicros
                if started {
                    let take = min(cycle, queued)
                    queued -= take
                    if jitter.stats.played + jitter.stats.concealed < packets { run.padded += cycle - take }
                }
            }
            if now % 5_000 == 0 {
                for step in playout.steps(from: &jitter, queuedSeconds: Double(queued) / 48_000) {
                    switch step {
                    case .silence(let seconds): queued += Int(seconds * 48_000)
                    case .frame: queued += 960; started = true
                    case .conceal: queued += 960
                    }
                }
            }
            now += 500
        }
        run.stats = jitter.stats
        return run
    }

    @Test(arguments: [0, 5, 10, 15])
    func packetsWithUsualJitterPlayWithoutGapsOrRebuffering(jitterMs: Int) {
        for seed: UInt64 in [1, 7, 42] {
            let run = Self.simulate(playout: LoopbackPlayout(deviceCycleSeconds: 512.0 / 48_000), jitterMs: jitterMs, seed: seed)
            #expect(run.stats.played == 250)
            #expect(run.stats.underruns == 0, "jitter \(jitterMs) ms seed \(seed)")
            #expect(run.padded == 0, "jitter \(jitterMs) ms seed \(seed)")
        }
    }

    @Test func heavyJitterRebuffersAFewTimesThenSettles() {
        let run = Self.simulate(playout: LoopbackPlayout(deviceCycleSeconds: 512.0 / 48_000), packets: 500, jitterMs: 45)
        #expect(run.stats.played + run.stats.trimmed + run.stats.late == 500)
        #expect(run.stats.underruns <= 3)
    }

    @Test func withoutThePrerollTheDeviceLeadEatsTheJitterCushion() {
        // The device needs a frame queued ahead; without silence first, that
        // lead comes out of the jitter buffer's 40 ms and 15 ms of jitter gaps.
        let run = Self.simulate(playout: LoopbackPlayout(lead: 0.020, prerollOnRestart: false), jitterMs: 15)
        #expect(run.stats.underruns > 0)
        #expect(run.padded > 0)
    }

    @Test func restartQueuesSilenceFirstThenAudio() {
        var jitter = JitterBuffer()
        for sequence in 0..<3 as Range<UInt32> {
            jitter.insert(MicPacket(generation: 1, sequence: sequence, timestamp: UInt64(sequence) * 960, payload: Data([1])))
        }
        let playout = LoopbackPlayout(deviceCycleSeconds: 512.0 / 48_000)
        let steps = playout.steps(from: &jitter, queuedSeconds: 0)
        #expect(steps.count == 2)
        #expect(steps.first == .silence(seconds: playout.lead))
        // Mid-stream (something still queued) there is no silence.
        let next = playout.steps(from: &jitter, queuedSeconds: 0.005)
        #expect(next.count == 1)
        if case .frame = next.first {} else { Issue.record("expected a frame, got \(next)") }
    }
}

struct LoopbackSourceTripwireTests {
    static func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/SkydiveMac/\(name)"), encoding: .utf8)
    }

    /// AVAudioEngine follows the Mac's default output when it changes (AirPods
    /// switching to the Mac did exactly that), so live speech and the test
    /// phrase must write to the loopback device through their own IOProc.
    @Test func phoneAudioNeverGoesThroughAnEngineThatFollowsTheDefaultOutput() throws {
        for file in ["LoopbackMicPlayer.swift", "LoopbackPhrasePlayer.swift", "LoopbackOutput.swift"] {
            let text = try Self.source(file)
            #expect(!text.contains("AVAudioEngine"), "\(file) uses AVAudioEngine")
            #expect(!text.contains("kAudioHardwarePropertyDefaultOutputDevice") || file == "LoopbackOutput.swift")
        }
        let output = try Self.source("LoopbackOutput.swift")
        #expect(output.contains("AudioDeviceCreateIOProcIDWithBlock(&proc, device.id"))
        #expect(output.contains("scope: kAudioObjectPropertyScopeInput"))
    }
}

/// Plays into the real loopback device. Opt-in: starting audio on the Mac can
/// make AirPods switch to it. SKYDIVE_AUDIO_DEVICE_TESTS=1 SkydiveKit/test.sh
struct LoopbackDeviceTests {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["SKYDIVE_AUDIO_DEVICE_TESTS"] == "1"
            && CoreAudioDevices.usableLoopback(uid: CoreAudioDevices.blackHole2chUID) != nil
    }

    @Test(.enabled(if: enabled)) func writesIntoBlackHoleOutputOnly() throws {
        let output = try LoopbackOutput(uid: CoreAudioDevices.blackHole2chUID)
        try output.start()
        defer { output.stop() }
        output.write([Float](repeating: 0.01, count: 9_600))
        Thread.sleep(forTimeInterval: 0.4)
        let stats = output.stats()
        #expect(stats.callbacks > 10)
        #expect(stats.framesPlayed >= Int(output.sampleRate * 0.2) - 64)
        #expect(output.bufferedSeconds == 0)
    }
}
