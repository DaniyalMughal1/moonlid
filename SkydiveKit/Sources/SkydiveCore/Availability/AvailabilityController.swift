import Foundation

/// The app-owned keep-awake hold (an IOKit idle-sleep assertion in the app).
/// macOS releases it if the process exits. It does not by itself keep a
/// closed MacBook awake; see CLOSED_LID.md and SKYDIVE_SETUP.md.
@MainActor
public protocol AvailabilityHold: AnyObject {
    /// Returns false if macOS refused the hold.
    func acquire() -> Bool
    func release()
    var isHeld: Bool { get }
}

@MainActor
public protocol AvailabilityTimerToken: AnyObject {
    func cancel()
}

/// Fires once at a wall-clock deadline. The live one uses a wall-clock
/// dispatch timer so time asleep counts.
@MainActor
public protocol AvailabilityTimerScheduling: AnyObject {
    func schedule(at deadline: Date, _ fire: @escaping @MainActor () -> Void) -> any AvailabilityTimerToken
}

/// Persists the active session record. `load` distinguishes "nothing saved"
/// (`.success(nil)`) from "saved but unreadable" (`.failure`).
@MainActor
public protocol AvailabilityRecordStoring: AnyObject {
    func load() -> Result<AvailabilityRecord?, any Error>
    func save(_ record: AvailabilityRecord?) throws
}

/// Owns availability on the Mac: one state, one owner, one generation
/// counter. Every scheduled callback carries the generation it was armed in
/// and does nothing if the session moved on, so an old timer can never end
/// a newer indefinite session.
@MainActor
public final class AvailabilityController {
    public private(set) var state: AvailabilityState = .off {
        didSet { if state != oldValue { onChange?(state) } }
    }
    public private(set) var generation: UInt64 = 0
    public private(set) var sessionID: UUID?
    public private(set) var lastEnd: AvailabilityEndReason?
    /// True when the current session was resumed after the app restarted in the same boot.
    public private(set) var resumedAfterRestart = false
    /// What else ends the current session (an app instance, a download), owned by `generation`.
    public private(set) var condition: SessionCondition?
    /// Where the current session was started, when known.
    public private(set) var trigger: SessionTrigger?
    /// Allow Display Sleep. Off, an active session also holds the separate display assertion.
    public private(set) var allowDisplaySleep = true
    /// macOS refused the display assertion the last time it was asked for.
    public private(set) var displayHoldRefused = false
    /// Whether the separate display-awake assertion is held right now.
    public var displayHeldAwake: Bool { displayHold?.isHeld ?? false }

    public var onChange: ((AvailabilityState) -> Void)?
    /// Outstanding restorations owned by other components (brightness journal,
    /// closed-lid setting, default input). Asked when availability ends and on refresh.
    public var outstandingRestorations: () -> [PendingRestoration] = { [] }

    private let hold: any AvailabilityHold
    /// Keeps the display from idle sleep, scoped to a session and to Allow Display Sleep being off.
    private let displayHold: (any AvailabilityHold)?
    private let scheduler: any AvailabilityTimerScheduling
    private let store: any AvailabilityRecordStoring
    private let now: () -> Date
    private let bootSessionID: () -> String
    private var timer: (any AvailabilityTimerToken)?

    public init(
        hold: any AvailabilityHold,
        displayHold: (any AvailabilityHold)? = nil,
        scheduler: any AvailabilityTimerScheduling,
        store: any AvailabilityRecordStoring,
        now: @escaping () -> Date = Date.init,
        bootSessionID: @escaping () -> String
    ) {
        self.hold = hold
        self.displayHold = displayHold
        self.scheduler = scheduler
        self.store = store
        self.now = now
        self.bootSessionID = bootSessionID
    }

    // MARK: Starting and switching

    /// Explicit local start. `power` and `policy` gate the start; nothing
    /// starts on its own. `condition` also ends it (an app quitting, a download ending).
    public func start(_ choice: DurationChoice, condition: SessionCondition? = nil, trigger: SessionTrigger? = nil,
                      power: PowerSnapshot, policy: PowerPolicy) throws {
        guard !state.isActive else { throw AvailabilityError.alreadyActive }
        let duration = try choice.duration()
        if case .failure(let error) = SafetyPolicy.canStart(power, policy: policy) { throw error }
        guard hold.acquire() else { throw AvailabilityError.holdRefused }

        let since = now()
        sessionID = UUID()
        resumedAfterRestart = false
        lastEnd = nil
        self.condition = condition
        self.trigger = trigger
        defer { reconcileDisplayHold() }
        try apply(duration: duration, since: since)
    }

    /// Changes the duration of the running session in place: the hold is
    /// never released in between, video is not touched. Any condition goes with the old choice.
    public func switchDuration(to choice: DurationChoice) throws {
        try replace(with: choice, condition: nil)
    }

    /// Replaces the running session's duration and condition in place: the same hold (never
    /// released in between, never a second one) under a new generation, so the old timer and the
    /// old condition's watcher can no longer end it. A timed choice counts from now.
    public func replace(with choice: DurationChoice, condition: SessionCondition?) throws {
        guard let since = state.since else { throw AvailabilityError.notActive }
        let duration = try choice.duration()
        self.condition = condition
        defer { reconcileDisplayHold() }
        try apply(duration: duration, since: since, timedFrom: now())
    }

    /// The current session's condition ended it. Only the generation that armed the watcher
    /// can: a stale watcher (the session was replaced or ended meanwhile) does nothing.
    @discardableResult
    public func conditionEnded(generation armed: UInt64, reason: String) -> Bool {
        guard armed == generation, state.isActive, condition != nil else { return false }
        end(.conditionEnded(reason))
        return true
    }

    // MARK: Display sleep

    /// Allow Display Sleep. Unchecked during a session, the display assertion is taken now; checked
    /// (or at the session's end, for any reason), it is released.
    public func setAllowDisplaySleep(_ allow: Bool) {
        allowDisplaySleep = allow
        reconcileDisplayHold()
    }

    private func reconcileDisplayHold() {
        guard let displayHold else { return }
        let wanted = state.isActive && !allowDisplaySleep
        if wanted {
            if !displayHold.isHeld { displayHoldRefused = !displayHold.acquire() }
        } else {
            if displayHold.isHeld { displayHold.release() }
            displayHoldRefused = false
        }
    }

    private func apply(duration: TimeInterval?, since: Date, timedFrom: Date? = nil) throws {
        generation &+= 1
        timer?.cancel()
        timer = nil

        let record: AvailabilityRecord
        if let duration {
            let deadline = (timedFrom ?? since).addingTimeInterval(duration)
            record = AvailabilityRecord(sessionID: sessionID ?? UUID(), generation: generation, mode: .timed,
                                        since: since, deadline: deadline, bootSessionID: bootSessionID(),
                                        condition: condition, trigger: trigger)
            state = .timed(since: since, deadline: deadline)
            arm(deadline: deadline)
        } else {
            record = AvailabilityRecord(sessionID: sessionID ?? UUID(), generation: generation, mode: .untilStopped,
                                        since: since, deadline: nil, bootSessionID: bootSessionID(),
                                        condition: condition, trigger: trigger)
            state = .untilStopped(since: since)
        }
        do {
            try store.save(record)
        } catch {
            // The hold is real even if the record isn't saved; surface it rather than undo the start.
            throw AvailabilityError.startRefused("Availability is on, but its record could not be saved: \(error.localizedDescription)")
        }
    }

    private func arm(deadline: Date) {
        let armed = generation
        timer = scheduler.schedule(at: deadline) { [weak self] in
            self?.timerFired(generation: armed)
        }
    }

    // MARK: Timer

    /// A timer callback. Stale generations and early fires do nothing (an
    /// early fire re-arms for the real deadline).
    public func timerFired(generation armed: UInt64) {
        guard armed == generation, case .timed(_, let deadline) = state else { return }
        if now() < deadline {
            timer?.cancel()
            arm(deadline: deadline)
            return
        }
        end(.expired)
    }

    /// Call after wake or a clock change: a deadline that passed while the
    /// timer could not fire ends the session now.
    public func checkDeadline() {
        guard case .timed(_, let deadline) = state, now() >= deadline else { return }
        end(.expired)
    }

    // MARK: Ending

    /// Ends availability: releases this app's hold, verifies it, clears the
    /// record and reports anything still owed. Never claims "off" while
    /// something is unrestored.
    @discardableResult
    public func end(_ reason: AvailabilityEndReason) -> AvailabilityState {
        guard state.isActive else {
            refreshRestorations()
            return state
        }
        generation &+= 1
        timer?.cancel()
        timer = nil
        hold.release()
        displayHold?.release()
        displayHoldRefused = false
        lastEnd = reason
        sessionID = nil
        resumedAfterRestart = false
        condition = nil
        trigger = nil
        try? store.save(nil)

        var pending = outstandingRestorations()
        if hold.isHeld || displayHeldAwake { pending.insert(.holdNotReleased, at: 0) }
        state = pending.isEmpty ? .off : .restorationPending(pending)
        return state
    }

    /// A request from the authorized phone. It can only end this app's own
    /// hold; it can never start one or approve an OS prompt.
    @discardableResult
    public func endFromRemote(deviceAuthorized: Bool) -> Result<AvailabilityState, AvailabilityError> {
        guard deviceAuthorized else { return .failure(.notActive) }
        guard state.isActive else { return .failure(.notActive) }
        return .success(end(.remoteRequest))
    }

    /// Applies a safety decision from `SafetyPolicy.evaluate`.
    public func handle(_ decision: SafetyDecision) {
        if case .end(let stop) = decision, state.isActive { end(.safety(stop)) }
    }

    /// Re-reads outstanding restorations; `.restorationPending` becomes
    /// `.off` only once nothing is owed.
    public func refreshRestorations() {
        guard !state.isActive else { return }
        var pending = outstandingRestorations()
        if hold.isHeld || displayHeldAwake { pending.insert(.holdNotReleased, at: 0) }
        if case .restorationPending(let previous) = state {
            // Recovery errors stay until the owner dismisses them.
            for item in previous where Self.isRecoveryError(item) && !pending.contains(item) { pending.append(item) }
        }
        state = pending.isEmpty ? .off : .restorationPending(pending)
    }

    /// The owner reviewed a recovery error locally and dismissed it.
    public func dismissRecoveryErrors() {
        guard case .restorationPending(let items) = state else { return }
        let rest = items.filter { !Self.isRecoveryError($0) }
        state = rest.isEmpty ? .off : .restorationPending(rest)
    }

    private static func isRecoveryError(_ item: PendingRestoration) -> Bool {
        if case .recoveryError = item { return true }
        return false
    }

    // MARK: Launch recovery

    /// Runs once at launch. A valid record from this boot resumes the hold
    /// (the app restarted); a record from an earlier boot is dropped without
    /// resuming anything; a malformed record is a recovery error. Remote
    /// control is never resumed here: the phone must reconnect and be
    /// authorized as usual.
    public func recoverAtLaunch() {
        switch store.load() {
        case .failure(let error):
            try? store.save(nil)
            state = .restorationPending([.recoveryError("saved session unreadable (\(error.localizedDescription))")] + outstandingRestorations())
        case .success(nil):
            refreshRestorations()
        case .success(let record?):
            do {
                try record.validate()
            } catch {
                try? store.save(nil)
                state = .restorationPending([.recoveryError("saved session invalid: \(error.description)")] + outstandingRestorations())
                return
            }
            guard record.bootSessionID == bootSessionID() else {
                try? store.save(nil)
                lastEnd = .staleAfterRestart
                refreshRestorations()
                return
            }
            if record.mode == .timed, let deadline = record.deadline, now() >= deadline {
                try? store.save(nil)
                lastEnd = .expired
                refreshRestorations()
                return
            }
            guard hold.acquire() else {
                try? store.save(nil)
                state = .restorationPending([.recoveryError("could not resume the keep-awake hold after restart")] + outstandingRestorations())
                return
            }
            sessionID = record.sessionID
            generation = max(generation, record.generation)
            resumedAfterRestart = true
            // The owner revalidates the condition (`condition`) right after: the app may have
            // quit or the download ended while this app wasn't running.
            condition = record.condition
            trigger = record.trigger
            defer { reconcileDisplayHold() }
            let remaining = record.deadline.map { $0.timeIntervalSince(now()) }
            do {
                // Keep the original start and deadline.
                generation &+= 1
                if let remaining, let deadline = record.deadline, remaining > 0 {
                    state = .timed(since: record.since, deadline: deadline)
                    arm(deadline: deadline)
                } else {
                    state = .untilStopped(since: record.since)
                }
                var updated = record
                updated.generation = generation
                try store.save(updated)
            } catch {
                state = .restorationPending([.recoveryError("resumed but could not save the session record")])
            }
        }
    }

    // MARK: Status

    public func timeRemaining() -> TimeInterval? {
        guard case .timed(_, let deadline) = state else { return nil }
        return max(0, deadline.timeIntervalSince(now()))
    }
}
