import Foundation
import Testing
@testable import SkydiveCore

struct InstallExpiryTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000) // Fri Jan 15 2027, 08:00 UTC
    let hour: TimeInterval = 3600
    let day: TimeInterval = 24 * 3600
    var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.locale = Locale(identifier: "en_US")
        return c
    }

    func profile(_ plist: [String: Any]) throws -> Data {
        // The plist sits between binary signature bytes.
        try Data([0x30, 0x82, 0x01, 0x00, 0xFF]) + PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            + Data([0x00, 0xA0, 0x82])
    }

    // MARK: The profile

    @Test func readsTheDateOutOfASignedProfile() throws {
        let data = try profile(["ExpirationDate": now, "Name": "Test"])
        #expect(InstallExpiry.expirationDate(profile: data) == now)
        #expect(InstallExpiry.Profile(data: data) == .expires(now))
        #expect(InstallExpiry.expirationDate(profile: Data("junk".utf8)) == nil)
    }

    @Test func tellsAMissingProfileFromAnUnreadableOne() throws {
        #expect(InstallExpiry.Profile(data: nil) == .none)
        #expect(InstallExpiry.Profile(data: Data()) == .unreadable)
        #expect(InstallExpiry.Profile(data: Data("junk".utf8)) == .unreadable)
        #expect(InstallExpiry.Profile(data: Data("<?xml version=\"1.0\"?><plist><dict>".utf8)) == .unreadable) // cut short
        #expect(try InstallExpiry.Profile(data: profile(["Name": "No date"])) == .unreadable)
        #expect(try InstallExpiry.Profile(data: profile(["ExpirationDate": "tomorrow"])) == .unreadable)
        for silent in [InstallExpiry.Profile.none, .unreadable] { #expect(silent.expires == nil) }
    }

    // MARK: The card

    @Test func saysNothingFarFromExpiryOrWithoutAProfile() {
        #expect(InstallExpiry.notice(expires: now + 5 * day, now: now) == nil)
        #expect(InstallExpiry.notice(expires: nil, now: now) == nil)
    }

    @Test func warnsWithTheRefreshCommand() throws {
        let soon = try #require(InstallExpiry.notice(expires: now + hour, now: now, calendar: utc))
        #expect(soon.contains(InstallExpiry.refreshCommand))
        #expect(soon.contains("today at 9:00"))
        #expect(try #require(InstallExpiry.notice(expires: now + 20 * hour, now: now, calendar: utc)).contains("tomorrow at 4:00"))
        #expect(try #require(InstallExpiry.notice(expires: now + 47 * hour, now: now, calendar: utc)).contains("on Sunday at 7:00"))
        let expired = try #require(InstallExpiry.notice(expires: now - 60, now: now, calendar: utc))
        #expect(expired.hasPrefix("This install has expired"))
    }

    @Test func theExactCutoffCountsAsExpired() throws {
        #expect(try #require(InstallExpiry.notice(expires: now, now: now)).hasPrefix("This install has expired"))
        #expect(try #require(InstallExpiry.notice(expires: now + 1, now: now)).hasPrefix("This install stops opening"))
        #expect(try #require(InstallExpiry.notice(expires: now - hour, now: now)).hasPrefix("This install has expired"))
        #expect(try #require(InstallExpiry.notice(expires: now - 5 * day, now: now)).hasPrefix("This install has expired"))
        #expect(InstallExpiry.notice(expires: now + 2 * day, now: now) != nil)
        #expect(InstallExpiry.notice(expires: now + 2 * day + 1, now: now) == nil)
    }

    @Test func offersRemindersOnlyWhileOneCanStillCome() {
        func card(_ left: TimeInterval, _ state: InstallExpiry.Reminders) -> InstallExpiry.Card? {
            InstallExpiry.card(expires: now + left, now: now, reminders: state, calendar: utc)
        }
        #expect(card(6 * day, .notAsked)?.action == .offerReminders)
        #expect(card(6 * day, .notAsked)?.isWarning == false)
        #expect(card(6 * day, .notAsked)?.text.contains("Thu, Jan 21 at 8:00") == true)
        #expect(card(30 * hour, .notAsked)?.action == .offerReminders) // the 24-hour one can still come
        #expect(card(20 * hour, .notAsked)?.action == nil)
        #expect(card(6 * day, .on) == nil)
        #expect(card(6 * day, .off) == nil)
        #expect(card(20 * hour, .on)?.isWarning == true)
        #expect(card(20 * hour, .off)?.isWarning == true)
        #expect(card(300 * day, .notAsked) == nil) // a paid team's profile
        #expect(InstallExpiry.card(expires: nil, now: now, reminders: .notAsked) == nil)
    }

    @Test func theCardStaysUsefulWithNotificationsOff() throws {
        let early = try #require(InstallExpiry.card(expires: now + 6 * day, now: now, reminders: .blocked, calendar: utc))
        #expect(early.action == .openSettings && !early.isWarning)
        let late = try #require(InstallExpiry.card(expires: now + 20 * hour, now: now, reminders: .blocked, calendar: utc))
        #expect(late.action == .openSettings && late.isWarning && late.text.contains(InstallExpiry.refreshCommand))
        #expect(late.text.contains("Notifications are off"))
    }

    @Test func choiceAndPermission() {
        typealias R = InstallExpiry.Reminders
        #expect(R(choice: nil, permission: .notAsked) == .notAsked)
        #expect(R(choice: nil, permission: .granted) == .notAsked) // allowed for agent alerts: still the owner's choice
        #expect(R(choice: nil, permission: .denied) == .blocked)
        #expect(R(choice: true, permission: .granted) == .on)
        #expect(R(choice: true, permission: .denied) == .blocked)
        #expect(R(choice: true, permission: .notAsked) == .notAsked)
        for permission in [R.Permission.notAsked, .denied, .granted] { #expect(R(choice: false, permission: permission) == .off) }
    }

    // MARK: Reminders

    @Test func remindsTwoDaysAndOneDayBefore() {
        let expires = now + 7 * day
        let all = InstallExpiry.reminders(expires: expires, now: now, calendar: utc)
        #expect(all.map(\.fireDate) == [expires - 48 * hour, expires - 24 * hour])
        #expect(Set(all.map(\.id)).count == 2)
        #expect(all.allSatisfy { $0.body.contains(InstallExpiry.refreshCommand) && $0.body.contains("Fri, Jan 22 at 8:00") })
        #expect(InstallExpiry.reminders(expires: now + 30 * hour, now: now).map(\.fireDate) == [now + 6 * hour])
        #expect(InstallExpiry.reminders(expires: now + 24 * hour, now: now).isEmpty) // due this second: the card says it
        #expect(InstallExpiry.reminders(expires: now - hour, now: now).isEmpty)
        #expect(InstallExpiry.reminders(expires: nil, now: now).isEmpty)
    }

    func held(_ expires: Date) -> [InstallExpiry.Held] {
        InstallExpiry.reminders(expires: expires, now: now).map { .init(id: $0.id, expires: $0.expires) }
    }

    @Test func schedulesOnceAndThenLeavesThemAlone() {
        let expires = now + 7 * day
        let first = InstallExpiry.plan(expires: expires, now: now, reminders: .on, waiting: [], shown: [])
        #expect(first.add.count == 2 && first.cancel.isEmpty && first.clear.isEmpty)
        #expect(InstallExpiry.plan(expires: expires, now: now, reminders: .on, waiting: held(expires), shown: []) == .init())
    }

    @Test func aRenewedProfileReplacesTheOldReminders() {
        let old = now + 30 * hour, new = now + 7 * day
        let shown = [InstallExpiry.Held(id: InstallExpiry.reminderPrefix + "48h", expires: old)]
        let plan = InstallExpiry.plan(expires: new, now: now, reminders: .on, waiting: held(old), shown: shown)
        #expect(plan.cancel == [InstallExpiry.reminderPrefix + "24h"])
        #expect(plan.clear == [InstallExpiry.reminderPrefix + "48h"])
        #expect(plan.add.map(\.expires) == [new, new])
        // The same deadline again: a reminder that was already shown stays, and doesn't come twice.
        let same = InstallExpiry.plan(expires: old, now: now, reminders: .on, waiting: held(old), shown: shown)
        #expect(same == .init())
    }

    @Test func turningThemOffOrLosingTheProfileCancelsThem() {
        let expires = now + 7 * day
        for state in [InstallExpiry.Reminders.off, .notAsked] {
            let plan = InstallExpiry.plan(expires: expires, now: now, reminders: state, waiting: held(expires), shown: [])
            #expect(plan.cancel.count == 2 && plan.add.isEmpty)
        }
        let store = InstallExpiry.plan(expires: nil, now: now, reminders: .on, waiting: held(expires), shown: held(expires))
        #expect(store.cancel.count == 2 && store.clear.count == 2 && store.add.isEmpty)
    }

    @Test func deniedNotificationsScheduleNothingNew() {
        let expires = now + 7 * day
        #expect(InstallExpiry.plan(expires: expires, now: now, reminders: .blocked, waiting: [], shown: []) == .init())
        #expect(InstallExpiry.plan(expires: expires, now: now, reminders: .blocked, waiting: held(expires), shown: []) == .init())
        let stale = InstallExpiry.plan(expires: expires, now: now, reminders: .blocked, waiting: held(now + 3 * day), shown: [])
        #expect(stale.cancel.count == 2 && stale.add.isEmpty)
    }

    @Test func neverTouchesOtherNotifications() {
        let alert = [InstallExpiry.Held(id: "agent-alert", expires: nil)]
        #expect(InstallExpiry.plan(expires: nil, now: now, reminders: .off, waiting: alert, shown: alert) == .init())
    }
}
