import XCTest

/// The optional app lock (Face ID, Touch ID or the device passcode): locked
/// at launch, after the device locks or a longer absence, and asked again
/// before switching Macs unless just approved. Off by default.
final class AppLockStateTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testOffNeverLocks() {
        var lock = AppLockState(enabled: false)
        XCTAssertFalse(lock.isLocked)
        lock.deviceLocked()
        XCTAssertFalse(lock.isLocked)
        XCTAssertTrue(lock.approvalFresh(now: t0), "nothing to ask for")
    }

    func testOnStartsLockedUntilApproved() {
        var lock = AppLockState(enabled: true)
        XCTAssertTrue(lock.isLocked, "a launch shows nothing until approved")
        lock.approved(now: t0)
        XCTAssertFalse(lock.isLocked)
    }

    func testTurningItOnFollowsAnApproval() {
        var lock = AppLockState(enabled: false)
        lock.turnOn(now: t0)
        XCTAssertTrue(lock.enabled)
        XCTAssertFalse(lock.isLocked, "the approval that turned it on counts")
        lock.turnOff()
        XCTAssertFalse(lock.enabled)
    }

    func testABriefAppSwitchKeepsTheApprovalALongerOneDoesNot() {
        var lock = AppLockState(enabled: true)
        lock.approved(now: t0)
        lock.leftApp(now: t0)
        lock.returned(now: t0 + AppLockState.grace - 1)
        XCTAssertFalse(lock.isLocked)
        lock.leftApp(now: t0 + 100)
        lock.returned(now: t0 + 100 + AppLockState.grace + 1)
        XCTAssertTrue(lock.isLocked, "a stale approval is never reused")
    }

    func testDeviceLockEndsTheApprovalAtOnce() {
        var lock = AppLockState(enabled: true)
        lock.approved(now: t0)
        lock.deviceLocked()
        XCTAssertTrue(lock.isLocked)
    }

    func testPictureInPictureKeepsTheApprovalUntilItCloses() {
        var lock = AppLockState(enabled: true)
        lock.approved(now: t0)
        lock.leftApp(now: t0, pictureInPicture: true)
        lock.returned(now: t0 + 600)
        XCTAssertFalse(lock.isLocked, "watching in the window isn't being away")
        lock.leftApp(now: t0 + 700, pictureInPicture: true)
        lock.pictureInPictureEnded(now: t0 + 710, appActive: false)
        lock.returned(now: t0 + 710 + AppLockState.grace + 1)
        XCTAssertTrue(lock.isLocked, "away counts from when the window closed")
        // The device locking ends it even while the window is up.
        lock.approved(now: t0 + 800)
        lock.leftApp(now: t0 + 800, pictureInPicture: true)
        lock.deviceLocked()
        XCTAssertTrue(lock.isLocked)
    }

    func testSwitchingMacsNeedsAFreshApproval() {
        var lock = AppLockState(enabled: true)
        lock.approved(now: t0)
        XCTAssertTrue(lock.approvalFresh(now: t0 + AppLockState.freshForSwitch - 1))
        XCTAssertFalse(lock.approvalFresh(now: t0 + AppLockState.freshForSwitch + 1))
        lock.deviceLocked()
        XCTAssertFalse(lock.approvalFresh(now: t0))
    }

    func testLockedHidesPictureInPicture() {
        var conditions = ReceiverPictureInPictureConditions(
            preferenceEnabled: true, systemSupported: true, rendersThroughDisplayLayer: true,
            receiverSurfaceShown: true, sessionPhase: .connected, videoEnabled: true)
        XCTAssertTrue(conditions.hostsController)
        conditions.appLocked = true
        XCTAssertFalse(conditions.hostsController, "no window of the Mac while the app is locked")
        XCTAssertFalse(conditions.sustainsActiveWindow)
    }

    func testStoredSettingIsOffByDefault() {
        let defaults = UserDefaults(suiteName: "AppLockStateTests-\(UUID().uuidString)")!
        XCTAssertFalse(AppLockState.storedEnabled(defaults))
        defaults.set(true, forKey: AppLockState.enabledKey)
        XCTAssertTrue(AppLockState.storedEnabled(defaults))
    }
}
