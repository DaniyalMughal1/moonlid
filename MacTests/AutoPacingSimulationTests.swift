import CoreGraphics
import XCTest

/// SIMULATED (see `PacingSimulation`): alpha Auto, new Auto and a fixed 60 on
/// the same scripted screens. Half-size frames (1512×982) with the alpha
/// run's proportions. The table it prints is the "simulated" column of the
/// pacing comparison; nothing here measures energy.
final class AutoPacingSimulationTests: XCTestCase {

    // MARK: - Scripted screens

    /// An app that draws with Metal or swaps its layer (Electron, a GPU
    /// terminal): ScreenCaptureKit reports its whole window when a spinner in it turns.
    private static let gpuWindow = CGRect(x: 60, y: 60, width: 700, height: 460)
    private static let gpuSpinnerRect = CGRect(x: 90, y: 90, width: 12, height: 12)
    private static let menuClock = CGRect(x: 1_400, y: 2, width: 56, height: 14)
    private static let caret = CGRect(x: 500, y: 400, width: 2, height: 20)
    private static let textArea = CGRect(x: 800, y: 100, width: 660, height: 700)

    /// A spinner turning every refresh, its window reported dirty.
    private static func gpuSpinner(_ screen: inout TestPicture, _ tick: Int) -> [CGRect] {
        screen.fill(gpuSpinnerRect, with: UInt8(20 + (tick % 7) * 30))
        return [gpuWindow]
    }

    /// The menu-bar clock's seconds.
    private static func clock(_ screen: inout TestPicture, _ tick: Int) -> [CGRect] {
        guard tick % 60 == 0 else { return [] }
        screen.fill(menuClock, with: UInt8(30 + (tick / 60 % 9) * 20))
        return [menuClock]
    }

    /// A caret blinking every 32 refreshes (about 0.53 s).
    private static func blinkingCaret(_ screen: inout TestPicture, _ tick: Int) -> [CGRect] {
        guard tick % 32 == 0 else { return [] }
        screen.fill(caret, with: tick / 32 % 2 == 0 ? 0 : 128)
        return [caret]
    }

    /// An agent typing `perSecond` glyphs into the text area from `from` to `until`
    /// (the dirty rectangle is the line, as a text view reports it).
    private static func typing(_ screen: inout TestPicture, _ now: Double, _ tick: Int, perSecond: Int,
                               from: Double = 0, until: Double = .infinity) -> [CGRect] {
        guard now >= from, now < until, tick % (60 / perSecond) == 0 else { return [] }
        let index = Int(((now - from) * Double(perSecond)).rounded())
        let column = index % 80, line = index / 80
        let y = textArea.minY + CGFloat(line * 18)
        let glyph = CGRect(x: textArea.minX + CGFloat(column * 8), y: y, width: 7, height: 14)
        screen.fill(glyph, with: UInt8(10 + index % 5))
        screen.fill(CGRect(x: glyph.maxX + 1, y: y, width: 1, height: 14), with: 0)
        return [CGRect(x: textArea.minX, y: y, width: textArea.width, height: 18)]
    }

    /// The text area scrolling 2 rows a refresh.
    private static func scrolling(_ screen: inout TestPicture, _ tick: Int) -> [CGRect] {
        screen.scrollUp(2, within: textArea) { y in (y + tick * 2) % 18 < 12 ? UInt8(40 + (y + tick) % 50) : 128 }
        return [textArea]
    }

    private static let staticGPUSpinner = PacingSimulation.Scenario(name: "static: GPU-app spinner + clock + caret") {
        screen, _, tick in gpuSpinner(&screen, tick) + clock(&screen, tick) + blinkingCaret(&screen, tick)
    }

    private static let staticNativeSpinner = PacingSimulation.Scenario(name: "static: native spinner (0.11%)") {
        screen, _, tick in
        let spinner = CGRect(x: 300, y: 300, width: 40, height: 40)
        screen.fill(spinner, with: UInt8(20 + (tick % 7) * 30))
        return [spinner]
    }

    private static let typingOnly = PacingSimulation.Scenario(name: "typing 12/s (agent)", seconds: 35, steadyUntil: 32) {
        screen, now, tick in typing(&screen, now, tick, perSecond: 12, until: 32)
    }

    private static let typingWithSpinner = PacingSimulation.Scenario(name: "typing 12/s + GPU spinner") {
        screen, now, tick in gpuSpinner(&screen, tick) + typing(&screen, now, tick, perSecond: 12)
    }

    private static let typingThenStop = PacingSimulation.Scenario(name: "typing 20 s, then spinner only",
                                                                  seconds: 42, steadyFrom: 32) {
        screen, now, tick in gpuSpinner(&screen, tick) + typing(&screen, now, tick, perSecond: 12, until: 20)
    }

    private static let scrollingNoInput = PacingSimulation.Scenario(name: "scrolling (no input)") {
        screen, _, tick in scrolling(&screen, tick)
    }

    private static let phoneScrollThenRead: PacingSimulation.Scenario = {
        var scenario = PacingSimulation.Scenario(name: "phone scrolls 5 s, then reads") { screen, now, tick in
            gpuSpinner(&screen, tick) + (now >= 2 && now < 7 ? scrolling(&screen, tick) : [])
        }
        scenario.inputTimes = stride(from: 2.0, to: 7.0, by: 1.0 / 30).map { $0 }
        return scenario
    }()

    private static let hotStaticGPUSpinner: PacingSimulation.Scenario = {
        var scenario = staticGPUSpinner
        scenario.name = "static, serious heat (15 fps cap)"
        scenario.ceilingFPS = StreamingFPSPolicy.seriousHeatCapFPS
        scenario.fixedFPS = StreamingFPSPolicy.seriousHeatCapFPS
        return scenario
    }()

    private static let scenarios = [staticGPUSpinner, staticNativeSpinner, typingOnly, typingWithSpinner,
                                    typingThenStop, scrollingNoInput, phoneScrollThenRead, hotStaticGPUSpinner]

    /// Every scenario in every mode, run once for all the tests below.
    private static let results: [String: PacingSimulation.Result] = {
        var results: [String: PacingSimulation.Result] = [:]
        for scenario in scenarios {
            for mode in PacingSimulation.Mode.allCases {
                results[scenario.name + "|" + mode.rawValue] = PacingSimulation.run(scenario, mode: mode)
            }
        }
        return results
    }()

    private static func result(_ scenario: PacingSimulation.Scenario, _ mode: PacingSimulation.Mode) -> PacingSimulation.Result {
        guard let result = results[scenario.name + "|" + mode.rawValue] else {
            preconditionFailure("not in `scenarios`: \(scenario.name)")
        }
        return result
    }

    // MARK: - Expectations

    func testTheAlphaRunsStaticDesktopSettlesToTwoFPS() {
        let alpha = Self.result(Self.staticGPUSpinner, .alphaAuto)
        let new = Self.result(Self.staticGPUSpinner, .newAuto)
        XCTAssertEqual(alpha.steadyEncodeFPS, 15, accuracy: 0.5, "the alpha: changing@15fps for good")
        XCTAssertEqual(alpha.finalPace, "changing@15fps")
        XCTAssertEqual(new.steadyEncodeFPS, 2, accuracy: 0.3, "the spinner still goes out, at 2 fps")
        XCTAssertEqual(new.finalPace, "idle@2fps")
        XCTAssertLessThanOrEqual(new.steadyCaptureFPS, 10.1, "an idle stream asks ScreenCaptureKit for 10 fps")
        XCTAssertGreaterThan(alpha.steadyCaptureFPS, 55)
        let fixed = Self.result(Self.staticGPUSpinner, .fixed60)
        XCTAssertEqual(fixed.steadyEncodeFPS, 60, accuracy: 1, "a fixed 60 is left alone")
        XCTAssertLessThanOrEqual(new.steadyMaxDelay, 1.1, "no change waits more than about a second")
    }

    func testANativeSpinnerNoLongerHoldsFifteen() {
        let alpha = Self.result(Self.staticNativeSpinner, .alphaAuto)
        let new = Self.result(Self.staticNativeSpinner, .newAuto)
        XCTAssertEqual(alpha.steadyEncodeFPS, 15, accuracy: 0.5)
        XCTAssertEqual(new.steadyEncodeFPS, 2, accuracy: 0.3)
    }

    func testTypingRunsAtItsOwnRateAndTheLastGlyphGoesOut() {
        let new = Self.result(Self.typingOnly, .newAuto)
        let alpha = Self.result(Self.typingOnly, .alphaAuto)
        XCTAssertEqual(new.steadyEncodeFPS, alpha.steadyEncodeFPS, accuracy: 0.5, "every glyph, as before")
        XCTAssertGreaterThan(new.steadyEncodeFPS, 11)
        XCTAssertTrue(new.endsCurrent, "the last glyph reaches the receiver")
        XCTAssertEqual(new.duplicates, 0)
    }

    func testTypingNextToASpinnerKeepsTheChangingRate() {
        let new = Self.result(Self.typingWithSpinner, .newAuto)
        XCTAssertEqual(new.steadyEncodeFPS, 15, accuracy: 0.5)
        XCTAssertEqual(new.finalPace, "changing@15fps")
    }

    func testWhenTypingStopsTheSpinnerAloneSettles() {
        let new = Self.result(Self.typingThenStop, .newAuto)
        let alpha = Self.result(Self.typingThenStop, .alphaAuto)
        XCTAssertEqual(new.steadyEncodeFPS, 2, accuracy: 0.3)
        XCTAssertEqual(alpha.steadyEncodeFPS, 15, accuracy: 0.5)
        let paces = new.paces.map(\.pace)
        XCTAssertEqual(Array(paces.suffix(3)), ["changing@15fps", "quiet@5fps", "idle@2fps"])
    }

    func testSustainedScrollingStaysAtTheChangingRate() {
        let new = Self.result(Self.scrollingNoInput, .newAuto)
        let fixed = Self.result(Self.scrollingNoInput, .fixed60)
        XCTAssertEqual(new.steadyEncodeFPS, 15, accuracy: 0.5)
        XCTAssertEqual(new.finalPace, "changing@15fps")
        XCTAssertEqual(new.repeating, 0, "a scroll is never a repeating place")
        XCTAssertEqual(fixed.steadyEncodeFPS, 60, accuracy: 5)
    }

    func testInteractionRunsAtTheCapThenSettles() {
        let new = Self.result(Self.phoneScrollThenRead, .newAuto)
        XCTAssertEqual(new.steadyEncodeFPS, 2, accuracy: 0.3)
        let paces = new.paces.map(\.pace)
        XCTAssertTrue(paces.contains("interactive@30fps"))
        XCTAssertEqual(paces.last, "idle@2fps")
    }

    func testHeatStillWinsAndIdleStaysBelowIt() {
        let new = Self.result(Self.hotStaticGPUSpinner, .newAuto)
        let fixed = Self.result(Self.hotStaticGPUSpinner, .fixed60)
        XCTAssertEqual(fixed.steadyEncodeFPS, 15, accuracy: 0.5, "a fixed 60 under heat")
        XCTAssertEqual(new.steadyEncodeFPS, 2, accuracy: 0.3)
        XCTAssertTrue(new.paces.allSatisfy { !$0.pace.hasSuffix("@30fps") }, "never above the heat cap")
    }

    /// Prints the simulated comparison table (copied into the evidence folder).
    func testPrintTheSimulatedComparison() {
        let scenarios = Self.scenarios
        var lines = ["SIMULATED pacing comparison (PacingSimulation, 1512x982, 60 Hz source; steady state)",
                     "| scenario | mode | captured fps | encoded fps | final pace | max wait s | exact repeats skipped (run) |",
                     "| --- | --- | ---: | ---: | --- | ---: | ---: |"]
        for scenario in scenarios {
            for mode in PacingSimulation.Mode.allCases {
                let r = Self.result(scenario, mode)
                lines.append("| \(scenario.name) | \(mode.rawValue) | " + String(format: "%.1f", r.steadyCaptureFPS)
                    + " | " + String(format: "%.1f", r.steadyEncodeFPS) + " | \(r.finalPace) | "
                    + String(format: "%.2f", r.steadyMaxDelay) + " | \(r.duplicates) |")
            }
        }
        print(lines.joined(separator: "\n"))
    }
}
