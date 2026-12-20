import Foundation

/// One enrolled phone's presentations: the first alert, its reminders, and
/// what to withdraw. The Mac owns the timing; a value type on the caller's clock.
public struct AlertPlanner: Sendable {
    public struct Entry: Equatable, Sendable {
        public var info: AlertEventInfo
        /// Reminder times, in seconds after the first presentation.
        var offsets: [TimeInterval]
        var firstAt: Date?
        /// The next presentation's index (0 = the first alert).
        public internal(set) var next = 0
        public internal(set) var dueAt: Date?
        var seen = false
        /// A presentation came due while the phone couldn't be reached: one is made on reconnect.
        var missed = false
        var expiresAt: Date
        public var presented: Bool { next > 0 }
    }

    /// A finished turn the phone missed is still worth one alert this long after it happened.
    public var finishCatchUp: TimeInterval = 300
    public var needsYouLifetime: TimeInterval = 30 * 60
    public var finishLifetime: TimeInterval = 10 * 60
    public static let unseenReadyDelay: TimeInterval = 300

    public private(set) var entries: [String: Entry] = [:]
    public private(set) var preferences: AlertPreferences

    public init(preferences: AlertPreferences) {
        self.preferences = preferences
    }

    /// Plans a new event. True: its first presentation is due now.
    @discardableResult
    public mutating func add(_ info: AlertEventInfo, now: Date) -> Bool {
        guard entries[info.id] == nil, preferences.wants(info.kind), !preferences.isMuted(at: now) else { return false }
        let offsets: [TimeInterval] = switch info.kind {
        case .permission, .question, .plan, .input: preferences.reminders.offsets
        case .ready: preferences.unseenReadyReminder ? [Self.unseenReadyDelay] : []
        case .failed, .interrupted, .looksIdle, .test: []
        }
        let life = info.kind.needsYou ? needsYouLifetime : finishLifetime
        entries[info.id] = Entry(info: info, offsets: offsets, dueAt: now, expiresAt: info.at.addingTimeInterval(life))
        return true
    }

    /// Entries whose next presentation is due.
    public func due(now: Date) -> [String] {
        entries.values.filter { ($0.dueAt.map { $0 <= now } ?? false) }
            .sorted { ($0.dueAt ?? now, $0.info.id) < ($1.dueAt ?? now, $1.info.id) }
            .map(\.info.id)
    }

    /// The entry's next presentation was made: returns its index and schedules the one after.
    public mutating func presented(_ id: String, now: Date) -> Int? {
        guard var entry = entries[id] else { return nil }
        let index = entry.next
        if index == 0 { entry.firstAt = now }
        entry.next += 1
        entry.missed = false
        if !entry.seen, index < entry.offsets.count, let first = entry.firstAt {
            entry.dueAt = max(first.addingTimeInterval(entry.offsets[index]), now)
        } else {
            entry.dueAt = nil
        }
        entries[id] = entry
        return index
    }

    /// A due reminder couldn't be verified (or its wait looked over): skip it, keep the schedule.
    public mutating func skipped(_ id: String, now: Date) {
        guard var entry = entries[id] else { return }
        let index = entry.next
        entry.next += 1
        if !entry.seen, index < entry.offsets.count, let first = entry.firstAt {
            entry.dueAt = max(first.addingTimeInterval(entry.offsets[index]), now)
        } else {
            entry.dueAt = nil
        }
        entries[id] = entry
    }

    /// Nothing could reach the phone: hold the presentation until it reconnects.
    public mutating func missed(_ id: String) {
        entries[id]?.missed = true
        entries[id]?.dueAt = nil
    }

    /// The phone is back: what it missed is due once now.
    public mutating func reconnected(now: Date) -> [String] {
        var due: [String] = []
        for (id, entry) in entries where entry.missed {
            if !entry.info.kind.needsYou, now.timeIntervalSince(entry.info.at) > finishCatchUp {
                entries[id] = nil
                continue
            }
            entries[id]?.dueAt = now
            due.append(id)
        }
        return due.sorted()
    }

    /// The event is over. True: the phone was shown something to take back.
    @discardableResult
    public mutating func resolve(_ id: String) -> Bool {
        guard let entry = entries.removeValue(forKey: id) else { return false }
        return entry.presented
    }

    /// Opened or acknowledged on the phone: no more reminders for it.
    public mutating func seen(_ id: String) {
        guard entries[id] != nil else { return }
        entries[id]?.seen = true
        entries[id]?.dueAt = nil
        entries[id]?.missed = false
    }

    /// New settings. Returns what to withdraw: everything when alerts were turned
    /// off or muted, and kinds no longer wanted. Timing changes apply to new events.
    public mutating func update(_ preferences: AlertPreferences, now: Date) -> [String] {
        self.preferences = preferences
        var withdrawn: [String] = []
        for (id, entry) in entries where preferences.isMuted(at: now) || !preferences.wants(entry.info.kind) {
            entries[id] = nil
            if entry.presented { withdrawn.append(id) }
        }
        return withdrawn.sorted()
    }

    /// Past their lifetime: dropped (and withdrawn when shown).
    public mutating func expire(now: Date) -> [String] {
        var withdrawn: [String] = []
        for (id, entry) in entries where entry.expiresAt <= now {
            entries[id] = nil
            if entry.presented, entry.info.kind.needsYou { withdrawn.append(id) }
        }
        return withdrawn.sorted()
    }

    public var nextDeadline: Date? {
        let due = entries.values.compactMap(\.dueAt).min()
        let expiry = entries.values.map(\.expiresAt).min()
        return [due, expiry].compactMap { $0 }.min()
    }
}
