import XCTest

/// Wake & Connect says what actually happened: "Waking…" only once a wake
/// packet left this iPhone, a truthful line when iOS refuses the broadcast,
/// and after connecting whether it was a reconnect, a connect after a wake
/// packet, or a display wake. Success only after the intended Mac authenticates.
final class WakeTruthTests: XCTestCase {
    private func waking() -> WakeConnectAttempt {
        var attempt = WakeConnectAttempt()
        _ = attempt.begin(peerID: "mac")
        _ = attempt.connectRequestPublished()
        return attempt
    }

    func testARefusedBroadcastIsNotCalledWaking() {
        var attempt = waking()
        XCTAssertTrue(attempt.recordWOLSent())
        attempt.recordWOLResult(delivered: false, refusedBySystem: true)
        XCTAssertEqual(attempt.wolDelivered, 0)
        XCTAssertTrue(attempt.wakeUnavailable, "every packet was refused")
        XCTAssertEqual(WakeTruth.progressLabel(stage: attempt.stage, delivered: attempt.wolDelivered,
                                               unavailable: attempt.wakeUnavailable), "Connecting… · can't send wake")
        XCTAssertNotNil(WakeTruth.unavailableNote(attempt.wakeUnavailable))
    }

    func testANetworkFailureIsNotCalledAMissingPermission() {
        var attempt = waking()
        _ = attempt.recordWOLSent()
        attempt.recordWOLResult(delivered: false, refusedBySystem: false)
        XCTAssertFalse(attempt.wakeUnavailable)
        XCTAssertEqual(WakeTruth.progressLabel(stage: attempt.stage, delivered: 0, unavailable: false), "Connecting…")
    }

    func testADeliveredPacketIsWaking() {
        var attempt = waking()
        _ = attempt.recordWOLSent()
        attempt.recordWOLResult(delivered: false, refusedBySystem: true)
        _ = attempt.recordWOLSent()
        attempt.recordWOLResult(delivered: true)
        XCTAssertEqual(attempt.wolDelivered, 1)
        XCTAssertFalse(attempt.wakeUnavailable)
        XCTAssertEqual(WakeTruth.progressLabel(stage: attempt.stage, delivered: 1, unavailable: false), "Waking…")
        XCTAssertNil(WakeTruth.unavailableNote(false))
    }

    func testANewAttemptForgetsTheLastOnesPackets() {
        var attempt = waking()
        _ = attempt.recordWOLSent()
        attempt.recordWOLResult(delivered: true)
        _ = attempt.fail("timedOut")
        _ = attempt.begin(peerID: "mac")
        XCTAssertEqual(attempt.wolDelivered, 0)
        XCTAssertFalse(attempt.wakeUnavailable)
    }

    func testOutcomesAreToldApart() {
        XCTAssertEqual(WakeTruth.outcome(delivered: 0, displayWoken: false), .reconnected)
        XCTAssertEqual(WakeTruth.outcome(delivered: 2, displayWoken: false), .connectedAfterWakePacket)
        XCTAssertEqual(WakeTruth.outcome(delivered: 0, displayWoken: true), .displayWoken)
        XCTAssertEqual(WakeTruth.outcome(delivered: 1, displayWoken: true), .displayWoken)
        let texts = Set([WakeTruth.Outcome.reconnected, .connectedAfterWakePacket, .displayWoken].map(\.text))
        XCTAssertEqual(texts.count, 3)
        XCTAssertFalse(WakeTruth.Outcome.connectedAfterWakePacket.text.contains("woke"),
                       "a wake packet doesn't prove the Mac had been asleep")
    }

    func testOnlyTheIntendedMacCompletesTheAttempt() {
        var attempt = waking()
        XCTAssertTrue(attempt.transportReady())
        XCTAssertFalse(attempt.applicationAuthenticated(generation: 1, peerID: "another"))
        XCTAssertEqual(attempt.stage, .authenticating, "a different paired Mac answering isn't success")
        XCTAssertTrue(attempt.applicationAuthenticated(generation: 1, peerID: "mac"))
    }

    func testRefusalErrorsAreRecognised() {
        XCTAssertTrue(WakeTruth.refusedBySystem(.sendFailed(EHOSTUNREACH)))
        XCTAssertTrue(WakeTruth.refusedBySystem(.sendFailed(EPERM)))
        XCTAssertTrue(WakeTruth.refusedBySystem(.sendFailed(EACCES)))
        XCTAssertFalse(WakeTruth.refusedBySystem(.sendFailed(ENETDOWN)))
        XCTAssertFalse(WakeTruth.refusedBySystem(.invalidMACAddress))
    }
}
