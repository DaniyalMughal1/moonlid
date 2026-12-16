import Foundation
import Testing
@testable import SkydiveCore

struct InstallExpiryTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }

    @Test func readsTheDateOutOfASignedProfile() throws {
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["ExpirationDate": now, "Name": "Test"], format: .xml, options: 0)
        // The plist sits between binary signature bytes.
        let wrapped = Data([0x30, 0x82, 0x01, 0x00, 0xFF]) + plist + Data([0x00, 0xA0, 0x82])
        #expect(InstallExpiry.expirationDate(profile: wrapped) == now)
        #expect(InstallExpiry.expirationDate(profile: Data("junk".utf8)) == nil)
    }

    @Test func saysNothingFarFromExpiryOrWithoutAProfile() {
        #expect(InstallExpiry.notice(expires: now.addingTimeInterval(5 * 24 * 3600), now: now) == nil)
        #expect(InstallExpiry.notice(expires: nil, now: now) == nil)
    }

    @Test func warnsWithTheRefreshCommand() throws {
        let soon = try #require(InstallExpiry.notice(expires: now.addingTimeInterval(3600), now: now, calendar: utc))
        #expect(soon.contains(InstallExpiry.refreshCommand))
        let expired = try #require(InstallExpiry.notice(expires: now.addingTimeInterval(-60), now: now, calendar: utc))
        #expect(expired.hasPrefix("This install has expired"))
    }
}
