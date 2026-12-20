import Foundation

/// Reorders and paces incoming 20 ms mic frames for playback into the Mac's
/// loopback device. Starts at 40 ms of buffering and grows by 20 ms per
/// underrun up to 80 ms. Packets that arrive too late, from an older
/// generation, or that would push latency past `maxLatency` are dropped:
/// stale speech is worse than a gap. Not thread-safe; callers serialize.
public struct JitterBuffer: Sendable {
    public struct Config: Sendable, Equatable {
        public var minDelay: TimeInterval = 0.040
        public var maxDelay: TimeInterval = 0.080
        public var step: TimeInterval = 0.020
        public var maxLatency: TimeInterval = 0.200
        public var frameDuration: TimeInterval = 0.020
        public init() {}
    }

    public enum Insert: Equatable, Sendable {
        case accepted
        case newGeneration
        case staleGeneration
        case late
        case duplicate
        case endOfStream
    }

    public enum Pull: Equatable, Sendable {
        case frame(MicPacket)
        /// A frame is missing in the middle: conceal (decoder PLC or silence).
        case conceal
        /// Not playing (prebuffering, idle, ended): write silence.
        case silence
    }

    public struct Stats: Equatable, Sendable {
        public var late = 0, staleGeneration = 0, duplicates = 0, trimmed = 0, underruns = 0, concealed = 0, played = 0
    }

    public let config: Config
    public private(set) var generation: UInt32?
    public private(set) var targetDelay: TimeInterval
    public private(set) var stats = Stats()
    /// One-hold Talk: the press whose pre-roll (held while the app started)
    /// may sit in the buffer, and how much. Bounded; other presses keep the
    /// normal limit, and it never survives into another generation.
    private var backlog: (generation: UInt32, seconds: TimeInterval)?
    public static let maximumBacklog: TimeInterval = 2.0
    private var frames: [UInt32: MicPacket] = [:]
    private var next: UInt32?
    private var playing = false
    private var ended = false

    public init(config: Config = .init()) {
        self.config = config
        self.targetDelay = config.minDelay
    }

    public var isPlaying: Bool { playing }
    public var bufferedFrames: Int { frames.count }

    private var span: Int {
        guard let lo = next ?? frames.keys.min(), let hi = frames.keys.max(), hi >= lo else { return frames.count }
        return Int(hi - lo) + 1
    }

    /// Clears everything, e.g. on mute, disconnect or a watchdog timeout.
    public mutating func reset() {
        frames.removeAll()
        next = nil
        playing = false
        ended = false
        generation = nil
        targetDelay = config.minDelay
    }

    @discardableResult
    public mutating func insert(_ packet: MicPacket) -> Insert {
        var result = Insert.accepted
        if let generation, packet.generation < generation {
            stats.staleGeneration += 1
            return .staleGeneration
        }
        if generation == nil || packet.generation > generation! {
            let had = generation != nil
            reset()
            generation = packet.generation
            if had { result = .newGeneration }
        }
        if packet.endOfStream {
            ended = true
            if packet.payload.isEmpty { return .endOfStream }
        }
        if let next, packet.sequence < next {
            stats.late += 1
            return .late
        }
        if frames[packet.sequence] != nil {
            stats.duplicates += 1
            return .duplicate
        }
        frames[packet.sequence] = packet
        trimToMaxLatency()
        return result
    }

    /// Called once per 20 ms of output.
    public mutating func pull() -> Pull {
        if !playing {
            guard !frames.isEmpty else { return .silence }
            let buffered = Double(span) * config.frameDuration
            guard buffered >= targetDelay || ended else { return .silence }
            playing = true
            if next == nil { next = frames.keys.min() }
        }
        trimToMaxLatency()
        guard let current = next else { return .silence }
        if let frame = frames.removeValue(forKey: current) {
            next = current &+ 1
            stats.played += 1
            return .frame(frame)
        }
        if frames.isEmpty {
            playing = false
            if ended {
                ended = false
            } else {
                stats.underruns += 1
                targetDelay = min(config.maxDelay, targetDelay + config.step)
            }
            return .silence
        }
        // Gap: skip the missing frame.
        next = current &+ 1
        stats.concealed += 1
        return .conceal
    }

    /// Lets `generation`'s pre-roll (`seconds` of audio, bounded) play in full
    /// instead of being trimmed as stale: the first words are kept, at the
    /// cost of that much extra latency for this one press.
    public mutating func allowBacklog(_ seconds: TimeInterval, forGeneration generation: UInt32) {
        backlog = (generation, min(max(0, seconds), Self.maximumBacklog))
    }

    private var maxLatency: TimeInterval {
        guard let backlog, backlog.generation == generation else { return config.maxLatency }
        return config.maxLatency + backlog.seconds
    }

    private mutating func trimToMaxLatency() {
        let limit = Int((maxLatency / config.frameDuration).rounded())
        while span > limit, let lowest = frames.keys.min() {
            if let n = next, n < lowest {
                next = lowest
                continue
            }
            frames.removeValue(forKey: lowest)
            next = lowest &+ 1
            stats.trimmed += 1
        }
    }
}
