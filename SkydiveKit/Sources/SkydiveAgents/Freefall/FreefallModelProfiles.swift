import Foundation
import SkydiveCore

/// What Skydive Remote knows about a local model as Freefall's planner, so
/// Freefall reads its clicks the way the model writes them.
public struct FreefallModelProfile: Equatable, Sendable {
    /// Freefall's own coordinate settings (its `coordinate_space`).
    public enum CoordinateSpace: String, Sendable {
        /// Freefall decides (pixels for every Ollama model).
        case auto
        /// Pixels in the screenshot Freefall sends.
        case pixels
        /// Freefall's 0–1000 grid, converted to the screenshot by Freefall.
        case norm1000

        public var label: String {
            switch self {
            case .auto: "Freefall's default"
            case .pixels: "pixels"
            case .norm1000: "a 0–1000 grid"
            }
        }
    }

    public var coordinateSpace: CoordinateSpace
    /// A build that keeps thinking even when Freefall asks it not to, so it
    /// often runs out of reply before it writes a command.
    public var thinkingOnly: Bool
    /// Shown next to the model in Settings.
    public var note: String?

    /// By model name only (`family:tag`, any registry or namespace before it).
    public static func profile(for model: String) -> FreefallModelProfile {
        let name = model.lowercased()
        let base = name.split(separator: "/").last.map(String.init) ?? name
        let family = base.split(separator: ":", maxSplits: 1).first.map(String.init) ?? base

        // Qwen3-VL points on a 0–1000 grid (measured: its clicks land on the
        // target only when read on the grid; scripts/bench-freefall-model.py).
        if family == "qwen3-vl" || family.hasPrefix("qwen3-vl-") {
            let thinking = !base.contains("instruct")
            return FreefallModelProfile(
                coordinateSpace: .norm1000, thinkingOnly: thinking,
                note: thinking
                    ? "Thinking build: it keeps thinking even when Freefall asks it not to, and often sends no command. Prefer the instruct build."
                    : "Clicks read on a 0–1000 grid.")
        }
        // Qwen2.5-VL writes absolute pixels of the image it was given.
        if family.hasPrefix("qwen2.5vl") || family.hasPrefix("qwen2.5-vl") {
            return FreefallModelProfile(coordinateSpace: .pixels, thinkingOnly: false, note: nil)
        }
        // Gemini models point on the same grid; Freefall's own rule, kept for local copies.
        if name.contains("gemini") {
            return FreefallModelProfile(coordinateSpace: .norm1000, thinkingOnly: false, note: nil)
        }
        return FreefallModelProfile(coordinateSpace: .auto, thinkingOnly: false, note: nil)
    }
}

/// A model's measured reliability as Freefall's planner, tied to the exact
/// weights (digest). Measured with `scripts/bench-freefall-model.py` in the
/// coordinate space the profile picks.
public struct FreefallReliabilityRecord: Equatable, Sendable {
    public var model: String
    public var digest: String
    public var coordinateSpace: FreefallModelProfile.CoordinateSpace
    public var passed: Int
    public var runs: Int
    public var measured: String

    public var rate: Double { runs > 0 ? Double(passed) / Double(runs) : 0 }
}

/// Live (Freefall acting on your apps) stays off until the exact model has
/// shown it's reliable. Until then Freefall runs in Dry run only.
public enum FreefallReliability {
    /// Share of benchmark runs that must land on the right target.
    public static let threshold = 0.9
    /// Fewer runs than this doesn't establish anything.
    public static let minimumRuns = 32

    /// Measurements on this project's Mac: the benchmark's held-out set
    /// (`--set heldout --repeat 4`), the cases no prompt change was tuned on,
    /// with the app's own planner turn (FreefallPlannerShim included).
    /// The tuned set isn't recorded here: it was used to choose those changes,
    /// so it overstates. None meets the bar yet.
    public static let records: [FreefallReliabilityRecord] = [
        // Ollama 0.40.22. Spends its reply thinking and runs out before a
        // command in most runs (tuned set: 5 of 32).
        FreefallReliabilityRecord(model: "qwen3-vl:4b",
                                  digest: "a1b29c246319cdcb1f3842f36d29f198f737c0cf516ba1bcba34b1b974e87980",
                                  coordinateSpace: .norm1000, passed: 3, runs: 32, measured: "2026-12-16"),
        // Ollama 0.40.22: 88%, below the bar. All four misses are one case
        // ("Find the word budget in this document" typed the word instead of
        // pressing Command-F first).
        // Tuned set: 32 of 32.
        FreefallReliabilityRecord(model: "qwen3-vl:4b-instruct",
                                  digest: "84f7ed8042fa7cdbd902f7dcb7d0370e032095047cc3244179f263b77b5bc318",
                                  coordinateSpace: .norm1000, passed: 28, runs: 32, measured: "2026-12-16"),
    ]

    public enum Verdict: Equatable, Sendable {
        case allowed(FreefallReliabilityRecord)
        case refused(String)

        public var isAllowed: Bool { if case .allowed = self { true } else { false } }
        public var reason: String? { if case .refused(let why) = self { why } else { nil } }
    }

    /// Whether Live may be used with this planner and these exact weights.
    public static func verdict(for planner: FreefallSettings.Planner?, digest: String?,
                               records: [FreefallReliabilityRecord] = records) -> Verdict {
        switch planner {
        case nil:
            return .refused("Choose a model first")
        case .demo:
            return .refused("The demo only runs as a dry run")
        case .cloud:
            return .refused("Live stays off until a model has passed Moonlid's reliability check")
        case .local(let model):
            guard let digest, !digest.isEmpty else {
                return .refused("Live stays off until \(model) is installed and checked")
            }
            let space = FreefallModelProfile.profile(for: model).coordinateSpace
            let mine = records.filter { $0.model == model && $0.digest == digest && $0.coordinateSpace == space }
            guard let best = mine.max(by: { $0.rate < $1.rate }) else {
                return .refused("Live stays off: \(model) hasn't been through the reliability check")
            }
            guard best.runs >= minimumRuns, best.rate >= threshold else {
                let needed = Int((threshold * Double(max(best.runs, minimumRuns))).rounded(.up))
                return .refused("Live stays off: \(model) landed \(best.passed) of \(best.runs) checks (needs \(needed) of \(max(best.runs, minimumRuns)))")
            }
            return .allowed(best)
        }
    }
}
