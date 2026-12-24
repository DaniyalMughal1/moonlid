import SkydiveCore
import SwiftUI
import UIKit
import UserNotifications

/// Local notifications 48 and 24 hours before a personally signed install
/// stops opening, so the owner hears about it without opening the app
/// (`InstallExpiry` decides which; this only asks iOS). They're scheduled on
/// the iPhone itself: no server, no push, nothing in the background. Checked
/// at launch and whenever the app comes to the front, so an install renewed
/// from the Mac moves them to its new date the first time it opens.
@MainActor
final class InstallReminders: ObservableObject {
    static let shared = InstallReminders()
    private static let choiceKey = "installExpiry.reminders.v1"
    private static let deadlineKey = "installExpires"

    /// Read once: the profile can't change while the app runs.
    let profile: InstallExpiry.Profile
    @Published private(set) var state = InstallExpiry.Reminders.off
    /// The last check: Home's line is worded for this moment.
    @Published private(set) var checkedAt = Date()
    private var work: Task<Void, Never>?
    private let defaults = UserDefaults.standard

    private init() {
        #if DEBUG
        // QA only (a Simulator build has no profile): seconds since 1970.
        if let test = ProcessInfo.processInfo.environment["MOONLID_UITEST_INSTALL_EXPIRES"].flatMap(TimeInterval.init) {
            profile = .expires(Date(timeIntervalSince1970: test))
            return
        }
        #endif
        let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
        // A file that's there but can't be read is unreadable, not missing.
        profile = InstallExpiry.Profile(data: url.map { (try? Data(contentsOf: $0)) ?? Data() })
        if profile == .unreadable { Log.info("install expiry: the signing profile can't be read; no warning or reminders") }
    }

    /// Home's line, or nil. Until the first check is done `state` is off: a warning shows, an offer waits.
    var card: InstallExpiry.Card? { InstallExpiry.card(expires: profile.expires, now: checkedAt, reminders: state) }

    func refresh() { enqueue { await $0.sync() } }

    func setOn(_ on: Bool) {
        defaults.set(on, forKey: Self.choiceKey)
        enqueue { me in
            let center = UNUserNotificationCenter.current()
            if on, await center.notificationSettings().authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
                AgentAlertCenter.shared.refreshAuthorization()
            }
            await me.sync()
        }
    }

    /// One at a time: two checks at launch must not both see "nothing scheduled".
    private func enqueue(_ step: @escaping @MainActor (InstallReminders) async -> Void) {
        let previous = work
        work = Task { [self] in
            await previous?.value
            await step(self)
        }
    }

    private func sync() async {
        let center = UNUserNotificationCenter.current()
        let permission: InstallExpiry.Reminders.Permission = switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: .granted
        }
        let next = InstallExpiry.Reminders(choice: defaults.object(forKey: Self.choiceKey) as? Bool, permission: permission)
        let now = Date()
        let plan = InstallExpiry.plan(
            expires: profile.expires, now: now, reminders: next,
            waiting: await center.pendingNotificationRequests().map(Self.held),
            shown: await center.deliveredNotifications().map { Self.held($0.request) })
        if !plan.cancel.isEmpty { center.removePendingNotificationRequests(withIdentifiers: plan.cancel) }
        if !plan.clear.isEmpty { center.removeDeliveredNotifications(withIdentifiers: plan.clear) }
        for reminder in plan.add {
            do { try await center.add(Self.request(reminder)) } catch {
                Log.info("install expiry: a reminder couldn't be scheduled (\(error.localizedDescription))")
            }
        }
        if !plan.isEmpty {
            Log.info("install expiry: reminders added=\(plan.add.count) cancelled=\(plan.cancel.count) cleared=\(plan.clear.count)")
        }
        state = next
        checkedAt = now
    }

    private static func held(_ request: UNNotificationRequest) -> InstallExpiry.Held {
        .init(id: request.identifier,
              expires: (request.content.userInfo[deadlineKey] as? TimeInterval).map(Date.init(timeIntervalSince1970:)))
    }

    private static func request(_ reminder: InstallExpiry.Reminder) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = reminder.title
        content.body = reminder.body
        content.sound = .default
        content.threadIdentifier = "moonlid-install"
        content.userInfo = [deadlineKey: reminder.expires.timeIntervalSince1970]
        // A moment, not a wall-clock time: right even if the iPhone changes time zone.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        var at = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: reminder.fireDate)
        at.timeZone = calendar.timeZone
        at.calendar = calendar
        return UNNotificationRequest(identifier: reminder.id, content: content,
                                     trigger: UNCalendarNotificationTrigger(dateMatching: at, repeats: false))
    }
}

/// The Macs card's line about this install: the warning, or the offer to be reminded.
struct InstallExpiryCardRow: View {
    @ObservedObject private var reminders = InstallReminders.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let card = reminders.card {
            VStack(alignment: .leading, spacing: 4) {
                Label(card.text, systemImage: card.isWarning ? "clock.badge.exclamationmark" : "clock")
                    .font(.footnote)
                    .foregroundStyle(card.isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("idle.installExpiry")
                switch card.action {
                case .offerReminders:
                    HStack(spacing: 20) {
                        Button("Remind Me") { reminders.setOn(true) }.accessibilityIdentifier("idle.installExpiry.remind")
                        Button("Not Now") { reminders.setOn(false) }.foregroundStyle(.secondary)
                    }
                    .modifier(CardLinks())
                case .openSettings:
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .modifier(CardLinks())
                case nil:
                    EmptyView()
                }
            }
            .padding(.vertical, 8)
        }
    }

    private struct CardLinks: ViewModifier {
        func body(content: Content) -> some View {
            content.font(.footnote.weight(.semibold)).buttonStyle(.borderless).frame(minHeight: 32)
        }
    }
}

/// Settings ▸ General: only for an install that expires.
struct InstallReminderSettingsSection: View {
    @ObservedObject private var reminders = InstallReminders.shared

    var body: some View {
        if let expires = reminders.profile.expires {
            Section {
                Toggle("Renewal Reminders", isOn: Binding(get: { reminders.state == .on }, set: { reminders.setOn($0) }))
                    .disabled(reminders.state == .blocked)
                    .settingsAnchor("renewalReminders")
                if reminders.state == .blocked {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            } footer: {
                Text(reminders.state == .blocked
                    ? "Notifications are off for Moonlid. This install opens until \(expires.formatted(date: .abbreviated, time: .shortened)); the warning shows only on Home."
                    : "This install opens until \(expires.formatted(date: .abbreviated, time: .shortened)). Moonlid can remind you 2 days and 1 day before, so you can renew it from your Mac.")
            }
        }
    }
}
