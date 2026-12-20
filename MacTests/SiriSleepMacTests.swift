import XCTest

/// Sleep Mac from Siri or Shortcuts: always a named paired Mac, always opened
/// in Moonlid for local authentication and the usual confirmation, never in
/// the background, never kept for later, never "the first Mac".
final class SiriSleepMacTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)
    private func request(_ peer: String = "studio", age: TimeInterval = 0) -> SiriSleepRequest {
        SiriSleepRequest(peerID: peer, name: "Studio", madeAt: now.addingTimeInterval(-age))
    }

    private func step(_ r: SiriSleepRequest, paired: Set<String> = ["studio", "laptop"], connected: String? = "studio",
                      canSleep: Bool = true, locked: Bool = false) -> SiriSleepMacPolicy.Step {
        SiriSleepMacPolicy.next(request: r, now: now, pairedPeerIDs: paired, connectedPeerID: connected,
                                canSleepMac: canSleep, appLocked: locked)
    }

    func testConnectedToTheNamedMacAsksForTheUsualConfirmation() {
        XCTAssertEqual(step(request()), .authenticateThenConfirm("studio"))
    }

    func testOnlyPairedMacs() {
        XCTAssertEqual(step(request("stranger")), .notPaired, "no name-based trust, no 'first Mac' fallback")
    }

    func testStaleRequestsAreDropped() {
        XCTAssertEqual(step(request(age: SiriSleepMacPolicy.freshness + 1)), .expired, "no stale queue")
        XCTAssertEqual(step(request(age: -5)), .expired, "a request from the future isn't trusted either")
    }

    func testAppLockComesFirst() {
        XCTAssertEqual(step(request(), locked: true), .unlockFirst)
    }

    func testNotConnectedOpensMoonlidToConnectThatMac() {
        XCTAssertEqual(step(request(), connected: nil), .connectFirst("studio"))
    }

    func testConnectedToAnotherMacNeverSwitchesBySelf() {
        XCTAssertEqual(step(request(), connected: "laptop"), .otherMacConnected("studio"))
    }

    func testTheMacMustAllowIt() {
        XCTAssertEqual(step(request(), canSleep: false), .notAllowedOnMac,
                       "opt-in off or an older Mac: the host check stays on the Mac")
    }

    func testEveryStepHasWords() {
        let steps: [SiriSleepMacPolicy.Step] = [.authenticateThenConfirm("a"), .notPaired, .expired, .unlockFirst,
                                                .connectFirst("a"), .otherMacConnected("a"), .notAllowedOnMac]
        for step in steps { XCTAssertFalse(SiriSleepMacPolicy.text(step, macName: "Studio").isEmpty) }
    }
}
