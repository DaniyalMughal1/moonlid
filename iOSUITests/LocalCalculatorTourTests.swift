import XCTest

/// The local calculator in Demo Mode (the real control overlay over a sample
/// desktop): not shown until added from Edit Function Tray, then working in
/// View Only too, keeping its calculation while closed, and closing from its
/// own Close and from its button. Keeps a screenshot of each state for
/// review; run per device and orientation.
final class LocalCalculatorTourTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testCalculatorTourPortrait() {
        XCUIDevice.shared.orientation = .portrait
        tour(prefix: "portrait")
    }

    @MainActor
    func testCalculatorTourLandscape() {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        tour(prefix: "landscape")
    }

    /// A short landscape window's scientific keypad draws 24–27 pt circles. Each key answers across
    /// its whole cell and half the gap around it: neighbours meet without overlapping, a touch on
    /// a cell's corner (outside the circle) still presses that key, and Exit Demo stays clear.
    @MainActor
    func testLandscapeKeysAnswerAcrossTheirCells() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        enterDemo()
        setCalculatorInFunctionTrayEditor(shown: true)
        revealControls(calculatorButton)
        calculatorButton.tap()
        let result = element("Result")
        XCTAssertTrue(result.waitForExistence(timeout: 3), "the panel opens")
        let expand = app.buttons["Scientific"].firstMatch
        XCTAssertTrue(expand.waitForExistence(timeout: 3))
        expand.tap()
        XCTAssertTrue(calculatorKey("sine").waitForExistence(timeout: 3), "the scientific keypad")
        sleep(1)
        snapshot("landscape-scientific-keys")

        let rows = [["7", "8", "9"], ["4", "5", "6"], ["1", "2", "3"]]
        let frames = rows.map { $0.map { calculatorKey($0).frame } }
        print("Key touch areas: \(zip(rows.joined(), frames.joined()).map { "\($0) \($1)" })")
        for frame in frames.joined() {
            // The cell's shorter side is the circle; the touch area adds the 6 pt gap around it.
            XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 30, "\(frame): wider than its circle")
        }
        for row in frames {
            for (a, b) in zip(row, row.dropFirst()) {
                XCTAssertEqual(b.minX - a.maxX, 0, accuracy: 1, "side by side keys meet: \(a) \(b)")
                XCTAssertLessThan(a.intersection(b).width, 1, "and don't overlap")
            }
        }
        for (upper, lower) in zip(frames, frames.dropFirst()) {
            for (a, b) in zip(upper, lower) {
                XCTAssertEqual(b.minY - a.maxY, 0, accuracy: 1, "stacked keys meet: \(a) \(b)")
                XCTAssertLessThan(a.intersection(b).height, 1, "and don't overlap")
            }
        }
        let exit = app.buttons["Exit Demo"]
        XCTAssertTrue(exit.exists)
        // Every key below the display, read from one snapshot of the screen (the controls fade
        // with Auto-hide, so a live query could change under the loop).
        let tree = try XCTUnwrap(try? app.snapshot())
        func buttons(_ node: XCUIElementSnapshot) -> [XCUIElementSnapshot] {
            (node.elementType == .button ? [node] : []) + node.children.flatMap(buttons)
        }
        let left = calculatorKey("sine").frame.minX - 4, right = calculatorKey("Equals").frame.maxX + 4
        let keys = buttons(tree).filter { $0.frame.minY >= result.frame.maxY - 1 && $0.frame.minX >= left
            && $0.frame.maxX <= right }
        XCTAssertGreaterThanOrEqual(keys.count, 36, "the whole scientific keypad")
        for key in keys where key.frame.intersects(exit.frame) {
            XCTFail("\(key.label) at \(key.frame) reaches Exit Demo at \(exit.frame)")
        }
        XCTAssertTrue(exit.isHittable, "Exit Demo stays reachable")

        // Corners of the cells, outside each drawn circle: 7 + 8 = 15.
        func tapCorner(_ label: String, _ dx: CGFloat, _ dy: CGFloat) {
            calculatorKey(label).coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy)).tap()
        }
        calculatorKey("All Clear").tap()
        tapCorner("7", 0.08, 0.08)
        tapCorner("Plus", 0.92, 0.08)
        tapCorner("8", 0.92, 0.92)
        tapCorner("Equals", 0.08, 0.92)
        XCTAssertEqual((result.value as? String)?.components(separatedBy: "= ").last, "15", "corner touches press their keys")
        snapshot("landscape-scientific-corner-touches")

        // Back to the basic keypad for the next run.
        app.buttons["Basic"].firstMatch.tap()
        exit.tap()
    }

    @MainActor
    private func tour(prefix: String) {
        enterDemo()
        revealControls(element("Settings"))
        XCTAssertFalse(calculatorButton.exists, "hidden by default")
        snapshot("\(prefix)-01-default")

        setCalculatorInFunctionTrayEditor(shown: true)
        revealControls(calculatorButton)
        XCTAssertTrue(calculatorButton.waitForExistence(timeout: 5), "added from Edit Function Tray")
        snapshot("\(prefix)-02-added")

        let buttonFrame = calculatorButton.frame
        calculatorButton.tap()
        let result = element("Result")
        let opened = result.waitForExistence(timeout: 3)
        if !opened {
            // Diagnostics only (CI keeps no result bundle); the assertion below still fails.
            // On hosted iPhone Duo since late November the button reported the whole window
            // as its frame, so the tap above went to the window's middle. Tapping its drawn
            // face tells a broken button from a wrong reported frame.
            // Controls woken again first (Auto-hide may have faded them while waiting), the face
            // read once, then the probe; the slow tree print last.
            revealControls(calculatorButton)
            let face = calculatorButton.images.firstMatch
            let faceFrame: CGRect? = face.exists ? face.frame : nil
            print("Calculator button at \(buttonFrame) in \(app.frame); face at \(faceFrame.map { "\($0)" } ?? "none: probe unavailable")")
            if let middle = faceFrame {
                // At the face's own middle, as a window coordinate (not a point XCTest picks).
                app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: middle.midX - app.frame.minX, dy: middle.midY - app.frame.minY)).tap()
                print("Tapping the face at \(middle) opened the panel: \(result.waitForExistence(timeout: 3))")
            }
            print(app.debugDescription)
        }
        XCTAssertTrue(opened, "the panel opens")
        for label in ["Decimal Point", "1", "Plus", "Decimal Point", "2", "Equals"] { calculatorKey(label).tap() }
        // The display reads the sum, then its answer ("0.1 + 0.2, = 0.3") since round 3.
        XCTAssertEqual((result.value as? String)?.components(separatedBy: "= ").last, "0.3", "exact decimals")
        snapshot("\(prefix)-03-open-0.1+0.2")

        for label in ["All Clear", "2", "Plus", "3", "Multiply", "4", "Equals"] { calculatorKey(label).tap() }
        XCTAssertEqual((result.value as? String)?.components(separatedBy: "= ").last, "14", "precedence")
        calculatorKey("Copy Result").tap()
        snapshot("\(prefix)-04-copied")

        // View Only: the trays give way to the gear, the calculator stays.
        let input = element("Control (Demo)")
        XCTAssertTrue(input.exists)
        input.tap()
        sleep(1)
        XCTAssertEqual(input.value as? String, "Off")
        XCTAssertTrue(calculatorButton.exists, "independent of input grants")
        for label in ["All Clear", "5", "0", "Plus", "1", "0", "Percent", "Equals"] { calculatorKey(label).tap() }
        XCTAssertEqual((result.value as? String)?.components(separatedBy: "= ").last, "55", "percent, in View Only")
        snapshot("\(prefix)-05-view-only")
        input.tap()
        sleep(1)

        calculatorKey("Close Calculator").tap()
        XCTAssertFalse(result.waitForExistence(timeout: 1), "Close closes")
        // Closed, the button fades with Auto-hide like the trays.
        revealControls(calculatorButton)
        calculatorButton.tap()
        XCTAssertTrue(result.waitForExistence(timeout: 3))
        XCTAssertEqual((result.value as? String)?.components(separatedBy: "= ").last, "55", "kept while closed")
        calculatorButton.tap()
        sleep(1)
        XCTAssertFalse(result.exists, "its button closes it again")
        snapshot("\(prefix)-06-closed")

        setCalculatorInFunctionTrayEditor(shown: false)
        revealControls(element("Settings"))
        XCTAssertFalse(calculatorButton.exists, "removed from Edit Function Tray")
        snapshot("\(prefix)-07-removed")

        app.buttons["Exit Demo"].tap()
    }

    // MARK: Helpers

    @MainActor
    private var calculatorButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == 'Calculator'")).firstMatch
    }

    @MainActor
    private func calculatorKey(_ label: String) -> XCUIElement {
        app.buttons[label].firstMatch
    }

    /// Auto-hide (on by default) fades the controls; any touch on the
    /// surface brings them back. A faded control still reports itself
    /// hittable, so this always touches the surface (below the demo banner)
    /// rather than trusting `isHittable`.
    @MainActor
    private func revealControls(_ target: XCUIElement) {
        app.demoDesktopWakePoint().tap()
        _ = target.waitForExistence(timeout: 2)
        sleep(1)
    }

    @MainActor
    private func setCalculatorInFunctionTrayEditor(shown: Bool) {
        revealControls(element("Settings"))
        element("Settings").tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        if !app.navigationBars["Controls"].exists {
            let controls = app.buttons["Controls"].firstMatch
            // A landscape iPhone shows Settings as a sidebar beside the page;
            // the tap scrolls the sidebar itself (its rows never report
            // hittable, so `reveal` can't judge them).
            let sidebar = app.collectionViews["Sidebar"].exists
            if !sidebar { reveal(controls) }
            XCTAssertTrue(controls.waitForExistence(timeout: 5))
            controls.tap()
            XCTAssertTrue(app.navigationBars["Controls"].waitForExistence(timeout: 3))
            // `reveal` measures the page by index, so let the push finish first: mid-push both
            // pages are on screen and the outgoing one vanishes under the query.
            if !sidebar {
                XCTAssertTrue(app.navigationBars["Settings"].waitForNonExistence(timeout: 3), "the push to Controls finished")
            }
        }
        let edit = app.buttons["Edit Function Tray"].firstMatch
        reveal(edit)
        XCTAssertTrue(edit.isHittable)
        edit.tap()
        XCTAssertTrue(app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH 'Function Tray'")).firstMatch
            .waitForExistence(timeout: 3))
        XCTAssertTrue(app.navigationBars["Controls"].waitForNonExistence(timeout: 3), "the push to the tray editor finished")
        let toggle = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'Calculator'")).firstMatch
        reveal(toggle)
        XCTAssertTrue(toggle.waitForExistence(timeout: 3))
        snapshot("function-tray-editor-utilities")
        // The switch itself, not the label or a screen coordinate.
        let control = toggle.switches.firstMatch
        if (toggle.value as? String == "1") != shown { (control.exists ? control : toggle).tap() }
        XCTAssertEqual(toggle.value as? String, shown ? "1" : "0")
        // Back out of the pushed pages (Edit Function Tray, then Controls), then close Settings.
        // The system Back button is found by its identifier: on current iOS it isn't a child of
        // the navigation bar's element (see DemoModeSmokeTests).
        for _ in 0..<4 where !app.buttons["Exit Demo"].isHittable {
            let done = app.buttons["Done"].firstMatch
            let back = app.buttons["BackButton"].firstMatch
            if done.exists && done.isHittable {
                done.tap()
            } else if back.exists {
                back.tap()
            } else if done.exists && app.collectionViews["Sidebar"].exists {
                // The landscape sidebar's Done never reports hittable either;
                // tap it where it is drawn.
                done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            } else {
                XCTFail("Neither Done nor Back is available to leave Settings")
                break
            }
            sleep(1)
        }
        XCTAssertTrue(app.buttons["Exit Demo"].waitForExistence(timeout: 5), "back on the stream")
    }

    @MainActor
    private func enterDemo() {
        app = XCUIApplication()
        app.launch()
        sleep(2)
        if app.buttons["Close"].waitForExistence(timeout: 3) { app.buttons["Close"].tap() }
        sleep(1)
        let explore = app.buttons["exploreDemo"]
        XCTAssertTrue(explore.waitForExistence(timeout: 5))
        let column = app.scrollViews.containing(.button, identifier: "exploreDemo").firstMatch
        for _ in 0..<4 where !explore.isHittable {
            (column.exists ? column : app).swipeUp(velocity: .slow)
        }
        sleep(1)
        explore.tap()
        XCTAssertTrue(app.buttons["Exit Demo"].waitForExistence(timeout: 5))
        sleep(1)
    }

    /// Scrolls a Settings page until a row is on screen, below the
    /// navigation bars and above the demo footer that covers the bottom of
    /// Settings, with short, slow upward drags (a downward drag at the top of
    /// a sheet dismisses it). Each drag moves at most half that band, so a
    /// row can't skip past it, and a short landscape band just takes more
    /// drags. In a landscape split view the page is the last list, beside
    /// the sidebar. The drags run down the list's leading margin, beside the
    /// rows: a slow drag that starts on a segmented picker (Hold Response, on
    /// the Controls page) moves the picker instead of scrolling the list.
    @MainActor
    private func reveal(_ target: XCUIElement) {
        let top = app.navigationBars.allElementsBoundByIndex.map(\.frame.maxY).max() ?? app.frame.minY
        let bottom = app.frame.maxY - 60
        func visible() -> Bool {
            target.exists && target.isHittable && target.frame.minY >= top && target.frame.maxY < bottom
        }
        guard let page = app.collectionViews.allElementsBoundByIndex.last else { return }
        let band = bottom - top
        let screen = app.coordinate(withNormalizedOffset: .zero)
        // In a row's own leading padding: clear of the safe-area edge (in landscape the few
        // points beside the Dynamic Island don't scroll the page; rows start inside the safe
        // area) and of the row's controls, which start further in. A fixed fraction of the width
        // landed on the Controls page's segmented pickers on a wider phone (an iPhone Duo).
        let row = page.cells.firstMatch
        let margin = row.exists ? row.frame.minX + 6 : page.frame.minX + max(8, page.frame.width * 0.12)
        let from = screen.withOffset(CGVector(dx: margin, dy: top + band * 0.6))
        let to = screen.withOffset(CGVector(dx: margin, dy: top + band * 0.1))
        var lastFrame: CGRect?
        // Stop as soon as the row is in view. A `where` filter would keep
        // re-checking it on every remaining pass, and each check is several
        // accessibility queries (slow on a hosted runner).
        for _ in 0..<30 {
            if visible() { break }
            from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
            // Stop once a loaded row stops moving (the end of the page) or
            // scrolls away, and leave it to the tap's own scroll-to-visible.
            let frame: CGRect? = target.exists ? target.frame : nil
            if lastFrame != nil && (frame == nil || frame == lastFrame) { break }
            lastFrame = frame
        }
    }

    @MainActor
    private func element(_ label: String) -> XCUIElement {
        app.descendants(matching: .any)[label].firstMatch
    }

    @MainActor
    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        sleep(1)
    }
}
