import Foundation
import os
import SkydiveAudioCodec
import SkydiveCore

/// Counts for one stretch of live speech. No audio, no words.
public struct LoopbackMicReport: Equatable, Sendable {
    public var deviceName: String
    public var sampleRate: Double
    public var outputRunning: Bool
    public var jitter: JitterBuffer.Stats
    public var output: LoopbackOutputStats
    public var problem: String?

    /// Milliseconds of queued speech the device played, and of silence it was given while running.
    public var playedMs: Int { Int(Double(output.framesPlayed) / max(sampleRate, 1) * 1000) }
    public var paddedMs: Int { Int(Double(output.framesPadded) / max(sampleRate, 1) * 1000) }

    public static func - (lhs: Self, rhs: Self) -> Self {
        var out = lhs
        out.jitter.late -= rhs.jitter.late
        out.jitter.staleGeneration -= rhs.jitter.staleGeneration
        out.jitter.duplicates -= rhs.jitter.duplicates
        out.jitter.trimmed -= rhs.jitter.trimmed
        out.jitter.underruns -= rhs.jitter.underruns
        out.jitter.concealed -= rhs.jitter.concealed
        out.jitter.played -= rhs.jitter.played
        out.output = lhs.output - rhs.output
        return out
    }
}

/// When to take the next 20 ms frame from the jitter buffer, and when to
/// stop the device. The jitter buffer is the only network cushion: it must
/// be pulled once per 20 ms the device actually plays, never ahead, or it
/// runs dry and re-buffers while audio is still queued.
public struct LoopbackPlayout: Equatable, Sendable {
    public static let frameSeconds = 0.020
    public static let pumpSeconds = 0.005
    /// Stop the device this long after the last real audio was queued.
    public static let idleStopSeconds = 1.0

    /// Pull while less than this is queued for the device.
    public let lead: Double
    /// Queue `lead` of silence before audio when playback (re)starts, so the
    /// device's lead doesn't eat into the jitter buffer's cushion.
    let prerollOnRestart: Bool

    public init(deviceCycleSeconds: Double) {
        lead = max(Self.frameSeconds, deviceCycleSeconds + Self.pumpSeconds + 0.002)
        prerollOnRestart = true
    }

    init(lead: Double, prerollOnRestart: Bool = true) {
        self.lead = lead
        self.prerollOnRestart = prerollOnRestart
    }

    public enum Step: Equatable, Sendable {
        case silence(seconds: Double)
        case frame(MicPacket)
        case conceal
    }

    /// One pump: what to queue for the device, in order, given how much it still has.
    public func steps(from jitter: inout JitterBuffer, queuedSeconds: Double, maxSteps: Int = 8) -> [Step] {
        var queued = queuedSeconds
        var out: [Step] = []
        while queued < lead, out.count < maxSteps {
            switch jitter.pull() {
            case .frame(let packet):
                if prerollOnRestart, queued < 0.001 {
                    out.append(.silence(seconds: lead))
                    queued += lead
                }
                out.append(.frame(packet))
                queued += Self.frameSeconds
            case .conceal:
                out.append(.conceal)
                queued += Self.frameSeconds
            case .silence:
                return out
            }
        }
        return out
    }

    public static func shouldStop(running: Bool, queuedSeconds: Double, secondsSinceAudio: Double) -> Bool {
        running && queuedSeconds <= 0 && secondsSinceAudio >= idleStopSeconds
    }
}

/// Plays phone microphone frames into the loopback device (BlackHole) by
/// UID, never the system output, and never anything else: it doesn't follow
/// the default output when macOS changes it.
///
/// The device plays only while there is speech: it starts with the first
/// decoded audio, not when a press begins, and stops when the press is
/// silenced or a second after the last audio. macOS tells Bluetooth whenever
/// any app starts audio and AirPods may then switch to the Mac, so the Mac
/// starts only once the phone's AirPods microphone is already in use, and
/// doesn't keep playing while the AirPods sit idle.
/// Everything stays in memory; nothing is logged, kept or replayed.
public final class LoopbackMicPlayer: @unchecked Sendable {
    public typealias PlayerError = LoopbackOutput.OutputError

    /// How much decoded audio to keep ahead of the device, on top of the jitter buffer.
    static let leadSeconds = 0.06

    public let deviceUID: String
    private let queue = DispatchQueue(label: "SkydiveRemote.loopback", qos: .userInteractive)
    private var output: LoopbackOutput?
    private var tick: DispatchSourceTimer?
    private var jitter = JitterBuffer()
    private var decoder: OpusFrameDecoder?
    private var decoderGeneration: UInt32?
    private var problem: String?
    private var playout = LoopbackPlayout(deviceCycleSeconds: 512 / 48_000)
    private var lastAudioAt = Date.distantPast
    private let levelState = OSAllocatedUnfairLock(initialState: Float(0))

    /// Peak of the audio the loopback device actually took, over the last ~100 ms.
    public var level: Float { levelState.withLock { $0 } }

    public init(deviceUID: String) {
        self.deviceUID = deviceUID
    }

    /// Checks the device and prepares output-only playback. Nothing plays yet.
    public func start() throws {
        let prepared = try LoopbackOutput(uid: deviceUID)
        queue.sync {
            output = prepared
            playout = LoopbackPlayout(deviceCycleSeconds: prepared.cycleSeconds)
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.pump() }
        timer.resume()
        tick = timer
        SkydiveLog.audio.info("loopback player ready on \(prepared.device.name, privacy: .public) at \(Int(prepared.sampleRate)) Hz")
    }

    public func stop() {
        tick?.cancel()
        tick = nil
        queue.sync {
            output?.stop()
            output = nil
            jitter.reset()
            decoder = nil
            decoderGeneration = nil
        }
        levelState.withLock { $0 = 0 }
    }

    /// Hands a packet already accepted by `MacMicGate`.
    public func receive(_ packet: MicPacket) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.decoderGeneration != packet.generation {
                self.decoder = try? OpusFrameDecoder()
                self.decoderGeneration = packet.generation
            }
            self.jitter.insert(packet)
        }
    }

    /// Silences the feed at once: empties the jitter buffer and what's queued, and stops the device.
    public func silence(_ reason: String = "silenced") {
        queue.async { [weak self] in
            guard let self else { return }
            self.jitter.reset()
            self.decoder = nil
            self.decoderGeneration = nil
            self.output?.clear()
            self.stopOutput(reason: reason)
            self.levelState.withLock { $0 = 0 }
        }
    }

    public func report() -> LoopbackMicReport {
        queue.sync {
            LoopbackMicReport(deviceName: output?.device.name ?? deviceUID, sampleRate: output?.sampleRate ?? LoopbackOutput.inputSampleRate,
                              outputRunning: output?.isRunning ?? false, jitter: jitter.stats,
                              output: output?.stats() ?? LoopbackOutputStats(), problem: problem)
        }
    }

    private func pump() {
        guard var output else { return }
        if output.needsRebuild {
            // The device's rate or layout changed (or it went away): start over on its current format.
            let wasRunning = output.isRunning
            output.stop()
            self.output = nil
            guard let fresh = try? LoopbackOutput(uid: deviceUID) else {
                problem = "The loopback device changed or disappeared."
                return
            }
            if wasRunning { try? fresh.start() }
            self.output = fresh
            playout = LoopbackPlayout(deviceCycleSeconds: fresh.cycleSeconds)
            output = fresh
        }
        let peak = output.takePeak()
        levelState.withLock { $0 = max(peak, $0 * 0.85) }
        for step in playout.steps(from: &jitter, queuedSeconds: output.bufferedSeconds) {
            switch step {
            case .silence(let seconds):
                output.write([Float](repeating: 0, count: Int(seconds * LoopbackOutput.inputSampleRate)))
            case .frame(let packet):
                let samples = (try? decoder?.decode(packet.payload)) ?? []
                guard !samples.isEmpty else { continue }
                startIfNeeded(output)
                output.write(samples)
                lastAudioAt = Date()
            case .conceal:
                guard output.isRunning, let filler = decoder?.conceal() else { continue }
                output.write(filler)
            }
        }
        if LoopbackPlayout.shouldStop(running: output.isRunning, queuedSeconds: output.bufferedSeconds,
                                      secondsSinceAudio: Date().timeIntervalSince(lastAudioAt)) {
            stopOutput(reason: "idle")
        }
    }

    private func stopOutput(reason: String) {
        guard let output, output.isRunning else { return }
        output.stop()
        output.clear()
        SkydiveLog.audio.info("loopback playback stopped (\(reason, privacy: .public))")
    }

    private func startIfNeeded(_ output: LoopbackOutput) {
        guard !output.isRunning else { return }
        do {
            try output.start()
            problem = nil
            SkydiveLog.audio.info("loopback playback started on \(output.device.name, privacy: .public)")
        } catch {
            problem = error.localizedDescription
        }
    }
}
