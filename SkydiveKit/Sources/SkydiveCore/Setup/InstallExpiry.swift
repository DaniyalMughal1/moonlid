import Foundation

/// A personally signed iPhone install stops opening when its provisioning
/// profile expires (7 days after Apple issues it, for a free account), and iOS
/// says only “Moonlid” Is No Longer Available. The app reads its own profile
/// and warns ahead of time: on the Macs card, and with two local
/// notifications the owner turns on. It can't renew itself; a Mac does that.
public enum InstallExpiry {
    public static let refreshCommand = "scripts/install.sh --iphone"
    /// The Macs card warns this far ahead.
    public static let warnAhead: TimeInterval = 48 * 3600
    /// Reminders come this long before the install stops opening.
    public static let reminderLeads: [TimeInterval] = [48 * 3600, 24 * 3600]
    /// Reminders are offered this far ahead (a paid team's profile lasts a year: nothing to say yet).
    public static let offerAhead: TimeInterval = 14 * 24 * 3600

    // MARK: The profile

    public enum Profile: Equatable, Sendable {
        /// No profile in the app: App Store, TestFlight and Simulator builds. Never expires this way.
        case none
        /// There is one, but no date could be read from it. Nothing is claimed about it.
        case unreadable
        case expires(Date)

        /// `data`: the contents of `embedded.mobileprovision`, nil when the app has none.
        public init(data: Data?) {
            guard let data else { self = .none; return }
            self = InstallExpiry.expirationDate(profile: data).map(Profile.expires) ?? .unreadable
        }

        public var expires: Date? {
            if case .expires(let date) = self { return date }
            return nil
        }
    }

    /// The ExpirationDate inside `embedded.mobileprovision`: an XML plist wrapped in a CMS signature.
    public static func expirationDate(profile data: Data) -> Date? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }

    // MARK: The warning on the Macs card

    /// nil when there's nothing to say (no profile, as for App Store and TestFlight builds, or far from expiry).
    public static func notice(expires: Date?, now: Date, calendar: Calendar = .current) -> String? {
        guard let expires, expires.timeIntervalSince(now) <= warnAhead else { return nil }
        let renew = "On your Mac, run \(refreshCommand) in your Moonlid folder, with this iPhone connected and unlocked."
        if expires <= now { return "This install has expired. \(renew)" }
        return "This install stops opening \(day(expires, now: now, calendar: calendar)) at \(time(expires, calendar)). \(renew)"
    }

    /// What the owner chose, and what iOS allows.
    public enum Reminders: Equatable, Sendable {
        case notAsked, off, on
        /// Notifications are off for Moonlid in Settings, so the card is the only warning.
        case blocked

        public enum Permission: Sendable { case notAsked, denied, granted }

        /// `choice`: nil until the owner answers the offer.
        public init(choice: Bool?, permission: Permission) {
            switch (choice, permission) {
            case (false, _): self = .off
            case (_, .denied): self = .blocked
            case (true, .granted): self = .on
            case (nil, _), (true, .notAsked): self = .notAsked
            }
        }
    }

    public struct Card: Equatable, Sendable {
        public enum Action: Equatable, Sendable { case offerReminders, openSettings }
        public var text: String
        public var isWarning: Bool
        public var action: Action?
    }

    /// The Macs card's line about this install, or nil for none.
    public static func card(expires: Date?, now: Date, reminders: Reminders, calendar: Calendar = .current) -> Card? {
        guard let expires else { return nil }
        let left = expires.timeIntervalSince(now)
        if let notice = notice(expires: expires, now: now, calendar: calendar) {
            if left > 0, reminders == .blocked {
                return Card(text: "\(notice) Notifications are off for Moonlid, so this is the only warning.",
                            isWarning: true, action: .openSettings)
            }
            // Worth offering only while a reminder can still come.
            let canRemind = !Self.reminders(expires: expires, now: now, calendar: calendar).isEmpty
            return Card(text: notice, isWarning: true, action: reminders == .notAsked && canRemind ? .offerReminders : nil)
        }
        guard left <= offerAhead else { return nil }
        let until = "This install opens until \(date(expires, calendar)) at \(time(expires, calendar))."
        switch reminders {
        case .notAsked:
            return Card(text: "\(until) Moonlid can remind you 2 days and 1 day before.", isWarning: false, action: .offerReminders)
        case .blocked:
            return Card(text: "\(until) Notifications are off for Moonlid, so the warning shows only here.",
                        isWarning: false, action: .openSettings)
        case .on, .off:
            return nil
        }
    }

    // MARK: Reminders

    public struct Reminder: Equatable, Sendable {
        public var id: String
        /// The deadline it was made for.
        public var expires: Date
        public var fireDate: Date
        public var title: String
        public var body: String
    }

    public static let reminderPrefix = "moonlid.installExpiry."

    /// The reminders still to come. One fixed ID per lead time, so a new one replaces the old.
    public static func reminders(expires: Date?, now: Date, calendar: Calendar = .current) -> [Reminder] {
        guard let expires else { return [] }
        return reminderLeads.compactMap { lead in
            let fire = expires.addingTimeInterval(-lead)
            guard fire > now else { return nil }
            return Reminder(
                id: "\(reminderPrefix)\(Int(lead / 3600))h", expires: expires, fireDate: fire,
                title: "Moonlid stops opening \(lead > 24 * 3600 ? "in 2 days" : "tomorrow")",
                body: "It opens until \(date(expires, calendar)) at \(time(expires, calendar)). Connect this iPhone to your Mac "
                    + "and run \(refreshCommand) in your Moonlid folder.")
        }
    }

    /// A reminder iOS already has, waiting or shown.
    public struct Held: Equatable, Sendable {
        public var id: String
        public var expires: Date?
        public init(id: String, expires: Date?) { self.id = id; self.expires = expires }
    }

    public struct Plan: Equatable, Sendable {
        /// Waiting reminders to cancel: turned off, or made for another deadline.
        public var cancel: [String] = []
        /// Shown reminders to take out of Notification Center: the install was renewed since.
        public var clear: [String] = []
        public var add: [Reminder] = []
        public var isEmpty: Bool { cancel.isEmpty && clear.isEmpty && add.isEmpty }
    }

    /// What to change so iOS holds exactly the reminders this install needs. Running it again changes nothing.
    public static func plan(expires: Date?, now: Date, reminders state: Reminders, waiting: [Held], shown: [Held],
                            calendar: Calendar = .current) -> Plan {
        let wanted = state == .on || state == .blocked ? reminders(expires: expires, now: now, calendar: calendar) : []
        let mine = waiting.filter { $0.id.hasPrefix(reminderPrefix) }
        let kept = mine.filter { held in wanted.contains { $0.id == held.id && same($0.expires, held.expires) } }
        return Plan(
            cancel: mine.filter { !kept.contains($0) }.map(\.id),
            clear: shown.filter { $0.id.hasPrefix(reminderPrefix) && !same($0.expires, expires) }.map(\.id),
            // iOS refuses new ones while notifications are off; the ones it has stay for when they're back on.
            add: state == .on ? wanted.filter { reminder in !kept.contains { $0.id == reminder.id } } : [])
    }

    // MARK: Words

    /// Profiles carry whole seconds.
    private static func same(_ a: Date?, _ b: Date?) -> Bool {
        a.map { Int($0.timeIntervalSince1970) } == b.map { Int($0.timeIntervalSince1970) }
    }

    private static func day(_ expires: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(expires, inSameDayAs: now) { return "today" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(expires, inSameDayAs: tomorrow) { return "tomorrow" }
        return "on \(expires.formatted(style(calendar).weekday(.wide)))"
    }

    private static func date(_ date: Date, _ calendar: Calendar) -> String {
        date.formatted(style(calendar).weekday(.abbreviated).month(.abbreviated).day())
    }

    private static func time(_ date: Date, _ calendar: Calendar) -> String {
        date.formatted(style(calendar).hour().minute())
    }

    private static func style(_ calendar: Calendar) -> Date.FormatStyle {
        Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone)
    }
}
