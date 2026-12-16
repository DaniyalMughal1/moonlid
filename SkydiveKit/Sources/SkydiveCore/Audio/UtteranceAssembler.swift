import Foundation

/// Collects one hold-to-talk utterance from the phone for transcription on
/// the Mac (Freefall's voice path). Only a press that ends with the button
/// being let go produces an utterance; anything partial or interrupted
/// (mute, route change, call, lock, disconnect, agent switch) is thrown
/// away. Audio is held in memory only, never written or replayed.
public struct UtteranceAssembler: Sendable {
    public struct Limits: Equatable, Sendable {
        /// 60 s of 20 ms frames.
        public var maxFrames = 3000
        /// Shorter than 0.3 s is a tap, not speech.
        public var minFrames = 15
        /// More missing than this and the transcript can't be trusted.
        public var maxMissingFraction = 0.2
        public init() {}
    }

    public enum Outcome: Equatable, Sendable {
        /// Frames in order; nil where a packet never arrived (decoder conceals it).
        case utterance(generation: UInt32, frames: [Data?])
        case discarded(String)
        case nothing
    }

    public let limits: Limits
    public private(set) var generation: UInt32?
    private var frames: [UInt32: Data] = [:]
    private var tooLong = false

    public init(limits: Limits = .init()) { self.limits = limits }

    public var isCollecting: Bool { generation != nil }
    public var frameCount: Int { frames.count }

    /// A new press. Anything still held from an earlier one is dropped.
    @discardableResult
    public mutating func begin(generation: UInt32, mode: TalkMode) -> Outcome {
        let previous = abandon("interrupted by a new start")
        guard mode == .holdToTalk else { return .discarded("Hands-free isn't available for local transcription yet; hold to talk") }
        self.generation = generation
        return previous
    }

    /// Returns false for packets that don't belong to the current press.
    @discardableResult
    public mutating func add(_ packet: MicPacket) -> Bool {
        guard let generation, packet.generation == generation, !packet.payload.isEmpty else { return false }
        guard frames[packet.sequence] == nil else { return false }
        guard packet.sequence < UInt32(limits.maxFrames) else {
            tooLong = true
            return false
        }
        frames[packet.sequence] = packet.payload
        return true
    }

    /// The press ended. Only `.released` yields an utterance.
    public mutating func finish(generation ended: UInt32, reason: PhoneMicStop) -> Outcome {
        guard let generation, ended == generation else { return .nothing }
        guard reason == .released else { return abandon(reason.message) }
        defer { reset() }
        if tooLong { return .discarded("Longer than \(limits.maxFrames / 50) s; say it in shorter parts") }
        guard let last = frames.keys.max(), frames.count >= limits.minFrames else { return .discarded("Too short to transcribe") }
        let span = Int(last) + 1
        let missing = span - frames.count
        if Double(missing) / Double(span) > limits.maxMissingFraction {
            return .discarded("Too much audio was lost on the way; try again")
        }
        return .utterance(generation: generation, frames: (0..<UInt32(span)).map { frames[$0] })
    }

    /// Drops whatever is held.
    @discardableResult
    public mutating func abandon(_ why: String) -> Outcome {
        guard generation != nil else { return .nothing }
        let hadAudio = !frames.isEmpty
        reset()
        return hadAudio ? .discarded(why) : .nothing
    }

    private mutating func reset() {
        generation = nil
        frames.removeAll()
        tooLong = false
    }
}
