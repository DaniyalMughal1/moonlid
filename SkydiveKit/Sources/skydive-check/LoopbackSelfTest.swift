@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import os
import SkydiveAudioCodec
import SkydiveCore
import SkydiveMac

/// Records the loopback device's input (what Skydive hears) through an
/// input-only IOProc. Needs Microphone access for whoever runs this tool.
final class LoopbackRecorder: @unchecked Sendable {
    private let deviceID: AudioDeviceID
    private var procID: AudioDeviceIOProcID?
    private let lock = OSAllocatedUnfairLock()
    private var storage: UnsafeMutablePointer<Float>
    private var count = 0
    private let capacity: Int
    let sampleRate: Double

    init(device: AudioDevice, seconds: Double) throws {
        deviceID = device.id
        sampleRate = CoreAudioDevices.nominalSampleRate(device.id) ?? 48_000
        capacity = Int(sampleRate * seconds)
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device.id, nil) { [unowned self] _, input, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let first = list.first, let data = first.mData?.assumingMemoryBound(to: Float.self) else { return }
            let channels = Int(max(first.mNumberChannels, 1))
            let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            self.lock.withLockUnchecked {
                let n = min(frames, self.capacity - self.count)
                for frame in 0..<n { self.storage[self.count + frame] = data[frame * channels] }
                self.count += n
            }
        }
        guard status == noErr, let proc else { throw LoopbackOutput.OutputError.coreAudio("record", status) }
        procID = proc
        _ = CoreAudioDevices.switchOffStreams(device: device.id, proc: proc, scope: kAudioObjectPropertyScopeOutput)
    }

    func start() { if let procID { AudioDeviceStart(deviceID, procID) } }

    func stop() -> [Float] {
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        procID = nil
        return lock.withLockUnchecked { Array(UnsafeBufferPointer(start: storage, count: count)) }
    }

    deinit { storage.deallocate() }
}

enum SignalCompare {
    struct Result {
        var latencyMs: Double
        var correlation: Double
        var envelopeCorrelation: Double
        var dropouts: Int
        var windows: Int
        var slips: Int
        var recordedPeak: Float
    }

    static func rms(_ x: ArraySlice<Float>) -> Double {
        guard !x.isEmpty else { return 0 }
        return (x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count)).squareRoot()
    }

    static func envelope(_ x: [Float], window: Int) -> [Double] {
        stride(from: 0, to: x.count - window, by: window).map { rms(x[$0..<$0 + window]) }
    }

    static func correlation(_ a: ArraySlice<Double>, _ b: ArraySlice<Double>) -> Double {
        let n = min(a.count, b.count)
        guard n > 1 else { return 0 }
        let a = Array(a.prefix(n)), b = Array(b.prefix(n))
        let ma = a.reduce(0, +) / Double(n), mb = b.reduce(0, +) / Double(n)
        var num = 0.0, da = 0.0, db = 0.0
        for i in 0..<n {
            num += (a[i] - ma) * (b[i] - mb)
            da += (a[i] - ma) * (a[i] - ma)
            db += (b[i] - mb) * (b[i] - mb)
        }
        return da > 0 && db > 0 ? num / (da * db).squareRoot() : 0
    }

    static func dot(_ a: UnsafeBufferPointer<Double>, _ aStart: Int, _ b: UnsafeBufferPointer<Double>, _ bStart: Int, _ n: Int) -> Double {
        var num = 0.0, da = 0.0, db = 0.0
        for i in 0..<n {
            let x = a[aStart + i], y = b[bStart + i]
            num += x * y; da += x * x; db += y * y
        }
        return da > 0 && db > 0 ? num / (da * db).squareRoot() : 0
    }

    /// Best offset of `ref[refStart..<refStart+n]` in `rec`, searching `around ± radius`.
    static func align(_ ref: UnsafeBufferPointer<Double>, _ refStart: Int, _ n: Int, in rec: UnsafeBufferPointer<Double>,
                      around: Int, radius: Int) -> (offset: Int, score: Double) {
        var best = (offset: around, score: -2.0)
        for offset in max(0, around - radius)...max(0, around + radius) where offset + n <= rec.count {
            let c = dot(ref, refStart, rec, offset, n)
            if c > best.score { best = (offset, c) }
        }
        return best
    }

    /// Finds `reference` inside `recorded` (both at 48 kHz) and compares them.
    /// Timing slips: 100 ms stretches whose own best alignment differs from the whole's.
    static func compare(reference: [Float], recorded: [Float], rate: Double) -> Result {
        let ms = Int(rate / 1_000)
        let refEnv = envelope(reference, window: ms)
        let recEnv = envelope(recorded, window: ms)
        var bestLag = 0, best = -2.0
        for lag in 0..<max(1, min(1_500, recEnv.count - refEnv.count)) {
            let c = correlation(refEnv[...], recEnv[lag...])
            if c > best { best = c; bestLag = lag }
        }
        let ref = reference.map(Double.init), rec = recorded.map(Double.init)
        return ref.withUnsafeBufferPointer { ref in
            rec.withUnsafeBufferPointer { rec in
                // Whole-signal alignment to the sample, within ±10 ms of the envelope match.
                let span = min(ref.count, rec.count - bestLag * ms - 10 * ms)
                let whole = align(ref, 0, max(span, 1), in: rec, around: bestLag * ms, radius: 10 * ms)
                // Per stretch: does each 100 ms of loud reference sit at the same offset?
                var slips = 0
                for start in stride(from: 0, to: ref.count - 4_800, by: 4_800) {
                    guard rms(reference[start..<start + 4_800]) > 0.02 else { continue }
                    let local = align(ref, start, 4_800, in: rec, around: whole.offset + start, radius: 25 * ms)
                    if abs(local.offset - (whole.offset + start)) > 1 { slips += 1 }
                }
                // 20 ms windows where the reference is loud but the recording isn't.
                let frame = 960
                var dropouts = 0, windows = 0
                for start in stride(from: 0, to: reference.count - frame, by: frame) {
                    let r = rms(reference[start..<start + frame])
                    guard r > 0.02 else { continue }
                    windows += 1
                    let at = whole.offset + start
                    let got = at + frame <= recorded.count ? rms(recorded[at..<at + frame]) : 0
                    if got < 0.25 * r { dropouts += 1 }
                }
                return Result(latencyMs: Double(whole.offset) / rate * 1_000, correlation: whole.score, envelopeCorrelation: best,
                              dropouts: dropouts, windows: windows, slips: slips,
                              recordedPeak: recorded.reduce(0) { max($0, abs($1)) })
            }
        }
    }
}

/// Ten tone bursts: no words, so nothing listening on the loopback input hears speech.
func toneBursts(rate: Double = 48_000) -> [Float] {
    var signal: [Float] = []
    for frequency in [300.0, 450, 600, 800, 1_000, 1_300, 1_700, 2_200, 2_800, 3_400] {
        let n = Int(0.18 * rate)
        for k in 0..<n {
            let envelope = sin(Double.pi * Double(k) / Double(n))
            signal.append(Float(0.3 * envelope * sin(2 * Double.pi * frequency * Double(k) / rate)))
        }
        signal += [Float](repeating: 0, count: Int(0.12 * rate))
    }
    return signal
}

/// The phone's side, offline: 24 kHz capture (as over Bluetooth), framed to
/// 48 kHz 20 ms, Opus at 24 kbps, wrapped as mic packets.
func phonePackets(_ signal: [Float]) throws -> [MicPacket] {
    guard let down = MonoResampler(from: 48_000, to: 24_000),
          let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)
    else { throw LoopbackOutput.OutputError.unsupportedFormat("24 kHz") }
    let captured = down.process(signal + [Float](repeating: 0, count: 9_600))
    let accumulator = FrameAccumulator()
    let encoder = try OpusFrameEncoder()
    var packets: [MicPacket] = []
    for start in stride(from: 0, to: captured.count, by: 480) {
        let chunk = Array(captured[start..<min(start + 480, captured.count)])
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480) else { continue }
        buffer.frameLength = AVAudioFrameCount(chunk.count)
        chunk.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: chunk.count) }
        for frame in try accumulator.append(buffer) {
            guard let payload = try encoder.encode(frame) else { continue }
            let sequence = UInt32(packets.count)
            packets.append(MicPacket(generation: 1, sequence: sequence, timestamp: UInt64(sequence) * 960, payload: payload))
        }
    }
    if var last = packets.popLast() {
        last.endOfStream = true
        packets.append(last)
    }
    return packets
}

/// What the Mac should produce from those packets: decoded in order.
func decodedReference(_ packets: [MicPacket]) throws -> [Float] {
    let decoder = try OpusFrameDecoder()
    return try packets.flatMap { try decoder.decode($0.payload) }
}

func loopbackSelfTest(uid: String, jitterMs: Int) throws -> Bool {
    guard let device = CoreAudioDevices.usableLoopback(uid: uid) else {
        print("No usable loopback device with UID \(uid). Run `skydive-check devices`.")
        return false
    }
    let outputBefore = CoreAudioDevices.defaultOutput()?.name ?? "none"
    print("Loopback self-test on \(device.name): tone bursts only, no speech. Default output: \(outputBefore).")
    let signal = toneBursts()
    let packets = try phonePackets(signal)
    let reference = try decodedReference(packets)
    var passed = true

    // 1. Live speech path: packets paced like the network → player → loopback output.
    do {
        let recorder = try LoopbackRecorder(device: device, seconds: 8)
        let player = LoopbackMicPlayer(deviceUID: uid)
        try player.start()
        recorder.start()
        Thread.sleep(forTimeInterval: 0.3)
        var rng: UInt64 = 0x5eed
        let begin = Date()
        let due = packets.indices.map { index -> Double in
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Double(index) * 0.020 + (jitterMs > 0 ? Double((rng >> 33) % UInt64(jitterMs * 1_000)) / 1_000_000 : 0)
        }
        for index in due.indices.sorted(by: { due[$0] < due[$1] }) {
            let wait = due[index] - Date().timeIntervalSince(begin)
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            player.receive(packets[index])
        }
        Thread.sleep(forTimeInterval: 0.5)
        let report = player.report()
        Thread.sleep(forTimeInterval: 1.2)
        let stoppedAfterIdle = !player.report().outputRunning
        player.stop()
        let recorded = recorder.stop()
        let result = SignalCompare.compare(reference: reference, recorded: recorded, rate: recorder.sampleRate)
        let ok = result.correlation > 0.95 && result.dropouts == 0 && result.slips == 0 && report.jitter.played == packets.count && stoppedAfterIdle
        passed = passed && ok
        print(String(format: "  live path (jitter %d ms): correlation %.3f, envelope %.3f, dropouts %d of %d, timing slips %d, latency %.0f ms from first packet",
                     jitterMs, result.correlation, result.envelopeCorrelation, result.dropouts, result.windows, result.slips, result.latencyMs - 300))
        print("    packets \(packets.count) played \(report.jitter.played) concealed \(report.jitter.concealed) underruns \(report.jitter.underruns) "
              + "deviceMs \(report.playedMs) silenceMs \(report.paddedMs) dropped \(report.output.framesDropped) "
              + "rate \(Int(report.sampleRate)) stoppedAfterIdle \(stoppedAfterIdle) → \(ok ? "PASS" : "FAIL")")
    }

    // 2. Test phrase path: the same output, fed directly.
    do {
        let recorder = try LoopbackRecorder(device: device, seconds: 6)
        recorder.start()
        Thread.sleep(forTimeInterval: 0.2)
        try LoopbackPhrasePlayer.playBlocking(uid: uid, samples: signal)
        let recorded = recorder.stop()
        let result = SignalCompare.compare(reference: signal, recorded: recorded, rate: recorder.sampleRate)
        let ok = result.correlation > 0.98 && result.dropouts == 0 && result.slips == 0
        passed = passed && ok
        print(String(format: "  test-phrase path: correlation %.3f, dropouts %d of %d, timing slips %d, peak %.2f → %@",
                     result.correlation, result.dropouts, result.windows, result.slips, result.recordedPeak, ok ? "PASS" : "FAIL"))
    }
    let outputAfter = CoreAudioDevices.defaultOutput()?.name ?? "none"
    print("Default output after: \(outputAfter)\(outputAfter == outputBefore ? " (unchanged)" : " (CHANGED during the test)").")
    return passed
}
