import Foundation

/// A personally signed iPhone install stops opening when its provisioning
/// profile expires (7 days for a free Apple account). The app reads its own
/// profile and says so ahead of time, with the one command that refreshes it.
public enum InstallExpiry {
    public static let refreshCommand = "scripts/install.sh --iphone"
    /// Warn this far ahead.
    public static let warnAhead: TimeInterval = 2 * 24 * 3600

    /// The ExpirationDate inside `embedded.mobileprovision`: an XML plist wrapped in a CMS signature.
    public static func expirationDate(profile data: Data) -> Date? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }

    /// nil when there's nothing to say (no profile, as for App Store and TestFlight builds, or far from expiry).
    public static func notice(expires: Date?, now: Date, calendar: Calendar = .current) -> String? {
        guard let expires else { return nil }
        let left = expires.timeIntervalSince(now)
        guard left <= warnAhead else { return nil }
        if left <= 0 { return "This install has expired. On your Mac, run \(refreshCommand) with the iPhone connected." }
        let when = calendar.isDate(expires, inSameDayAs: now) ? "today"
            : calendar.isDate(expires, inSameDayAs: now.addingTimeInterval(24 * 3600)) ? "tomorrow" : "in 2 days"
        return "This install stops opening \(when). Refresh it from your Mac: \(refreshCommand), with the iPhone connected."
    }
}
