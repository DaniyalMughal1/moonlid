import Foundation

/// What may start a new automatic recovery run once the quick retries are
/// spent (Connection Lost after an unexpected drop, Auto-Reconnect on).
///
/// Nothing here runs on a timer: iOS suspends the app, so recovery waits for
/// new evidence instead. A meaningful network change, a wake, or the paired
/// Mac being freshly seen nearby each count; coming back to the foreground on
/// its own does not (the caller rechecks reachability then, and reports
/// `.intendedMacSeen` only if the Mac is actually visible). Evidence is
/// coalesced into one run at a time with bounded backoff and jitter, so a
/// burst of path notifications or a flapping network can't spin. A return
/// many minutes later is always allowed: the backoff is measured from the
/// previous run, never from the drop.
struct ExhaustedRecoveryPolicy: Equatable {
    enum Evidence: String, Sendable {
        case networkChanged, wake, intendedMacSeen, foreground
        /// Back in front with a Connect from Anywhere route to this Mac: the
        /// relay can be asked from any network, so foreground counts.
        case relayAvailable
    }

    /// Wait at least this long after a run before the next, whatever the evidence.
    static let minimumSpacing: TimeInterval = 5
    /// Waits before the nth evidence-driven run (the first is immediate).
    static let backoff: [TimeInterval] = [0, 10, 30, 60, 120, 300]
    static let jitter: ClosedRange<Double> = 0.85...1.15

    private(set) var runs = 0
    private(set) var lastRunAt: Date?

    /// A connection was adopted, or the user disconnected, cancelled or forgot: start fresh.
    mutating func reset() {
        runs = 0
        lastRunAt = nil
    }

    /// The wait required before the next run, given what came before.
    func requiredWait(random: Double = 1) -> TimeInterval {
        guard lastRunAt != nil else { return 0 }
        let base = Self.backoff[min(runs, Self.backoff.count - 1)]
        let factor = min(max(random, Self.jitter.lowerBound), Self.jitter.upperBound)
        return max(Self.minimumSpacing, base * factor)
    }

    /// Whether this evidence starts a run now. Records the run when it does.
    mutating func shouldStartRun(for evidence: Evidence, now: Date, random: Double = 1) -> Bool {
        guard evidence != .foreground else { return false }
        if let last = lastRunAt, now.timeIntervalSince(last) < requiredWait(random: random) { return false }
        runs += 1
        lastRunAt = now
        return true
    }
}

/// A network path, reduced to what tells a real change from a repeat:
/// satisfied or not, and which interfaces. Duplicate notifications for the
/// same path compare equal and are ignored.
struct NetworkPathSignature: Equatable, Sendable {
    var satisfied: Bool
    var interfaces: [String]

    /// A change worth acting on: the network came back, or moved to other interfaces.
    func isMeaningfulChange(from previous: NetworkPathSignature?) -> Bool {
        guard satisfied else { return false }
        guard let previous else { return false }   // the first reading is a baseline, not a change
        return !previous.satisfied || previous.interfaces != interfaces
    }
}
