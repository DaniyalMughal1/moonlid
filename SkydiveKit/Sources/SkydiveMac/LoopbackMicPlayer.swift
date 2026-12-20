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
    /// Queue only. Asleep (`pumpIdle`) while nothing plays and nothing waits; a frame wakes it.
    private var tick: DispatchSourceTimer?
    private var pumpIdle = false
    private var jitter = JitterBuffer()
    private var decoder: OpusFrameDecoder?
    private var decoderGeneration: UInt32?
    private var problem: String?
    private var playout = LoopbackPlayout(deviceCycleSeconds: 512 / 48_000)
    private var lastAudioAt = Date.distantPast
    private let levelState = OSAllocatedUnfairLock(initialState: Float(0))
    /// The press whose frames may come straight from the network queue (`receiveRouted`).
    private let route = OSAllocatedUnfairLock<Route?>(initialState: nil)

    private struct Route: Equatable, Sendable {
        let session: String
        let generation: UInt32
    }

    /// Peak of the audio the loopback device actually took, over the last ~100 ms.
    public var level: Float { levelState.withLock { $0 } }

    public init(deviceUID: String) {
        self.deviceUID = deviceUID
    }

    /// Checks the device and prepares output-only playback. Nothing plays yet.
    public func start() throws {
        let prepared = try LoopbackOutput(uid: deviceUID)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.pump() }
        queue.sync {
            output = prepared
            playout = LoopbackPlayout(deviceCycleSeconds: prepared.cycleSeconds)
            tick = timer
            pumpIdle = false
            timer.schedule(deadline: .now(), repeating: Self.pumpInterval, leeway: .milliseconds(1))
            timer.resume()
        }
        SkydiveLog.audio.info("loopback player ready on \(prepared.device.name, privacy: .public) at \(Int(prepared.sampleRate)) Hz")
    }

    public func stop() {
        closeRoute()
        queue.sync {
            tick?.cancel()
            tick = nil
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
        enqueue(packet)
    }

    /// The main actor is playing `generation` from `session`: its next frames may come
    /// straight from the network queue, without waiting behind the main thread.
    public func openRoute(session: String, generation: UInt32) {
        route.withLock { $0 = Route(session: session, generation: generation) }
    }

    /// Frames go through the main actor again (it decides again what each one is for).
    public func closeRoute() {
        route.withLock { $0 = nil }
    }

    /// From the network queue: plays the frame if its press is routed here (never an end of
    /// stream). False otherwise: the caller hands it to the main actor as before.
    public func receiveRouted(_ packet: MicPacket, session: String) -> Bool {
        guard !packet.endOfStream else { return false }
        return route.withLock { open in
            guard open == Route(session: session, generation: packet.generation) else { return false }
            enqueue(packet)
            return true
        }
    }

    private func enqueue(_ packet: MicPacket) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.decoderGeneration != packet.generation {
                self.decoder = try? OpusFrameDecoder()
                self.decoderGeneration = packet.generation
            }
            self.jitter.insert(packet)
            self.wakePump()
        }
    }

    /// One-hold Talk: the pre-roll for `generation` follows, in order, all at
    /// once. Let it play in full rather than trim it (bounded).
    public func receivePreRoll(_ packets: [MicPacket]) {
        guard let first = packets.first else { return }
        let seconds = Double(packets.count) * 0.020
        queue.async { [weak self] in
            guard let self else { return }
            if self.decoderGeneration != first.generation {
                self.decoder = try? OpusFrameDecoder()
                self.decoderGeneration = first.generation
            }
            self.jitter.allowBacklog(seconds, forGeneration: first.generation)
            for packet in packets { self.jitter.insert(packet) }
            self.wakePump()
        }
    }

    /// Silences the feed at once: empties the jitter buffer and what's queued, and stops the
    /// device. Closes the route in the same step, so no routed frame lands after it.
    public func silence(_ reason: String = "silenced") {
        route.withLock { open in
            open = nil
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
    }

    /// Seconds of speech received but not yet played: what the jitter buffer holds plus what
    /// the device still has queued. Packets handed over before this call are counted.
    public func pendingSeconds() -> TimeInterval {
        queue.sync { Double(jitter.bufferedFrames) * LoopbackPlayout.frameSeconds + (output?.bufferedSeconds ?? 0) }
    }

    public func report() -> LoopbackMicReport {
        queue.sync {
            LoopbackMicReport(deviceName: output?.device.name ?? deviceUID, sampleRate: output?.sampleRate ?? LoopbackOutput.inputSampleRate,
                              outputRunning: output?.isRunning ?? false, jitter: jitter.stats,
                              output: output?.stats() ?? LoopbackOutputStats(), problem: problem)
        }
    }

    static let pumpInterval = DispatchTimeInterval.milliseconds(Int(LoopbackPlayout.pumpSeconds * 1000))

    /// Queue only. The pump was asleep and a frame arrived: back to every 5 ms.
    private func wakePump() {
        guard pumpIdle, let tick else { return }
        pumpIdle = false
        tick.schedule(deadline: .now(), repeating: Self.pumpInterval, leeway: .milliseconds(1))
    }

    /// Queue only. Nothing is playing and nothing is waiting (the device stops a second after
    /// the last audio): stop waking 200 times a second until the next frame.
    private func sleepPumpIfIdle() {
        guard !pumpIdle, output?.isRunning != true, jitter.bufferedFrames == 0, let tick else { return }
        pumpIdle = true
        levelState.withLock { $0 = 0 }
        tick.schedule(deadline: .distantFuture, repeating: .never)
    }

    private func pump() {
        defer { sleepPumpIfIdle() }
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

/// The Mac's current loopback player, for the network queue: a phone's frames for a press
/// that is already playing go straight to it (`LoopbackMicPlayer.receiveRouted`). Anything
/// else, and every frame while no route is open, goes through the main actor as before.
public final class LoopbackMicRoute: Sendable {
    private let player = OSAllocatedUnfairLock<LoopbackMicPlayer?>(initialState: nil)

    public init() {}

    public func set(_ current: LoopbackMicPlayer?) {
        player.withLock { $0 = current }
    }

    /// From the network queue, for a `skydiveMic` message of `session`. True when it was played.
    public func play(_ message: [String: Any], session: String) -> Bool {
        guard let current = player.withLock({ $0 }), let packet = SkydiveEnvelope.micPacket(message) else { return false }
        return current.receiveRouted(packet, session: session)
    }
}
