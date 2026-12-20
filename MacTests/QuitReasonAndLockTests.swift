import XCTest

/// Logout, restart and shutdown never wait for a quit prompt; Lock Mac reports what macOS did;
/// only hardware input counts as someone at the Mac.
final class QuitReasonAndLockTests: XCTestCase {
    func testOnlyLoginwindowsLogoutRestartOrShutdownIsSystemEnding() {
        let logout: UInt32 = 0x6C6F_676F, shutdown: UInt32 = 0x7368_7574
        XCTAssertTrue(QuitReason.isSystemEnding(quitReason: logout, senderBundleID: "com.apple.loginwindow"))
        XCTAssertTrue(QuitReason.isSystemEnding(quitReason: shutdown, senderBundleID: "com.apple.loginwindow"))
        XCTAssertFalse(QuitReason.isSystemEnding(quitReason: logout, senderBundleID: "com.apple.Terminal"), "another app can't skip the prompts")
        XCTAssertFalse(QuitReason.isSystemEnding(quitReason: 0x7175_6974, senderBundleID: "com.apple.loginwindow"), "an unknown reason is an ordinary quit")
        XCTAssertFalse(QuitReason.isSystemEnding(quitReason: nil, senderBundleID: "com.apple.loginwindow"))
    }

    func testLockMacReportsWhatMacOSDid() {
        XCTAssertEqual(MacScreenLock.result(posted: true, lockedAfter: true), .locked)
        XCTAssertEqual(MacScreenLock.result(posted: true, lockedAfter: false), .failed)
        XCTAssertEqual(MacScreenLock.result(posted: false, lockedAfter: false), .accessibility)
        XCTAssertEqual(LockMacResult(rawValue: "control"), .control)
    }

    func testOnlyHardwareInputCountsAsSomeoneAtTheMac() {
        XCTAssertTrue(ConsentInputPolicy.isPhysical(sourcePID: 0))
        XCTAssertFalse(ConsentInputPolicy.isPhysical(sourcePID: Int64(ProcessInfo.processInfo.processIdentifier)), "MeowDisplay's remote input")
        XCTAssertFalse(ConsentInputPolicy.isPhysical(sourcePID: 4242), "another app's synthetic input")
    }

    /// Talk used to keep its own lock flag that started "unlocked" and only changed on two
    /// notifications. It now follows the app's lock monitor, and anything but unlocked stops it.
    func testTalkStopsForEverythingButAnUnlockedMac() {
        XCTAssertFalse(MacScreenPrivacy.unlocked.stopsTalk)
        XCTAssertTrue(MacScreenPrivacy.locked.stopsTalk)
        XCTAssertTrue(MacScreenPrivacy.switchedOut.stopsTalk)
        XCTAssertTrue(MacScreenPrivacy.unknown.stopsTalk)
    }
}
