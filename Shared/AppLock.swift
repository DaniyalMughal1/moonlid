import Foundation

// App lock (optional, off by default): Face ID, Touch ID or the device
// passcode (`LocalOwnerAuthenticator`) before the stream shows or resumes,
// and again before switching Macs unless just approved. While locked, an
// opaque cover hides the Mac, takes every touch, closes the keyboard and
// Picture in Picture. The Mac's own login and lock screen are separate:
// this never stores or types a Mac password. Pure values, unit-tested on
// macOS (AppLockStateTests).

struct AppLockState: Equatable, Sendable {
    static let enabledKey = "appLock.enabled"
    /// A quick look at another app keeps the approval; longer is away.
    static let grace: TimeInterval = 15
    /// Switching Macs reuses an approval only this recent.
    static let freshForSwitch: TimeInterval = 30

    static func storedEnabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: enabledKey) }

    private(set) var enabled: Bool
    private(set) var approvedAt: Date?
    private var leftAt: Date?

    init(enabled: Bool) { self.enabled = enabled }

    var isLocked: Bool { enabled && approvedAt == nil }

    /// Turned on right after an approval (Settings asks first).
    mutating func turnOn(now: Date) {
        enabled = true
        approvedAt = now
        leftAt = nil
    }

    mutating func turnOff() {
        enabled = false
        approvedAt = nil
        leftAt = nil
    }

    mutating func approved(now: Date) {
        approvedAt = now
        leftAt = nil
    }

    /// The app went to the background. In Picture in Picture the person is still watching:
    /// away starts when the window closes.
    mutating func leftApp(now: Date, pictureInPicture: Bool = false) {
        leftAt = pictureInPicture ? nil : now
    }

    mutating func pictureInPictureEnded(now: Date, appActive: Bool) {
        if !appActive { leftAt = now }
    }

    mutating func returned(now: Date) {
        if let leftAt, now.timeIntervalSince(leftAt) > Self.grace { approvedAt = nil }
        leftAt = nil
    }

    /// The device locked: always ends the approval.
    mutating func deviceLocked() {
        approvedAt = nil
        leftAt = nil
    }

    /// Recent enough to switch Macs without asking again.
    func approvalFresh(now: Date) -> Bool {
        guard enabled else { return true }
        guard let approvedAt else { return false }
        return now.timeIntervalSince(approvedAt) <= Self.freshForSwitch
    }
}
