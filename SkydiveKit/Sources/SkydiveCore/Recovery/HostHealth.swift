import Foundation

/// What the host is holding, as far as the recovery agent needs to know.
public struct HeartbeatAvailability: Codable, Equatable, Sendable {
    /// nil when availability is off (or only restoration is pending).
    public var mode: AvailabilityRecord.Mode?
    public var deadline: Date?
    public var power: PowerPolicy

    public init(mode: AvailabilityRecord.Mode?, deadline: Date?, power: PowerPolicy) {
        self.mode = mode
        self.deadline = deadline
        self.power = power
    }

    public init(_ state: AvailabilityState, power: PowerPolicy) {
        switch state {
        case .untilStopped: self.init(mode: .untilStopped, deadline: nil, power: power)
        case .timed(_, let deadline): self.init(mode: .timed, deadline: deadline, power: power)
        case .off, .restorationPending: self.init(mode: nil, deadline: nil, power: power)
        }
    }
}

/// Written by the Mac host every few seconds for as long as it runs. Read by
/// the independent recovery agent. New fields are optional, so older files decode.
public struct HostHeartbeat: Codable, Equatable, Sendable {
    public var pid: Int32
    public var bootSessionID: String
    public var sessionID: UUID?
    public var beatAt: Date
    /// The host asked to be left alone (clean quit already restored everything).
    public var cleanExit: Bool
    /// The host's executable, so a reused process ID is never taken for the host.
    public var hostPath: String?
    public var availability: HeartbeatAvailability?
    /// The host turned on SleepDisabled itself (upstream's closed-lid setting).
    public var sleepDisabledByHost: Bool?
    /// The owner keeps the host running (Start at Login is on): the agent opens it again after a crash.
    public var relaunchAfterCrash: Bool?

    public init(pid: Int32, bootSessionID: String, sessionID: UUID?, beatAt: Date, cleanExit: Bool = false,
                hostPath: String? = nil, availability: HeartbeatAvailability? = nil, sleepDisabledByHost: Bool? = nil,
                relaunchAfterCrash: Bool? = nil) {
        self.pid = pid
        self.bootSessionID = bootSessionID
        self.sessionID = sessionID
        self.beatAt = beatAt
        self.cleanExit = cleanExit
        self.hostPath = hostPath
        self.availability = availability
        self.sleepDisabledByHost = sleepDisabledByHost
        self.relaunchAfterCrash = relaunchAfterCrash
    }
}

public enum HostHealth: Equatable, Sendable {
    /// Process alive and beating. A healthy host never expires, in either mode.
    case healthy
    /// The host is gone or silent, but a restart may still come.
    case restartGrace(until: Date)
    /// Gone past the grace period: recover owned changes now.
    case failed
    /// From an earlier boot: reconcile without resuming anything.
    case staleBoot
    /// Clean exit, or no heartbeat ever written.
    case idle
}

public enum HostHealthPolicy {
    public static let beatInterval: TimeInterval = 5
    /// A live process that has not beaten for this long counts as hung.
    public static let silenceLimit: TimeInterval = 30
    /// How long a vanished host gets to relaunch before recovery runs.
    public static let restartGrace: TimeInterval = 45

    /// `firstSeenDownAt` is when the agent first saw the host down (nil if it hasn't yet).
    public static func evaluate(
        _ beat: HostHeartbeat?,
        now: Date,
        currentBoot: String,
        processAlive: (Int32) -> Bool,
        firstSeenDownAt: Date?
    ) -> HostHealth {
        guard let beat, !beat.cleanExit else { return .idle }
        guard beat.bootSessionID == currentBoot else { return .staleBoot }
        let alive = processAlive(beat.pid)
        let silent = now.timeIntervalSince(beat.beatAt) > silenceLimit
        if alive && !silent { return .healthy }
        let downSince = firstSeenDownAt ?? now
        let until = downSince.addingTimeInterval(restartGrace)
        return now < until ? .restartGrace(until: until) : .failed
    }
}
