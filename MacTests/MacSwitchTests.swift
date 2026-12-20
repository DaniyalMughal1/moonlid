import XCTest

/// Switch Macs from Session Actions: only paired Macs, one session at a time,
/// the old one fully left before the new one starts, and on failure the
/// person chooses Retry or Return: never an automatic fallback.
final class MacSwitchTests: XCTestCase {
    private let rows = [(peerID: "a", name: "Studio"), (peerID: "b", name: "Laptop"),
                        (peerID: "c", name: "Office"), (peerID: "d", name: "Old")]

    func testChoicesShowEachPairedMacsState() {
        let choices = MacSwitchPolicy.choices(rows: rows, currentPeerID: "a", nearby: ["b", "d"], remote: ["c"],
                                              switchedOut: ["d"])
        XCTAssertEqual(choices.map(\.peerID), ["a", "b", "c", "d"], "the paired list's own order")
        XCTAssertEqual(choices.map(\.reach), [.current, .nearby, .remote, .unavailable])
        XCTAssertEqual(choices.map { MacSwitchPolicy.selectable($0) }, [false, true, true, false])
        XCTAssertFalse(MacSwitchPolicy.choices(rows: rows, currentPeerID: "a", nearby: [], remote: [], switchedOut: [])
            .contains { MacSwitchPolicy.selectable($0) }, "nothing reachable: nothing to pick")
    }

    func testOnlyPairedMacsAreListed() {
        let choices = MacSwitchPolicy.choices(rows: rows, currentPeerID: "a", nearby: ["stranger"], remote: [], switchedOut: [])
        XCTAssertFalse(choices.contains { $0.peerID == "stranger" }, "a Mac nearby that isn't paired never appears")
    }

    func testTransfersAndTalkAskBeforeLeaving() {
        XCTAssertNil(MacSwitchPolicy.interruption(activeTransfers: 0, talking: false))
        XCTAssertNotNil(MacSwitchPolicy.interruption(activeTransfers: 2, talking: false))
        XCTAssertNotNil(MacSwitchPolicy.interruption(activeTransfers: 0, talking: true))
    }

    func testTheOldSessionIsLeftBeforeTheNewOneStarts() {
        var flow = MacSwitchFlow()
        XCTAssertEqual(flow.choose(target: "b", from: "a", needsConfirmation: false), .leave(from: "a"))
        XCTAssertEqual(flow.phase, .leaving(target: "b", from: "a"))
        XCTAssertNil(flow.choose(target: "c", from: "a", needsConfirmation: false), "one switch at a time")
        XCTAssertEqual(flow.left(), .connect("b"))
        XCTAssertEqual(flow.phase, .connecting(target: "b", from: "a"))
        flow.connected(peerID: "b")
        XCTAssertEqual(flow.phase, .idle)
    }

    func testConfirmationWhenSomethingWouldStop() {
        var flow = MacSwitchFlow()
        XCTAssertNil(flow.choose(target: "b", from: "a", needsConfirmation: true))
        XCTAssertEqual(flow.phase, .confirming(target: "b", from: "a"))
        flow.cancel()
        XCTAssertEqual(flow.phase, .idle, "cancel keeps the session as it was")
        _ = flow.choose(target: "b", from: "a", needsConfirmation: true)
        XCTAssertEqual(flow.confirm(), .leave(from: "a"))
    }

    func testFailureOffersRetryOrReturnAndNeverFallsBack() {
        var flow = MacSwitchFlow()
        _ = flow.choose(target: "b", from: "a", needsConfirmation: false)
        _ = flow.left()
        flow.connectFailed(peerID: "c")
        XCTAssertEqual(flow.phase, .connecting(target: "b", from: "a"), "another Mac's failure isn't this switch's")
        flow.connectFailed(peerID: "b")
        XCTAssertEqual(flow.phase, .failed(target: "b", from: "a"), "waits for the person: no automatic return")
        XCTAssertEqual(flow.retry(), .connect("b"))
        flow.connectFailed(peerID: "b")
        XCTAssertEqual(flow.returnToPrevious(), .connect("a"))
        XCTAssertEqual(flow.phase, .connecting(target: "a", from: nil))
        flow.connectFailed(peerID: "a")
        XCTAssertEqual(flow.phase, .failed(target: "a", from: nil))
        XCTAssertNil(flow.returnToPrevious(), "nothing further back")
        flow.dismiss()
        XCTAssertEqual(flow.phase, .idle)
    }

    func testTheCurrentMacIsNotATarget() {
        var flow = MacSwitchFlow()
        XCTAssertNil(flow.choose(target: "a", from: "a", needsConfirmation: false))
        XCTAssertEqual(flow.phase, .idle)
    }
}
