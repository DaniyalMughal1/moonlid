import XCTest

/// Apple Watch companion (opt-in): Lock, Wake and Look through the paired
/// iPhone, each a fresh, one-time request the iPhone checks like its own
/// buttons. Look returns one small still that lives only in memory.
final class WatchCompanionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 5_000)

    private func request(_ command: WatchCommand, peer: String? = "studio", age: TimeInterval = 0,
                         nonce: String = "n1") -> WatchRequest {
        WatchRequest(command: command, peerID: peer, nonce: nonce, sentAt: now.addingTimeInterval(-age))
    }

    private func inputs(enabled: Bool = true, preview: Bool = false, locked: Bool = false, visible: Bool = false,
                        connected: String? = "studio", canLock: Bool = true, paired: Set<String> = ["studio"],
                        seen: Set<String> = []) -> WatchPolicy.Inputs {
        WatchPolicy.Inputs(watchEnabled: enabled, previewAllowed: preview, appLocked: locked, streamVisible: visible,
                           connectedPeerID: connected, canLockMac: canLock, pairedPeerIDs: paired, seenNonces: seen)
    }

    func testOffUntilTurnedOnOnTheIPhone() {
        XCTAssertEqual(WatchPolicy.decide(request(.lock), now: now, inputs: inputs(enabled: false)),
                       .refuse(.notEnabled))
        XCTAssertFalse(WatchPolicy.Refusal.notEnabled.text.isEmpty)
    }

    func testOnlyFreshOneTimeRequests() {
        XCTAssertEqual(WatchPolicy.decide(request(.lock, age: WatchPolicy.freshness + 1), now: now, inputs: inputs()),
                       .refuse(.expired), "no queued commands")
        XCTAssertEqual(WatchPolicy.decide(request(.lock, age: -3), now: now, inputs: inputs()), .refuse(.expired))
        XCTAssertEqual(WatchPolicy.decide(request(.lock), now: now, inputs: inputs(seen: ["n1"])), .refuse(.replayed))
    }

    func testAppLockComesFirst() {
        XCTAssertEqual(WatchPolicy.decide(request(.lock), now: now, inputs: inputs(locked: true)), .refuse(.appLocked))
    }

    func testLockNeedsTheNamedMacConnectedAndAllowing() {
        XCTAssertEqual(WatchPolicy.decide(request(.lock), now: now, inputs: inputs()), .lockMac("studio"))
        XCTAssertEqual(WatchPolicy.decide(request(.lock), now: now, inputs: inputs(connected: nil)), .refuse(.notConnected))
        XCTAssertEqual(WatchPolicy.decide(request(.lock, peer: "laptop"), now: now, inputs: inputs(paired: ["studio", "laptop"])),
                       .refuse(.otherMacConnected))
        XCTAssertEqual(WatchPolicy.decide(request(.lock), now: now, inputs: inputs(canLock: false)), .refuse(.notAllowedOnMac))
    }

    func testWakeNeedsANamedPairedMac() {
        XCTAssertEqual(WatchPolicy.decide(request(.wake, peer: "studio"), now: now, inputs: inputs(connected: nil)),
                       .wake("studio"))
        XCTAssertEqual(WatchPolicy.decide(request(.wake, peer: nil), now: now, inputs: inputs(connected: nil)),
                       .refuse(.noMacNamed), "no 'first Mac'")
        XCTAssertEqual(WatchPolicy.decide(request(.wake, peer: "stranger"), now: now, inputs: inputs(connected: nil)),
                       .refuse(.notPaired))
        XCTAssertEqual(WatchPolicy.decide(request(.wake), now: now, inputs: inputs()), .refuse(.alreadyConnected))
    }

    func testLookNeedsPermissionAndAVisibleStream() {
        XCTAssertEqual(WatchPolicy.decide(request(.look), now: now, inputs: inputs(preview: false, visible: true)),
                       .refuse(.previewNotAllowed))
        XCTAssertEqual(WatchPolicy.decide(request(.look), now: now, inputs: inputs(preview: true, visible: false)),
                       .refuse(.streamNotVisible))
        XCTAssertEqual(WatchPolicy.decide(request(.look), now: now, inputs: inputs(preview: true, visible: true)), .look)
    }

    func testTheStillIsSmallAndShortLived() {
        XCTAssertLessThanOrEqual(WatchPolicy.stillMaxSide, 320)
        XCTAssertLessThanOrEqual(WatchPolicy.stillMaxBytes, 64_000)
        XCTAssertEqual(WatchPolicy.stillSize(source: CGSize(width: 3024, height: 1964)).width, 320, accuracy: 0.5)
        XCTAssertEqual(WatchPolicy.stillSize(source: CGSize(width: 1000, height: 2000)).height, 320, accuracy: 0.5)
        XCTAssertEqual(WatchPolicy.stillSize(source: CGSize(width: 200, height: 100)), CGSize(width: 200, height: 100),
                       "never enlarged")
    }

    func testTheWatchForgetsTheStill() {
        var look = WatchLookState()
        let still = WatchStill(jpeg: Data([1, 2, 3]), capturedAt: now)
        look.received(still, now: now)
        XCTAssertNotNil(look.still)
        look.tick(now: now.addingTimeInterval(WatchPolicy.stillLifetime - 1))
        XCTAssertNotNil(look.still)
        look.tick(now: now.addingTimeInterval(WatchPolicy.stillLifetime + 1))
        XCTAssertNil(look.still, "expired")
        look.received(still, now: now)
        look.inactive()
        XCTAssertNil(look.still, "cleared when the watch app goes inactive")
        look.received(still, now: now)
        look.cleared()
        XCTAssertNil(look.still, "cleared when the iPhone locks, switches Macs or ends the session")
        look.received(WatchStill(jpeg: Data([1]), capturedAt: now.addingTimeInterval(-WatchPolicy.stillLifetime - 1)), now: now)
        XCTAssertNil(look.still, "an already-old still is never shown")
    }

    func testRequestsAndRepliesRoundTripWithoutExtraFields() throws {
        let original = request(.look)
        let decoded = try XCTUnwrap(WatchRequest(message: original.message))
        XCTAssertEqual(decoded, original)
        XCTAssertNil(WatchRequest(message: ["command": "shell", "nonce": "x", "sentAt": 1.0]), "only the three commands")
        XCTAssertEqual(Set(original.message.keys), ["command", "nonce", "sentAt", "peerID"])
    }
}
