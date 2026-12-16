import Foundation

/// Optional features this fork adds on top of the upstream protocol. Each
/// side advertises what it supports; a feature is used only when both do,
/// so an unmodified MeowDisplay peer sees none of these messages.
public struct SkydiveFeatures: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// Mac → phone availability / power / sleep / panel status.
    public static let powerStatus = SkydiveFeatures(rawValue: 1 << 0)
    /// Phone → Mac requests: end availability, restore the panel.
    public static let availabilityControl = SkydiveFeatures(rawValue: 1 << 1)
    /// Phone → Mac live microphone frames (Opus, 20 ms).
    public static let micStream = SkydiveFeatures(rawValue: 1 << 2)
    /// Agent picker: Mac → phone `agentState`, phone → Mac `agentCommand`.
    /// A phone without it keeps the original Skydive-only behavior.
    public static let agents = SkydiveFeatures(rawValue: 1 << 3)

    public static let all: SkydiveFeatures = [.powerStatus, .availabilityControl, .micStream, .agents]
    public static let wireVersion = 1

    /// Intersection, or nothing if the peer's version is newer-incompatible or absent.
    public static func negotiate(local: SkydiveFeatures, remote: SkydiveHello?) -> SkydiveFeatures {
        guard let remote, remote.version == wireVersion else { return [] }
        return local.intersection(SkydiveFeatures(rawValue: remote.features))
    }
}

public struct SkydiveHello: Codable, Equatable, Sendable {
    public var version: Int
    /// Raw `SkydiveFeatures` bits; unknown bits from newer peers are ignored.
    public var features: UInt32

    public init(version: Int = SkydiveFeatures.wireVersion, features: SkydiveFeatures) {
        self.version = version
        self.features = features.rawValue
    }
}

/// Exact sleep situation, never inferred from "the stream is up".
public struct SleepStateReport: Codable, Equatable, Sendable {
    public enum ClosedLidSetting: String, Codable, Sendable {
        /// macOS SleepDisabled off: a closed lid sleeps the Mac (unless an external display is attached).
        case normalSleep
        /// SleepDisabled on, turned on by this app in this boot.
        case disabledByThisApp
        /// SleepDisabled on, not by this app (another tool, or an earlier boot).
        case disabledExternally
        case unknown
    }

    public var idleHoldActive: Bool
    public var closedLid: ClosedLidSetting
    public var lidClosed: Bool?

    public init(idleHoldActive: Bool, closedLid: ClosedLidSetting, lidClosed: Bool?) {
        self.idleHoldActive = idleHoldActive
        self.closedLid = closedLid
        self.lidClosed = lidClosed
    }

    public var summary: String {
        switch closedLid {
        case .normalSleep:
            idleHoldActive ? "Idle sleep held; closing the lid will sleep the Mac" : "Normal sleep"
        case .disabledByThisApp: "Sleep disabled (by this app) · restore when done"
        case .disabledExternally: "Sleep disabled by another tool or an earlier session"
        case .unknown: "Sleep setting unknown"
        }
    }
}

/// Mac → phone, sent on change and every 30 s while a phone is connected.
public struct PowerStatusMessage: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case off, untilStopped, timed, restorationPending }

    public var mode: Mode
    public var since: Date?
    public var deadline: Date?
    public var pending: [String]
    public var power: PowerSnapshot
    public var sleep: SleepStateReport
    public var panel: String
    public var keyboard: String
    public var display: String
    public var streaming: String
    public var mic: String
    public var lastEnd: String?
    /// "Ready to close the lid" or the first thing to do (ClosedLidReadiness). Absent from older Macs.
    public var readiness: String?

    public init(mode: Mode, since: Date?, deadline: Date?, pending: [String], power: PowerSnapshot, sleep: SleepStateReport,
                panel: String, keyboard: String, display: String, streaming: String, mic: String, lastEnd: String?,
                readiness: String? = nil) {
        self.mode = mode
        self.since = since
        self.deadline = deadline
        self.pending = pending
        self.power = power
        self.sleep = sleep
        self.panel = panel
        self.keyboard = keyboard
        self.display = display
        self.streaming = streaming
        self.mic = mic
        self.lastEnd = lastEnd
        self.readiness = readiness
    }

    public static func mode(of state: AvailabilityState) -> (Mode, Date?, Date?, [String]) {
        switch state {
        case .off: (.off, nil, nil, [])
        case .untilStopped(let since): (.untilStopped, since, nil, [])
        case .timed(let since, let deadline): (.timed, since, deadline, [])
        case .restorationPending(let items): (.restorationPending, nil, nil, items.map(\.message))
        }
    }

    /// "∞ · Available since 14:05", "Available · 23 min left", "Off".
    public func headline(now: Date, time: (Date) -> String) -> String {
        AvailabilityText.headline(mode: mode, since: since, deadline: deadline, pending: pending, now: now, time: time)
    }
}

public enum AvailabilityText {
    public static func headline(mode: PowerStatusMessage.Mode, since: Date?, deadline: Date?, pending: [String], now: Date, time: (Date) -> String) -> String {
        switch mode {
        case .off: return "Off"
        case .untilStopped: return "∞ · Available since \(since.map(time) ?? "—")"
        case .timed:
            guard let deadline else { return "Available · time unknown" }
            return "Available · \(remaining(deadline.timeIntervalSince(now))) left"
        case .restorationPending: return pending.first ?? "Restoration pending"
        }
    }

    public static func headline(_ state: AvailabilityState, now: Date, time: (Date) -> String) -> String {
        let (mode, since, deadline, pending) = PowerStatusMessage.mode(of: state)
        return headline(mode: mode, since: since, deadline: deadline, pending: pending, now: now, time: time)
    }

    public static func remaining(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.up)))
        if s >= 3600 { return "\(s / 3600) h \((s % 3600) / 60) min" }
        if s >= 60 { return "\((s + 59) / 60) min" }
        return "\(s) s"
    }
}

/// Phone → Mac. The Mac checks that the sending phone is paired and allowed.
public enum AvailabilityRequest: Codable, Equatable, Sendable {
    /// Confirmed on the phone. Releases only this app's own hold.
    case endAvailability(requestID: UUID)
    /// Put the built-in panel and keyboard brightness back now.
    case restorePanel(requestID: UUID)
    case statusRefresh
}

/// Phone → Mac control for the mic stream (frames themselves use `MicPacket`).
public enum MicControlMessage: Codable, Equatable, Sendable {
    case start(generation: UInt32, mode: TalkMode)
    case stop(generation: UInt32, reason: PhoneMicStop)
}

/// Mac → phone: whether the Mac is actually feeding the loopback input.
public struct MacMicStatusMessage: Codable, Equatable, Sendable {
    public var ready: Bool
    public var live: Bool
    public var detail: String
    /// Peak level of the loopback output over the last ~100 ms, 0...1.
    public var level: Float

    public init(ready: Bool, live: Bool, detail: String, level: Float) {
        self.ready = ready
        self.live = live
        self.detail = detail
        self.level = level
    }
}

/// One JSON envelope for every Skydive control message, carried inside a
/// single upstream message type so the upstream protocol grows by one case.
public enum SkydiveControl: Codable, Equatable, Sendable {
    case hello(SkydiveHello)
    case powerStatus(PowerStatusMessage)
    case availability(AvailabilityRequest)
    case micControl(MicControlMessage)
    case micStatus(MacMicStatusMessage)
    case requestResult(requestID: UUID, ok: Bool, detail: String)
    /// Requires `.agents` on both sides.
    case agentState(AgentStateMessage)
    case agentCommand(AgentCommand)
    /// Mac → phone: a hold-to-talk utterance transcribed on the Mac, for review before sending.
    case transcript(generation: UInt64, text: String)

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> SkydiveControl {
        guard data.count <= 64 * 1024 else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "too large")) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(SkydiveControl.self, from: data)
    }
}
