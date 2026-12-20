import Foundation

/// What the owner picks before starting availability. Remembered separately
/// from any active session (`AvailabilityPreferences`).
public enum DurationChoice: Codable, Equatable, Hashable, Sendable {
    /// No expiry, no recurring confirmation, no hidden cap, no renewal.
    case untilStopped
    /// A timed hold. Presets are the menu's minutes and hours; anything else is Custom.
    case minutes(Int)

    /// The menu bar's Minutes and Hours submenus, and Settings' duration choices: one list.
    public static let minutePresets = [5, 10, 15, 30, 45]
    public static let hourPresets = [1, 2, 4, 8, 12]
    public static let presets: [DurationChoice] = [.untilStopped] + minutePresets.map { .minutes($0) }
        + hourPresets.map { .minutes($0 * 60) }
    public static let customRange = 1...(24 * 60)

    public var isPreset: Bool { Self.presets.contains(self) }

    public var label: String {
        switch self {
        case .untilStopped: "Until I turn it off (∞)"
        case .minutes(let m) where m % 60 == 0 && m >= 60: "\(m / 60) h"
        case .minutes(let m): "\(m) min"
        }
    }

    /// nil for `untilStopped`; throws for a custom value outside the allowed range.
    public func duration() throws -> TimeInterval? {
        switch self {
        case .untilStopped: return nil
        case .minutes(let m):
            guard Self.customRange.contains(m) else { throw AvailabilityError.invalidDuration(m) }
            return TimeInterval(m * 60)
        }
    }
}

/// The live state. `restorationPending` means availability ended (or never
/// cleanly started) but something this app changed is not verified restored.
public enum AvailabilityState: Equatable, Sendable {
    case off
    case untilStopped(since: Date)
    case timed(since: Date, deadline: Date)
    case restorationPending([PendingRestoration])

    public var isActive: Bool {
        switch self {
        case .untilStopped, .timed: true
        case .off, .restorationPending: false
        }
    }

    public var since: Date? {
        switch self {
        case .untilStopped(let since), .timed(let since, _): since
        default: nil
        }
    }
}

/// Something the owner must see until it is verified undone.
public enum PendingRestoration: Codable, Equatable, Hashable, Sendable {
    /// The idle-sleep hold could not be verified released.
    case holdNotReleased
    /// macOS SleepDisabled is still on and needs a local administrator approval to clear.
    case sleepStillDisabled
    /// Built-in panel or keyboard brightness is still at this app's 0; restored when the lid opens.
    case brightnessAwaitingLidOpen
    /// A brightness restore was refused or did not read back.
    case brightnessRestoreFailed(String)
    /// The default input device is still the loopback device this app selected.
    case defaultInputNotRestored(String)
    /// The persisted session record was malformed.
    case recoveryError(String)

    public var message: String {
        switch self {
        case .holdNotReleased: "Keep-awake hold not verified released"
        case .sleepStillDisabled: "Sleep still disabled · finish on Mac"
        case .brightnessAwaitingLidOpen: "Screen brightness restores when the lid opens"
        case .brightnessRestoreFailed(let why): "Brightness not restored: \(why)"
        case .defaultInputNotRestored(let why): "Default microphone not restored: \(why)"
        case .recoveryError(let why): "Recovery needs review: \(why)"
        }
    }
}

/// Why availability ended. Shown on both devices and logged (no content).
public enum AvailabilityEndReason: Codable, Equatable, Hashable, Sendable {
    case manual
    case remoteRequest
    case expired
    case hostQuit
    case safety(SafetyStop)
    case staleAfterRestart
    /// The session's condition ended it: the app quit, the download finished or stopped.
    case conditionEnded(String)

    public var message: String {
        switch self {
        case .manual: "Turned off on this Mac"
        case .remoteRequest: "Turned off from the paired iPhone"
        case .expired: "Timer ended"
        case .hostQuit: "App quit"
        case .safety(let stop): stop.message
        case .staleAfterRestart: "Ended by a restart"
        case .conditionEnded(let why): why
        }
    }
}

public enum SafetyStop: Codable, Equatable, Hashable, Sendable {
    case criticalHeat
    case batteryReserve(Int)
    case unpluggedInACOnlyMode

    public var message: String {
        switch self {
        case .criticalHeat: "Stopped: the Mac reached critical heat"
        case .batteryReserve(let p): "Stopped: battery reached the \(p)% reserve"
        case .unpluggedInACOnlyMode: "Stopped: power adapter unplugged (AC-only)"
        }
    }
}

public enum AvailabilityError: Error, Equatable, Sendable, LocalizedError {
    case alreadyActive
    case notActive
    case invalidDuration(Int)
    case holdRefused
    case startRefused(String)
    case remoteCannotStart

    public var errorDescription: String? {
        switch self {
        case .alreadyActive: "Availability is already on."
        case .notActive: "Availability is not on."
        case .invalidDuration(let m): "\(m) minutes is outside 1 minute to 24 hours."
        case .holdRefused: "macOS refused the keep-awake hold."
        case .startRefused(let why): why
        case .remoteCannotStart: "A paired phone cannot start availability."
        }
    }
}

/// The persisted active session. Written on every start or mode switch,
/// cleared when availability ends and is verified restored.
public struct AvailabilityRecord: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case untilStopped, timed }

    public var sessionID: UUID
    public var generation: UInt64
    public var mode: Mode
    public var since: Date
    public var deadline: Date?
    public var bootSessionID: String
    /// What else ends it (an app instance, a download). Absent from records older builds wrote.
    public var condition: SessionCondition?
    /// Where it was started, when known.
    public var trigger: SessionTrigger?

    public init(sessionID: UUID, generation: UInt64, mode: Mode, since: Date, deadline: Date?, bootSessionID: String,
                condition: SessionCondition? = nil, trigger: SessionTrigger? = nil) {
        self.sessionID = sessionID
        self.generation = generation
        self.mode = mode
        self.since = since
        self.deadline = deadline
        self.bootSessionID = bootSessionID
        self.condition = condition
        self.trigger = trigger
    }

    public enum ValidationError: Error, Equatable, Sendable, CustomStringConvertible {
        case timedWithoutDeadline
        case untilStoppedWithDeadline
        case deadlineNotAfterStart

        public var description: String {
            switch self {
            case .timedWithoutDeadline: "a timed session has no deadline"
            case .untilStoppedWithDeadline: "an indefinite session carries a deadline"
            case .deadlineNotAfterStart: "the deadline is not after the start"
            }
        }
    }

    /// A timed record must carry a deadline after its start; an indefinite one must not.
    public func validate() throws(ValidationError) {
        switch mode {
        case .timed:
            guard let deadline else { throw .timedWithoutDeadline }
            guard deadline > since else { throw .deadlineNotAfterStart }
        case .untilStopped:
            guard deadline == nil else { throw .untilStoppedWithDeadline }
        }
    }
}

/// Remembered choices (not an active session).
public struct AvailabilityPreferences: Codable, Equatable, Sendable {
    public var lastChoice: DurationChoice
    public var power: PowerPolicy
    /// Allow Display Sleep (the default, as the idle-sleep hold alone always allowed). Off, a
    /// session also keeps the display awake with its own assertion.
    public var allowDisplaySleep: Bool

    public init(lastChoice: DurationChoice = .untilStopped, power: PowerPolicy = .init(), allowDisplaySleep: Bool = true) {
        self.lastChoice = lastChoice
        self.power = power
        self.allowDisplaySleep = allowDisplaySleep
    }

    private enum CodingKeys: String, CodingKey { case lastChoice, power, allowDisplaySleep }

    /// Preferences saved before Allow Display Sleep existed keep it on.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lastChoice = try c.decode(DurationChoice.self, forKey: .lastChoice)
        power = try c.decode(PowerPolicy.self, forKey: .power)
        allowDisplaySleep = try c.decodeIfPresent(Bool.self, forKey: .allowDisplaySleep) ?? true
    }
}
