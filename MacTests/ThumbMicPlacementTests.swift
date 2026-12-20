import CoreGraphics
import XCTest

final class ThumbMicPlacementTests: XCTestCase {
    let safe = CGRect(x: 0, y: 44, width: 390, height: 760)
    /// Control on a portrait iPhone: two rows of keys along the bottom, the scroll rail on the right.
    var toolbar: CGRect { CGRect(x: 0, y: safe.maxY - 112, width: safe.width, height: 112) }
    var rail: CGRect { CGRect(x: safe.maxX - 28, y: safe.minY + 60, width: 28, height: safe.height - 60 - 120) }

    private func assertClear(_ frame: CGRect, of obstacles: [CGRect], file: StaticString = #filePath, line: UInt = #line) {
        for o in obstacles {
            XCTAssertFalse(frame.insetBy(dx: -8, dy: -8).intersects(o), "\(frame) touches \(o)", file: file, line: line)
        }
    }

    func testSitsInTheLowerTrailingCorner() throws {
        let frame = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: []))
        XCTAssertEqual(frame.size, CGSize(width: 52, height: 52))
        XCTAssertEqual(frame.maxX, safe.maxX - 16)
        XCTAssertEqual(frame.maxY, safe.maxY - 16)
    }

    func testMovesUpOffAControl() throws {
        let control = CGRect(x: 300, y: 700, width: 90, height: 104)
        let frame = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [control]))
        assertClear(frame, of: [control])
        XCTAssertEqual(frame.maxX, safe.maxX - 16, "stays on the trailing edge when it can")
        XCTAssertGreaterThan(frame.minY, safe.midY)
    }

    func testMovesAlongTheBottomWhenTheEdgeIsTaken() throws {
        let rail = CGRect(x: 320, y: safe.minY, width: 70, height: safe.height)
        let frame = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [rail]))
        assertClear(frame, of: [rail])
        XCTAssertEqual(frame.maxY, safe.maxY - 16)
    }

    /// The reported bug: rail + bottom toolbar returned nil, which unmounted the mic in Control.
    func testRailPlusBottomToolbarKeepsTheMicAboveTheToolbarInsetFromTheRail() throws {
        let frame = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [toolbar, rail]))
        assertClear(frame, of: [toolbar, rail])
        XCTAssertGreaterThan(frame.midY, safe.midY, "still in the thumb's half")
        XCTAssertLessThanOrEqual(frame.maxY, toolbar.minY - 8)
        XCTAssertGreaterThan(frame.maxX, rail.minX - 8 - 8 - 1, "right beside the rail, not wandering inward")
    }

    /// View Only (rail reserved, no rows) and Control (rows appear): the mic keeps its column.
    func testTheSlotKeepsItsColumnWhenControlAddsTheBottomRows() throws {
        // Without the rows the rail runs to the bottom; with them it stops above them.
        let viewOnlyRail = CGRect(x: rail.minX, y: rail.minY, width: rail.width, height: safe.maxY - rail.minY)
        let viewOnly = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [viewOnlyRail]))
        let control = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [rail, toolbar]))
        XCTAssertEqual(viewOnly.minX, control.minX)
        XCTAssertLessThanOrEqual(control.maxY, toolbar.minY - 8)
    }

    /// Control's rows arrive and leave: the mic moves up once, then keeps that slot (no bounce on Exit Control).
    func testKeepsItsSlotWhileItStaysClear() throws {
        let corner = CGRect(x: safe.maxX - 120, y: safe.maxY - 72, width: 120, height: 72)
        let first = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: []))
        let inControl = try XCTUnwrap(ThumbMicPlacement.frame(
            safe: safe, avoiding: [corner], keeping: .init(safe: safe, frame: first)))
        XCTAssertNotEqual(inControl, first, "moves off the corner button")
        assertClear(inControl, of: [corner])
        let afterExit = try XCTUnwrap(ThumbMicPlacement.frame(
            safe: safe, avoiding: [], keeping: .init(safe: safe, frame: inControl)))
        XCTAssertEqual(afterExit, inControl, "stays where the thumb learned it")
        let rotated = CGRect(x: 59, y: 0, width: 734, height: 372)
        let landscape = try XCTUnwrap(ThumbMicPlacement.frame(
            safe: rotated, avoiding: [], keeping: .init(safe: safe, frame: inControl)))
        XCTAssertEqual(landscape.maxY, rotated.maxY - 16, "a new safe area places it afresh")
        let covered = try XCTUnwrap(ThumbMicPlacement.frame(
            safe: safe, avoiding: [inControl], keeping: .init(safe: safe, frame: inControl)))
        assertClear(covered, of: [inControl])
    }

    /// Keyboard up: the safe area ends above it and the keyboard bar sits at its bottom.
    func testKeyboardOpenKeepsTheMicAboveTheKeyboardBar() throws {
        let aboveKeyboard = CGRect(x: 0, y: 44, width: 390, height: 430)
        let bar = CGRect(x: 0, y: aboveKeyboard.maxY - 48, width: 390, height: 48)
        let frame = try XCTUnwrap(ThumbMicPlacement.frame(safe: aboveKeyboard, avoiding: [bar, rail]))
        XCTAssertTrue(aboveKeyboard.contains(frame))
        assertClear(frame, of: [bar])
    }

    /// Landscape after rotation: the notch side inset, rail on the right, rows along the bottom.
    func testLandscapeWithRailAndRowsStaysMounted() throws {
        let landscape = CGRect(x: 59, y: 0, width: 734, height: 372)
        let rows = CGRect(x: 59, y: landscape.maxY - 96, width: 734, height: 96)
        let rail = CGRect(x: landscape.maxX - 28, y: 20, width: 28, height: 250)
        let frame = try XCTUnwrap(ThumbMicPlacement.frame(safe: landscape, avoiding: [rows, rail]))
        assertClear(frame, of: [rows, rail])
        XCTAssertTrue(landscape.contains(frame))
        XCTAssertGreaterThan(frame.midX, landscape.midX)
    }

    /// Crowded: the mic stays mounted on the slot covering the least, instead of disappearing.
    func testCrowdedFallsBackInsteadOfUnmounting() throws {
        let frame = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [safe]))
        XCTAssertTrue(safe.contains(frame))
        let mostlyFull = CGRect(x: 0, y: safe.minY, width: safe.width, height: safe.height - 60)
        let squeezed = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [mostlyFull]))
        let covered = mostlyFull.intersection(squeezed)
        XCTAssertLessThan(covered.isNull ? 0 : covered.width * covered.height, 52 * 52 / 2, "covers as little as it can")
    }

    func testNeverOnAFoldOrSensorHousing() throws {
        let fold = CGRect(x: 190, y: safe.minY, width: 10, height: safe.height)
        let frame = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [safe], hard: [fold]))
        XCTAssertFalse(frame.intersects(fold))
        XCTAssertNil(ThumbMicPlacement.frame(safe: safe, avoiding: [], hard: [safe]))
    }

    func testATinyWindowStillHidesIt() {
        XCTAssertNil(ThumbMicPlacement.frame(safe: CGRect(x: 0, y: 0, width: 60, height: 60), avoiding: []))
    }

    func testLeftHandedTrailingEdge() throws {
        let frame = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [], trailingIsRight: false))
        XCTAssertEqual(frame.minX, safe.minX + 16)
    }

    // MARK: Status line

    /// The reported overlap: the line beside the mic ran into Request Control at the bottom centre.
    func testStatusGoesAboveWhenRequestControlIsBeside() throws {
        let mic = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: []))
        let prompt = CGRect(x: 55, y: mic.midY - 22, width: 280, height: 44)
        let status = ThumbMicPlacement.statusFrame(button: mic, size: CGSize(width: 240, height: 52), safe: safe,
                                                   avoiding: [prompt])
        XCTAssertFalse(status.intersects(prompt))
        XCTAssertFalse(status.intersects(mic))
        XCTAssertLessThanOrEqual(status.maxY, mic.minY)
        XCTAssertTrue(safe.contains(status))
    }

    func testStatusSitsBesideTheMicWhenThatIsClear() throws {
        let mic = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: []))
        let status = ThumbMicPlacement.statusFrame(button: mic, size: CGSize(width: 240, height: 34), safe: safe, avoiding: [])
        XCTAssertEqual(status.midY, mic.midY)
        XCTAssertLessThanOrEqual(status.maxX, mic.minX)
    }

    func testStatusStaysClearOfTheControlRows() throws {
        let mic = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [toolbar, rail]))
        let status = ThumbMicPlacement.statusFrame(button: mic, size: CGSize(width: 240, height: 96), safe: safe,
                                                   avoiding: [toolbar, rail])
        XCTAssertFalse(status.intersects(toolbar))
        XCTAssertFalse(status.intersects(mic))
    }

    // MARK: Control chip

    func testChipOffersExitInControlAndRequestAfterLeaving() {
        func kind(_ state: SessionInputWireState, turnedOff: Bool = false, prompt: Bool = false,
                  live: Bool = true, pv: Int = WireProtocol.version, locked: Bool = false) -> ControlChip.Kind? {
            ControlChip.kind(sessionLive: live, macPV: pv, macState: state, macLocked: locked,
                             userTurnedOff: turnedOff, promptShowing: prompt)
        }
        XCTAssertEqual(kind(.allowed), .exit)
        XCTAssertEqual(kind(.off, turnedOff: true), .request, "after Exit Control, Request Control is one tap away")
        XCTAssertEqual(kind(.requesting, turnedOff: true), .requesting)
        XCTAssertNil(kind(.off), "the unasked Request Control prompt covers a fresh View Only session")
        XCTAssertNil(kind(.off, turnedOff: true, prompt: true), "never twice")
        XCTAssertNil(kind(.requestsDisabled, turnedOff: true))
        XCTAssertNil(kind(.allowed, live: false))
        XCTAssertNil(kind(.allowed, locked: true))
        XCTAssertNil(kind(.allowed, pv: WireProtocol.assumedWhenAbsent), "nothing before the Mac's welcome")
    }

    func testChipSitsOnTheLeadingSideAboveTheRowsClearOfTheMic() throws {
        let mic = try XCTUnwrap(ThumbMicPlacement.frame(safe: safe, avoiding: [toolbar, rail]))
        let chip = try XCTUnwrap(ThumbMicPlacement.slot(size: ControlChip.size, safe: safe, avoiding: [toolbar, rail, mic],
                                                        trailingIsRight: false))
        assertClear(chip, of: [toolbar, rail, mic])
        XCTAssertLessThan(chip.midX, safe.midX)
        XCTAssertGreaterThan(chip.midY, safe.midY)
    }
}
