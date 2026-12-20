import Foundation

// Skydive's own microphone control, read and pressed through macOS
// Accessibility for the Skydive profile only. Labels are English hints:
// anything Moonlid doesn't recognize is an unknown state, never a guess.
// Only button roles and their accessibility labels are compared; text,
// values and conversation content are never read, stored or logged.

/// OpenAI's Skydive on this Mac, as Moonlid identifies it. Identity only.
public enum SkydiveApp {
    /// The standalone Skydive app that ChatGPT launches (verified installed:
    /// 26.1214, in the owner's ~/.codex/skydive). Its launcher panel and
    /// microphone live in this process, not in ChatGPT's.
    public static let bundleID = "com.openai.sky.dive"
    /// ChatGPT's Mac app (both identifiers seen), which opens Skydive. Older
    /// builds hosted the panel in ChatGPT itself.
    public static let chatGPTBundleIDs: Set<String> = ["com.openai.chat", "com.openai.codex"]
    /// The launcher panel's title in the build PocketDive observed. A hint:
    /// without it, every window of the verified Skydive process is searched.
    public static let launcherTitle = "Skydive Launcher"

    /// Skydive itself, or the app that hosts it.
    public static func isSkydive(_ bundleID: String) -> Bool {
        bundleID == self.bundleID || chatGPTBundleIDs.contains(bundleID)
    }
}

/// The three actions Skydive's microphone control offers. There is no
/// "stop task", "minimize" or "send" here: Moonlid never presses those.
public enum SkydiveMicControl: String, Sendable, CaseIterable {
    /// "Speak to Skydive" / "Unmute microphone": starts or resumes listening.
    case start
    /// "Cancel voice connection": a connection that is still being set up.
    case cancel
    /// "Mute microphone": a live listener.
    case mute
}

/// Why Skydive's microphone state couldn't be read.
public enum SkydiveMicUnknown: String, Sendable {
    case noAccessibility, unsupportedLanguage, noPanel, noControl, ambiguous, timedOut
}

/// What one bounded read of Skydive's microphone control found.
public enum SkydiveMicReading: Equatable, Sendable {
    case notRunning
    /// The control offers start or unmute: Skydive isn't listening.
    case idle
    /// A voice connection is being set up and may still go live.
    case connecting
    /// Listening: the control offers mute.
    case live
    /// Changed UI, another language, the panel closed, a timeout, no Accessibility.
    case unknown(SkydiveMicUnknown)

    /// The one control that moves this state towards off, if any. Never `start`.
    public var offControl: SkydiveMicControl? {
        switch self {
        case .connecting: .cancel
        case .live: .mute
        case .notRunning, .idle, .unknown: nil
        }
    }

    public var isKnown: Bool { if case .unknown = self { false } else { true } }

    /// For logs: a fixed word, never a label.
    public var word: String {
        switch self {
        case .notRunning: "notRunning"
        case .idle: "idle"
        case .connecting: "connecting"
        case .live: "live"
        case .unknown(let why): "unknown(\(why.rawValue))"
        }
    }
}

public enum SkydiveMicLabels {
    /// English labels seen on Skydive's microphone control (PocketDive's
    /// notes). Exact matches only, case and surrounding space ignored.
    static let table: [String: SkydiveMicControl] = [
        "speak to skydive": .start,
        "unmute microphone": .start,
        "cancel voice connection": .cancel,
        "mute microphone": .mute,
    ]

    public static func control(forLabel label: String) -> SkydiveMicControl? {
        table[label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// Labels are matched only when the app runs in English (or ships no other language).
    public static func supports(appLocalization: String?) -> Bool {
        guard let code = appLocalization?.lowercased() else { return true }
        return code == "base" || code == "en" || code.hasPrefix("en-") || code.hasPrefix("en_")
    }

    /// The state from the recognized controls in one read. A cancel next to a
    /// mute is contradictory: unknown, so nothing is pressed.
    public static func reading(for controls: [SkydiveMicControl]) -> SkydiveMicReading {
        let found = Set(controls)
        if found.contains(.cancel) && found.contains(.mute) { return .unknown(.ambiguous) }
        if found.contains(.cancel) { return .connecting }
        if found.contains(.mute) { return .live }
        if found.contains(.start) { return .idle }
        return .unknown(.noControl)
    }
}

/// The running Skydive process a press works with. A relaunch is a new target.
public struct SkydiveTarget: Equatable, Sendable {
    public var pid: Int32
    public var launchedAt: Date?
    public init(pid: Int32, launchedAt: Date?) {
        self.pid = pid
        self.launchedAt = launchedAt
    }
}

/// Reads and presses Skydive's microphone control on this Mac (SkydiveMicReader).
@MainActor
public protocol SkydiveMicProbing: AnyObject {
    /// The running Skydive process, if any. Identity only.
    func target() -> SkydiveTarget?
    /// One bounded read (elements, depth and time). Presses nothing.
    func read() -> SkydiveMicReading
    /// Presses `control` once, only in `target`, and only if a fresh bounded
    /// read finds exactly that control now. false: nothing was pressed.
    func press(_ control: SkydiveMicControl, in target: SkydiveTarget) -> Bool
    /// Whether macOS reports that process capturing audio (Core Audio), for when the control can't be read.
    func capturing(_ target: SkydiveTarget) -> AppMicState
    /// Shows `target`'s panel without bringing Skydive to the front, as clicking it in the Dock
    /// would but in the background. Presses nothing, and never opens a Skydive that isn't running.
    func reveal(_ target: SkydiveTarget)
}

/// Confirms Skydive is off from repeated reads: a run of consecutive "idle"
/// reads (or the app exiting), within a bounded number of samples. A single
/// read is never enough, and a read that isn't idle restarts the run.
public struct SkydiveOffVerifier: Equatable, Sendable {
    public enum Verdict: Equatable, Sendable { case confirmedOff, waiting, failed }

    public static let interval: TimeInterval = 0.125
    /// After muting a live listener.
    public static let afterMute = 4
    /// After cancelling a pending connection, which may still go live late.
    public static let afterCancel = 12
    /// About 4 seconds of reads, then it's unresolved.
    public static let maxSamples = 32

    public private(set) var required: Int
    public private(set) var samples = 0
    public private(set) var idleRun = 0
    public let limit: Int

    public init(required: Int, limit: Int = Self.maxSamples) {
        self.required = max(1, required)
        self.limit = max(self.required, limit)
    }

    /// A late transition (cancel → live, say) asks for the longer run again.
    public mutating func demand(_ run: Int) {
        required = max(required, run)
        idleRun = 0
    }

    public mutating func add(_ reading: SkydiveMicReading) -> Verdict {
        samples += 1
        switch reading {
        case .notRunning: return .confirmedOff
        case .idle: idleRun += 1
        case .connecting, .live, .unknown: idleRun = 0
        }
        if idleRun >= required { return .confirmedOff }
        return samples >= limit ? .failed : .waiting
    }
}

/// What a press's audio path shows the owner, from what each side already
/// measures (no new telemetry): the phone capturing, audio reaching the
/// Mac's virtual microphone, and Skydive verified listening.
public enum MicPathLine {
    public enum Stage: Equatable, Sendable {
        case phoneIdle
        /// The phone captures, but nothing reaches the Mac.
        case stalled
        /// Audio reaches the Mac, but it's quiet (silence, not a fault).
        case silent
        case flowing
    }

    /// Audio counts as speech above this peak level.
    public static let speechLevel: Float = 0.02

    public static func stage(phoneLive: Bool, phoneLevel: Float, macArriving: Bool?, macLevel: Float) -> Stage {
        guard phoneLive else { return .phoneIdle }
        // An older Mac doesn't say whether packets arrive: judge by its level only.
        if macArriving == false { return .stalled }
        if macLevel >= speechLevel { return .flowing }
        return .silent
    }

    /// One line for the phone: how far a live press's audio gets, then whether the
    /// app it's for confirmed listening (from the Talk status the Mac already sends).
    public static func describe(phoneLive: Bool, phoneLevel: Float, macArriving: Bool?, macLevel: Float,
                                listener: (name: String, verified: Bool)?) -> String? {
        let stage = stage(phoneLive: phoneLive, phoneLevel: phoneLevel, macArriving: macArriving, macLevel: macLevel)
        let path: String
        switch stage {
        case .phoneIdle: return nil
        case .stalled: return "iPhone mic on · nothing is reaching the Mac"
        // An older Mac doesn't report arrival: quiet could be silence or a stall, so claim neither.
        case .silent: path = macArriving == nil ? "iPhone mic on" : "iPhone mic on · reaching the Mac · quiet"
        case .flowing: path = "iPhone mic on · reaching the Mac"
        }
        guard let listener else { return path }
        return path + (listener.verified ? " · \(listener.name) listening" : " · \(listener.name) not confirmed")
    }
}
