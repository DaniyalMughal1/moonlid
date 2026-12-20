import Combine
import CoreGraphics
import XCTest

/// Receiver chrome layering (Shared/WorkspaceFloats.swift, `WorkspaceFloatLayering`): a float's
/// window is pixels in the video while every outline, title pill and handle is drawn above the
/// video, so the chrome behind a float must step aside where that float is. The cases mirror the
/// owner's iPad screenshots of 2026-11-05 (two overlapping floats over two panes).
final class WorkspaceFloatLayeringTests: XCTestCase {
    // iPad landscape picture in points, two panes split at x = 628.
    private let calendar = WorkspaceRect(x: 160, y: 440, width: 660, height: 438)    // front (IMG_1761)
    private let chrome = WorkspaceRect(x: 187, y: 222, width: 472, height: 256)      // behind it

    func testAFloatCoversItsWindowAndItsTitlePill() {
        let occluder = WorkspaceFloatLayering.occluder(calendar)
        XCTAssertEqual(occluder.y, calendar.y - WorkspaceFloatLayering.pillReach)
        XCTAssertEqual(occluder.maxY, calendar.maxY)
        let pill = WorkspaceFloatLayering.pillBounds(calendar)
        XCTAssertEqual(pill.midX, calendar.midX, accuracy: 1e-9)
        XCTAssertEqual(pill.midY, calendar.y, accuracy: 1e-9, "the pill straddles the top edge")
        XCTAssertLessThanOrEqual(pill.width, 280 + 34 + 1e-9, "never wider than the widest pill")
        // A very narrow float still has a pill wide enough for its icon, title and ⋯.
        XCTAssertGreaterThanOrEqual(WorkspaceFloatLayering.pillBounds(WorkspaceRect(x: 0, y: 40, width: 60, height: 60)).width, 90)
    }

    /// IMG_1761: the back float's lower grips and grabber sat over the Calendar float in front.
    func testTheBackFloatsHandlesAndPillHideUnderTheFrontFloat() {
        let covers = WorkspaceFloatLayering.covers(backToFront: [chrome, calendar])
        XCTAssertEqual(covers.count, 2)
        XCTAssertTrue(covers[1].isEmpty, "nothing covers the front float")
        // Its lower-left grip (44 pt around the corner) and grabber fall inside the Calendar float.
        let grip = WorkspaceRect(x: chrome.x - 28, y: chrome.maxY - 16, width: 44, height: 44)
        let grabber = WorkspaceRect(x: chrome.midX - 38, y: chrome.maxY - 4, width: 76, height: 28)
        XCTAssertTrue(WorkspaceFloatLayering.isCovered(grip, by: covers[0]))
        XCTAssertTrue(WorkspaceFloatLayering.isCovered(grabber, by: covers[0]))
        // Its title pill is above the Calendar float: it stays.
        XCTAssertFalse(WorkspaceFloatLayering.isCovered(WorkspaceFloatLayering.pillBounds(chrome), by: covers[0]))
    }

    /// IMG_1758: the back float's title pill drew over the front float.
    func testATitlePillUnderAFloatInFrontIsCovered() {
        let front = WorkspaceRect(x: 330, y: 52, width: 586, height: 390)
        let back = WorkspaceRect(x: 165, y: 194, width: 472, height: 258)
        let covers = WorkspaceFloatLayering.covers(backToFront: [back, front])
        XCTAssertTrue(WorkspaceFloatLayering.isCovered(WorkspaceFloatLayering.pillBounds(back), by: covers[0]))
        XCTAssertFalse(WorkspaceFloatLayering.isCovered(WorkspaceFloatLayering.pillBounds(front), by: covers[1]))
    }

    func testTouchingEdgesAndSliversDontCountAsCovered() {
        let a = WorkspaceRect(x: 0, y: 0, width: 100, height: 100)
        XCTAssertFalse(WorkspaceFloatLayering.isCovered(a, by: [WorkspaceRect(x: 100, y: 0, width: 50, height: 50)]), "only touching")
        XCTAssertFalse(WorkspaceFloatLayering.isCovered(a, by: [WorkspaceRect(x: 99.8, y: 0, width: 50, height: 50)]), "a sliver")
        XCTAssertTrue(WorkspaceFloatLayering.isCovered(a, by: [WorkspaceRect(x: 90, y: 90, width: 50, height: 50)]))
        XCTAssertFalse(WorkspaceFloatLayering.isCovered(a, by: []))
    }

    /// IMG_1761: the vertical divider between the panes ran through the Calendar float. Its touch
    /// strip keeps only the parts above and below the float (and the float's title band).
    func testADividerTakesTouchesOnlyWhereNoFloatCoversIt() {
        let strip = WorkspaceRect(x: 621, y: 0, width: 14, height: 1050)
        let parts = WorkspaceFloatLayering.uncovered(strip, alongX: false, by: [WorkspaceFloatLayering.occluder(calendar)])
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0].y, 0)
        XCTAssertEqual(parts[0].maxY, calendar.y - WorkspaceFloatLayering.pillReach, accuracy: 1e-9)
        XCTAssertEqual(parts[1].y, calendar.maxY, accuracy: 1e-9)
        XCTAssertEqual(parts[1].maxY, 1050, accuracy: 1e-9)
        XCTAssertTrue(parts.allSatisfy { $0.x == strip.x && $0.width == strip.width })

        // Floats that miss it change nothing; one that covers all of it leaves nothing.
        XCTAssertEqual(WorkspaceFloatLayering.uncovered(strip, alongX: false, by: [WorkspaceRect(x: 0, y: 0, width: 300, height: 300)]), [strip])
        XCTAssertTrue(WorkspaceFloatLayering.uncovered(strip, alongX: false, by: [WorkspaceRect(x: 600, y: -10, width: 60, height: 2000)]).isEmpty)
        // Leftovers too short to grab (under 24 pt) are dropped, not left as tiny traps.
        let tight = WorkspaceFloatLayering.uncovered(strip, alongX: false, by: [WorkspaceRect(x: 600, y: 10, width: 60, height: 1030)])
        XCTAssertTrue(tight.isEmpty, "\(tight)")
        // Along x (a horizontal divider), two floats leave three parts.
        let row = WorkspaceRect(x: 0, y: 500, width: 1000, height: 14)
        let three = WorkspaceFloatLayering.uncovered(row, alongX: true, by: [WorkspaceRect(x: 100, y: 400, width: 100, height: 300),
                                                                               WorkspaceRect(x: 500, y: 450, width: 200, height: 100)])
        XCTAssertEqual(three.map(\.x), [0, 200, 700])
        XCTAssertEqual(three.map(\.maxX), [100, 500, 1000])
    }

    func testQuickCloseSitsOnTheFloatsRoundedCorner() {
        // Owner's iPhone QA of 9000083: on the corner's curve, and never moving the title pill.
        let content = CGRect(x: 60, y: 100, width: 200, height: 150)
        let target = WorkspaceFloatLayering.closeTarget(onCornerOf: content, cornerRadius: 10, safe: nil, avoiding: [])
        let inset = 10 * (1 - 0.5.squareRoot())
        XCTAssertEqual(target?.midX ?? 0, content.minX + inset, accuracy: 0.001)
        XCTAssertEqual(target?.midY ?? 0, content.minY + inset, accuracy: 0.001)
        XCTAssertEqual(target?.size, CGSize(width: 44, height: 44))
    }

    func testQuickCloseHidesInsteadOfMovingAwayWhenItsSpotIsTaken() {
        let content = CGRect(x: 60, y: 100, width: 200, height: 150)
        let frontFloat = CGRect(x: 40, y: 60, width: 60, height: 200)
        XCTAssertNil(WorkspaceFloatLayering.closeTarget(onCornerOf: content, cornerRadius: 10, safe: nil, avoiding: [frontFloat]))
        let narrow = CGRect(x: 60, y: 100, width: 90, height: 150)
        XCTAssertNil(WorkspaceFloatLayering.closeTarget(onCornerOf: narrow, cornerRadius: 10, safe: nil, avoiding: []),
                     "Too narrow to keep room for its title")
    }

    func testQuickCloseHidesWhenItsDotWouldLeaveTheSafeArea() {
        let safe = CGRect(x: 0, y: 59, width: 430, height: 839)
        let atTheTop = CGRect(x: 60, y: 50, width: 200, height: 150)
        XCTAssertNil(WorkspaceFloatLayering.closeTarget(onCornerOf: atTheTop, cornerRadius: 10, safe: safe, avoiding: []))
        let below = CGRect(x: 60, y: 90, width: 200, height: 150)
        XCTAssertNotNil(WorkspaceFloatLayering.closeTarget(onCornerOf: below, cornerRadius: 10, safe: safe, avoiding: []))
    }

    /// An iPhone's default float (62% of a portrait screen, 38% of a landscape one): the title
    /// pill leaves the close dot's corner free, so the dot shows without resizing first.
    func testThePillLeavesRoomForTheCloseDotOnPhoneSizeFloats() {
        for width in [249.0, 332.0, 200.0, 160.0] {
            let content = CGRect(x: 76, y: 300, width: width, height: 180)
            let pill = rect(WorkspaceFloatLayering.pillBounds(workspace(content)))
            XCTAssertGreaterThanOrEqual(pill.width, 96, "\(width): still a usable pill")
            let target = WorkspaceFloatLayering.closeTarget(onCornerOf: content, cornerRadius: 10, safe: nil, avoiding: [pill])
            XCTAssertNotNil(target, "\(width) pt float: the pill \(pill) leaves the corner free")
            XCTAssertGreaterThanOrEqual(pill.minX - (target?.maxX ?? .infinity), 4 - 1e-9, "\(width): a gap between them")
        }
        // Wide floats keep the widest pill (and their dot, as before).
        let wide = WorkspaceRect(x: 0, y: 100, width: 600, height: 400)
        XCTAssertEqual(WorkspaceFloatLayering.pillBounds(wide).width, 314, accuracy: 1e-9)
        // Too narrow for both: the pill keeps its width; the dot steps aside (••• keeps Close).
        let narrow = CGRect(x: 0, y: 100, width: 140, height: 120)
        let narrowPill = rect(WorkspaceFloatLayering.pillBounds(workspace(narrow)))
        XCTAssertEqual(narrowPill.width, 146, accuracy: 1e-9)
        XCTAssertNil(WorkspaceFloatLayering.closeTarget(onCornerOf: narrow, cornerRadius: 10, safe: nil, avoiding: [narrowPill]))
    }

    /// A pill moved toward the corner (a landscape side's safe area) gets shorter from its leading
    /// side instead of covering the dot, while that still leaves a usable pill.
    func testAPillPushedTowardTheCornerShortensInstead() {
        let content = CGRect(x: 533, y: 166, width: 317, height: 200)
        let pushed = CGRect(x: 553, y: 151, width: 259, height: 30)
        let shortened = WorkspaceFloatLayering.pill(pushed, leavingCloseOn: content)
        XCTAssertEqual(shortened.maxX, pushed.maxX, accuracy: 1e-9, "keeps its trailing end")
        XCTAssertNotNil(WorkspaceFloatLayering.closeTarget(onCornerOf: content, cornerRadius: 10, safe: nil, avoiding: [shortened]))
        // Clear already: unchanged.
        let clear = CGRect(x: 600, y: 151, width: 200, height: 30)
        XCTAssertEqual(WorkspaceFloatLayering.pill(clear, leavingCloseOn: content), clear)
        // Would leave less than a usable pill: unchanged, and the dot hides.
        let tight = CGRect(x: 540, y: 151, width: 100, height: 30)
        XCTAssertEqual(WorkspaceFloatLayering.pill(tight, leavingCloseOn: content), tight)
    }

    private func workspace(_ r: CGRect) -> WorkspaceRect {
        WorkspaceRect(x: Double(r.minX), y: Double(r.minY), width: Double(r.width), height: Double(r.height))
    }

    private func rect(_ r: WorkspaceRect) -> CGRect { CGRect(x: r.x, y: r.y, width: r.width, height: r.height) }

    func testQuickCloseRequiresTwoTapsOnTheSameFloat() {
        var close = WorkspaceFloatQuickClose()
        XCTAssertFalse(close.tap("first", at: 1))
        XCTAssertFalse(close.tap("second", at: 1))
        XCTAssertEqual(close.armedID, "second")
        XCTAssertTrue(close.tap("second", at: 1))
        XCTAssertNil(close.armedID)
    }

    func testQuickCloseTreatsASecondTapAfterTheDeadlineAsANewArm() {
        var close = WorkspaceFloatQuickClose()
        XCTAssertFalse(close.tap("first", at: 1))
        XCTAssertFalse(close.tap("first", at: 1 + WorkspaceFloatQuickClose.confirmationSeconds))
        XCTAssertTrue(close.tap("first", at: 5))
    }

    func testQuickCloseExpiryCannotCancelTheNextArm() {
        var close = WorkspaceFloatQuickClose()
        XCTAssertFalse(close.tap("first", at: 1))
        let firstGeneration = close.generation
        close.cancel()
        XCTAssertFalse(close.tap("first", at: 1))
        close.cancel(generation: firstGeneration)
        XCTAssertEqual(close.armedID, "first")
        close.cancel(generation: close.generation)
        XCTAssertFalse(close.tap("first", at: 1))
    }

    /// Grips and the grabber clutter the picture (and take touches) on floats nobody is using.
    func testHandlesShowOnlyWhenTheFloatIsInUse() {
        XCTAssertTrue(WorkspaceFloatLayering.showsHandles(selected: true, hovered: false, manipulating: false))
        XCTAssertTrue(WorkspaceFloatLayering.showsHandles(selected: false, hovered: true, manipulating: false))
        XCTAssertTrue(WorkspaceFloatLayering.showsHandles(selected: false, hovered: false, manipulating: true))
        XCTAssertFalse(WorkspaceFloatLayering.showsHandles(selected: false, hovered: false, manipulating: false))
    }

    // MARK: Cancelling a float close from a receiver touch (Round 9)

    /// The receiver reports every touch down to the workspace. Only an armed close may publish a
    /// cancellation; publishing on every touch while a float merely exists re-rendered the whole
    /// receiver per tap and closed any open menu (iPhone 14 Pro Max, 2026-11-26).
    @MainActor
    func testATouchWithNoArmedCloseLeavesTheWorkspaceUnchanged() {
        let model = WorkspaceModel(defaults: UserDefaults(suiteName: "FloatCloseCancel-\(UUID())")!)
        model.floatCloseTargetsGlobal = [CGRect(x: 10, y: 10, width: 44, height: 44)]
        var published = 0
        let watch = model.objectWillChange.sink { published += 1 }
        model.cancelFloatClose()
        model.cancelFloatClose()
        XCTAssertEqual(published, 0)
        XCTAssertEqual(model.floatCloseCancellationGeneration, 0)
        watch.cancel()
    }

    @MainActor
    func testATouchOutsideAnArmedCloseCancelsItOnce() {
        let model = WorkspaceModel(defaults: UserDefaults(suiteName: "FloatCloseCancel-\(UUID())")!)
        model.floatCloseTargetsGlobal = [CGRect(x: 10, y: 10, width: 44, height: 44)]
        model.floatCloseArmed = true
        model.cancelFloatClose()
        XCTAssertEqual(model.floatCloseCancellationGeneration, 1)
        XCTAssertFalse(model.floatCloseArmed)
        model.cancelFloatClose()
        XCTAssertEqual(model.floatCloseCancellationGeneration, 1, "nothing left to cancel")
    }
}
