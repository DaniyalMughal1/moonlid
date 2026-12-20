import Foundation

/// Why the recovery agent wants a running host to end its hold.
public enum EnforcementReason: Equatable, Sendable, CustomStringConvertible {
    /// A timed hold is still active well past its deadline.
    case deadlinePassed(Date)
    /// A safety stop (heat, battery reserve, unplugged in AC-only mode) the host hasn't acted on.
    case safety(SafetyStop)

    public var description: String {
        switch self {
        case .deadlinePassed(let deadline): "timed hold still active past \(deadline.formatted(date: .omitted, time: .shortened))"
        case .safety(let stop): stop.message
        }
    }
}

/// What the agent does on one check. It never starts a hold, never changes
/// sleep settings, and acts on the host only with a re-check request and,
/// if that is ignored, by ending the host process (which releases its hold).
public enum RecoveryAgentAction: Equatable, Sendable {
    /// Put back journaled brightness and default input (the host is gone).
    case recover
    /// Ask the running host to re-check its deadline and safety rules.
    case requestRecheck(EnforcementReason)
    /// The host ignored the request: end it so its hold is released.
    case terminateHost(pid: Int32, EnforcementReason)
    /// The host is gone and left SleepDisabled on: tell the owner once.
    case noticeSleepStillDisabled
    /// The host crashed (or was ended for an overdue timed hold) and the owner keeps it
    /// running: open this executable's app again, once its changes were put back.
    case relaunchHost(path: String)
}

/// One check's inputs, read by the agent.
public struct RecoveryAgentObservation: Equatable, Sendable {
    public var beat: HostHeartbeat?
    public var now: Date
    public var currentBoot: String
    /// The heartbeat's process is alive and is the host executable it claims to be.
    public var hostProcessAlive: Bool
    public var outstandingChanges: Int
    public var power: PowerSnapshot
    /// `pmset -g` SleepDisabled; nil when unreadable.
    public var sleepDisabled: Bool?

    public init(beat: HostHeartbeat?, now: Date, currentBoot: String, hostProcessAlive: Bool,
                outstandingChanges: Int, power: PowerSnapshot, sleepDisabled: Bool?) {
        self.beat = beat
        self.now = now
        self.currentBoot = currentBoot
        self.hostProcessAlive = hostProcessAlive
        self.outstandingChanges = outstandingChanges
        self.power = power
        self.sleepDisabled = sleepDisabled
    }
}

/// The agent's memory between checks, and its rules. Deterministic: tests
/// drive it with a fake clock, fake power and fake process liveness.
public struct RecoveryAgentPolicy: Equatable, Sendable {
    /// A safety stop must persist this long before the agent steps in (the host acts at once).
    public static let safetyPersistence: TimeInterval = 60
    /// A timed hold may run this far past its deadline before the agent steps in.
    public static let deadlineSlack: TimeInterval = 120
    /// How long a running host gets to act on a re-check request.
    public static let recheckTimeout: TimeInterval = 60
    /// Minimum gap between restore attempts while changes remain.
    public static let recoverInterval: TimeInterval = 15
    /// At most this many relaunches within `relaunchWindow`: a host that keeps crashing stays down.
    public static let relaunchLimit = 3
    public static let relaunchWindow: TimeInterval = 3_600

    public private(set) var health: HostHealth = .idle
    public private(set) var firstSeenDownAt: Date?
    private var safetySince: Date?
    private var recheckSentAt: Date?
    private var terminatedPID: Int32?
    private var lastRecoverAt: Date?
    private var lastOutstanding: Int?
    private var sleepNoticeKey: String?
    /// The host instance already relaunched (boot/pid), and when relaunches happened.
    private var relaunchedKey: String?
    private var relaunchTimes: [Date] = []
    /// Ended by the agent for a safety stop: never opened again (its hold would resume).
    private var endedForSafety: Int32?

    public init() {}

    /// Whether the host is out of the picture: crashed past its grace period,
    /// from an earlier boot, or quit (and not running again).
    public var hostIsGone: Bool {
        switch health {
        case .failed, .staleBoot, .idle: true
        case .healthy, .restartGrace: false
        }
    }

    /// Whether a check needs macOS's sleep setting: only when the host turned it off and may be
    /// gone (the only time it is used). A healthy host never costs a `pmset` read.
    public static func needsSleepReading(_ beat: HostHeartbeat?, now: Date, currentBoot: String, hostAlive: Bool) -> Bool {
        guard let beat, beat.sleepDisabledByHost == true, !beat.cleanExit else { return false }
        return HostHealthPolicy.evaluate(beat, now: now, currentBoot: currentBoot,
                                         processAlive: { _ in hostAlive }, firstSeenDownAt: nil) != .healthy
    }

    public mutating func check(_ o: RecoveryAgentObservation) -> [RecoveryAgentAction] {
        health = HostHealthPolicy.evaluate(o.beat, now: o.now, currentBoot: o.currentBoot,
                                           processAlive: { _ in o.hostProcessAlive }, firstSeenDownAt: firstSeenDownAt)
        switch health {
        case .restartGrace, .failed:
            if firstSeenDownAt == nil {
                firstSeenDownAt = o.now
                health = HostHealthPolicy.evaluate(o.beat, now: o.now, currentBoot: o.currentBoot,
                                                   processAlive: { _ in o.hostProcessAlive }, firstSeenDownAt: o.now)
            }
        case .healthy, .idle, .staleBoot:
            firstSeenDownAt = nil
        }
        // A clean quit with the process somehow still listed (or relaunched without
        // a new beat yet) is not "gone": leave it alone.
        if case .idle = health, o.hostProcessAlive, o.beat != nil { return [] }

        var actions: [RecoveryAgentAction] = []
        if health == .healthy {
            safetyAndDeadline(o, into: &actions)
        } else {
            safetySince = nil
            recheckSentAt = nil
        }
        if hostIsGone {
            if o.outstandingChanges > 0, shouldRecover(o) {
                lastRecoverAt = o.now
                actions.append(.recover)
            }
            if o.outstandingChanges == 0 { lastRecoverAt = nil }
            lastOutstanding = o.outstandingChanges
            if let beat = o.beat, beat.sleepDisabledByHost == true, o.sleepDisabled == true, !beat.cleanExit {
                let key = "\(beat.bootSessionID)/\(beat.pid)"
                if sleepNoticeKey != key {
                    sleepNoticeKey = key
                    actions.append(.noticeSleepStillDisabled)
                }
            }
            if let path = relaunchPath(o) { actions.append(.relaunchHost(path: path)) }
        }
        return actions
    }

    /// Only a crash in this boot (never a clean quit or a hung process that is still there),
    /// only with the owner's Start at Login on, once per crashed instance, and rate limited.
    private mutating func relaunchPath(_ o: RecoveryAgentObservation) -> String? {
        guard case .failed = health, !o.hostProcessAlive, let beat = o.beat, beat.relaunchAfterCrash == true,
              let path = beat.hostPath, endedForSafety != beat.pid else { return nil }
        let key = "\(beat.bootSessionID)/\(beat.pid)"
        guard relaunchedKey != key else { return nil }
        relaunchTimes.removeAll { o.now.timeIntervalSince($0) >= Self.relaunchWindow }
        guard relaunchTimes.count < Self.relaunchLimit else { return nil }
        relaunchedKey = key
        relaunchTimes.append(o.now)
        return path
    }

    private func shouldRecover(_ o: RecoveryAgentObservation) -> Bool {
        guard let last = lastRecoverAt else { return true }
        if lastOutstanding != o.outstandingChanges { return true }
        return o.now.timeIntervalSince(last) >= Self.recoverInterval
    }

    private mutating func safetyAndDeadline(_ o: RecoveryAgentObservation, into actions: inout [RecoveryAgentAction]) {
        guard let beat = o.beat, let held = beat.availability, let mode = held.mode else {
            safetySince = nil
            recheckSentAt = nil
            return
        }
        var reason: EnforcementReason?
        if mode == .timed, let deadline = held.deadline, o.now.timeIntervalSince(deadline) > Self.deadlineSlack {
            reason = .deadlinePassed(deadline)
        }
        if case .end(let stop) = SafetyPolicy.evaluate(o.power, policy: held.power) {
            let since = safetySince ?? o.now
            safetySince = since
            if reason == nil, o.now.timeIntervalSince(since) >= Self.safetyPersistence { reason = .safety(stop) }
        } else {
            safetySince = nil
        }
        guard let reason else {
            recheckSentAt = nil
            return
        }
        guard let sent = recheckSentAt else {
            recheckSentAt = o.now
            actions.append(.requestRecheck(reason))
            return
        }
        if o.now.timeIntervalSince(sent) >= Self.recheckTimeout, terminatedPID != beat.pid {
            terminatedPID = beat.pid
            if case .safety = reason { endedForSafety = beat.pid }
            actions.append(.terminateHost(pid: beat.pid, reason))
        }
    }
}
