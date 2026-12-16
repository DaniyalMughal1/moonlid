import Foundation

/// Tells "the microphone delivers nothing" apart from "the person hasn't spoken yet".
///
/// Three seconds into a live press it looks at what the capture delivered: no
/// buffers at all (the route is open but dead), or only buffers that never
/// rise above the noise floor any real microphone picks up (AirPods that are
/// connected but not in the ears, or a muted input). Either way the tray says
/// so and offers Try Again. Levels only: no audio is kept.
public struct MicSilenceCheck: Equatable, Sendable {
    public enum Verdict: Equatable, Sendable {
        /// Still inside the first seconds, or not running.
        case undecided
        case hearing
        /// Buffers arrive but every peak is below `quietPeak`.
        case silent
        /// No buffers at all.
        case noAudio
    }

    public static let window: TimeInterval = 3
    /// Linear peak (0...1). A worn AirPods mic in a quiet room still peaks well above this (~0.01+).
    public static let quietPeak: Float = 0.003

    public private(set) var startedAt: Date?
    public private(set) var buffers = 0
    public private(set) var loudest: Float = 0

    public init() {}

    public mutating func begin(at date: Date) {
        startedAt = date
        buffers = 0
        loudest = 0
    }

    public mutating func observe(peak: Float) {
        guard startedAt != nil else { return }
        buffers += 1
        loudest = max(loudest, peak)
    }

    public mutating func end() { startedAt = nil }

    public func verdict(now: Date) -> Verdict {
        guard let startedAt else { return .undecided }
        if loudest >= Self.quietPeak { return .hearing }
        guard now.timeIntervalSince(startedAt) >= Self.window else { return .undecided }
        return buffers == 0 ? .noAudio : .silent
    }

    public static func message(_ verdict: Verdict, input: String?) -> String? {
        let name = input ?? "the microphone"
        switch verdict {
        case .noAudio: return "No audio is coming from \(name). Tap Try Again; if it repeats, reconnect the AirPods to this iPhone."
        case .silent: return "\(name) sends silence. Check the AirPods are in your ears and not muted, then Try Again."
        case .undecided, .hearing: return nil
        }
    }
}
