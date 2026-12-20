import XCTest

/// The Simulator touch style (Direct Touch): one finger is one simulated
/// touch, pressed at once, dragged, and released when it lifts or is
/// cancelled. It maps through the same viewport as every other touch (zoom,
/// letterboxing), sends normalized points the Mac turns into its own display
/// points, and leaves two-finger scroll and local pinch alone. Mac mouse
/// events only: no native multi-touch is injected.
final class SimulatorTouchTests: XCTestCase {
    private func sample(_ id: Int, _ phase: PointerTouchSample.Phase, _ n: CGPoint?, view: CGPoint = .zero,
                        t: TimeInterval = 0) -> PointerTouchSample {
        PointerTouchSample(id: AnyHashable(id), phase: phase, viewPoint: view, normalized: n, time: t)
    }

    private func engine() -> PointerGestureEngine {
        let engine = PointerGestureEngine()
        engine.setTouchStyle(.simulator)
        return engine
    }

    func testTouchDownPressesAtOnceAndLiftReleases() {
        let e = engine()
        XCTAssertEqual(e.handle(sample(1, .began, CGPoint(x: 0.4, y: 0.5))),
                       [.moveAbsolute(x: 0.4, y: 0.5), .mouseDown(button: .left, clickCount: 1)],
                       "no tap-then-hold wait: the simulated finger is down")
        XCTAssertEqual(e.handle(sample(1, .moved, CGPoint(x: 0.4, y: 0.3))), [.moveAbsolute(x: 0.4, y: 0.3)],
                       "a drag scrolls the simulated app, as a finger would")
        XCTAssertEqual(e.handle(sample(1, .ended, CGPoint(x: 0.4, y: 0.3))), [.mouseUp(button: .left, clickCount: 1)])
        XCTAssertEqual(e.handle(sample(2, .began, CGPoint(x: 0.6, y: 0.6))).last, .mouseDown(button: .left, clickCount: 1),
                       "the next touch starts clean")
    }

    func testACancelledTouchReleasesWhereItWas() {
        let e = engine()
        _ = e.handle(sample(1, .began, CGPoint(x: 0.2, y: 0.2)))
        _ = e.handle(sample(1, .moved, CGPoint(x: 0.2, y: 0.6)))
        let out = e.handle(sample(1, .cancelled, nil))
        XCTAssertEqual(out, [.mouseUp(button: .left, clickCount: 1)], "never a stuck button")
        XCTAssertEqual(e.reset(), [], "nothing left held")
    }

    func testOutsideThePictureNothingIsPressed() {
        let e = engine()
        XCTAssertEqual(e.handle(sample(1, .began, nil)), [], "a touch in the letterbox bars isn't on the Mac")
        XCTAssertEqual(e.handle(sample(1, .ended, nil)), [])
        _ = e.handle(sample(2, .began, CGPoint(x: 0.5, y: 0.5)))
        XCTAssertEqual(e.handle(sample(2, .moved, nil)), [], "sliding off the picture holds the last point")
        XCTAssertEqual(e.handle(sample(2, .ended, nil)), [.mouseUp(button: .left, clickCount: 1)])
    }

    func testASecondFingerHandsOverToScrollAndZoom() {
        let e = engine()
        _ = e.handle(sample(1, .began, CGPoint(x: 0.5, y: 0.5)))
        XCTAssertEqual(e.handle(sample(2, .began, CGPoint(x: 0.6, y: 0.5))), [.mouseUp(button: .left, clickCount: 1)],
                       "the simulated finger lifts: two fingers are scroll or local zoom, never a Mac drag")
        XCTAssertEqual(e.handle(sample(1, .moved, CGPoint(x: 0.5, y: 0.2))), [])
        XCTAssertEqual(e.handle(sample(2, .moved, CGPoint(x: 0.6, y: 0.2))), [])
        XCTAssertEqual(e.handle(sample(1, .ended, nil)), [])
        XCTAssertEqual(e.handle(sample(2, .ended, nil)), [])
        XCTAssertEqual(e.handle(sample(3, .began, CGPoint(x: 0.1, y: 0.1))).last, .mouseDown(button: .left, clickCount: 1))
    }

    func testZoomedAndLetterboxedTouchesLandInTheSimulatorWindow() throws {
        // A 16:10 Mac picture letterboxed into a 390×844 portrait view, zoomed 2× on the
        // Simulator window's half of the screen.
        let displayed = CGRect(x: 0, y: 300, width: 780, height: 487.5)   // 2× zoom: wider than the view
        let crop = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        let viewport = RemoteViewportTransform(remoteCrop: crop, displayedRect: displayed)
        let simulatorWindow = CGRect(x: 0.6, y: 0.1, width: 0.2, height: 0.8)   // normalized on the Mac
        let touch = CGPoint(x: displayed.midX, y: displayed.midY)
        let point = try XCTUnwrap(viewport.remotePoint(forView: touch))
        XCTAssertEqual(point.x, 0.75, accuracy: 0.001)
        XCTAssertEqual(point.y, 0.5, accuracy: 0.001)
        XCTAssertTrue(simulatorWindow.contains(point))
        XCTAssertFalse(viewport.containsViewPoint(CGPoint(x: 100, y: 100)),
                       "above the picture is the letterbox: the Simulator style sends no point there")
        // Display scale: the point is normalized, so a 2× and a 1× display get the same place.
        XCTAssertEqual(SimulatorTouch.macPoint(point, displayPoints: CGSize(width: 1512, height: 982)).x, 1134, accuracy: 0.5)
    }

    func testOfferedAsATouchStyle() {
        XCTAssertTrue(DirectTouchStyle.allCases.contains(.simulator))
        XCTAssertTrue(DirectTouchStyle.simulator.explanation.contains("Simulator"))
        XCTAssertFalse(DirectTouchStyle.simulator.explanation.lowercased().contains("multi-touch injection"))
    }
}
