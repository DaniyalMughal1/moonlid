import CoreGraphics
import CoreVideo
import XCTest

/// A small grey test picture, one byte per pixel (or four for BGRA), that
/// tests draw boxes into and compare with `FrameChangeProbe`.
struct TestPicture {
    let width: Int
    let height: Int
    let bytesPerPixel: Int
    var bytes: [UInt8]

    init(width: Int, height: Int, bytesPerPixel: Int = 1, fill: UInt8 = 128) {
        self.width = width
        self.height = height
        self.bytesPerPixel = bytesPerPixel
        bytes = [UInt8](repeating: fill, count: width * height * bytesPerPixel)
    }

    mutating func fill(_ rect: CGRect, with value: UInt8) {
        let x0 = max(Int(rect.minX), 0), x1 = min(Int(rect.maxX), width)
        let y0 = max(Int(rect.minY), 0), y1 = min(Int(rect.maxY), height)
        guard x1 > x0, y1 > y0 else { return }
        let rowBytes = width * bytesPerPixel, offset = x0 * bytesPerPixel, count = (x1 - x0) * bytesPerPixel
        bytes.withUnsafeMutableBytes { raw in
            for y in y0..<y1 { memset(raw.baseAddress! + y * rowBytes + offset, Int32(value), count) }
        }
    }

    /// Moves every row of `rect` up by `rows` (a scroll); the rows it uncovers
    /// at the bottom get `value(y)`.
    mutating func scrollUp(_ rows: Int, within rect: CGRect, newRow value: (Int) -> UInt8) {
        let rowBytes = width * bytesPerPixel
        let offset = Int(rect.minX) * bytesPerPixel, count = Int(rect.width) * bytesPerPixel
        let y0 = Int(rect.minY), y1 = Int(rect.maxY)
        bytes.withUnsafeMutableBytes { raw in
            let base = raw.baseAddress!
            for y in y0..<y1 {
                let destination = base + y * rowBytes + offset
                if y + rows < y1 {
                    memmove(destination, base + (y + rows) * rowBytes + offset, count)
                } else {
                    memset(destination, Int32(value(y)), count)
                }
            }
        }
    }

    func withPlane<T>(_ body: (FramePlane) -> T) -> T {
        bytes.withUnsafeBytes { raw in
            body(FramePlane(base: raw.baseAddress!, bytesPerRow: width * bytesPerPixel, width: width,
                            height: height, bytesPerPixel: bytesPerPixel))
        }
    }

    static func regions(_ current: TestPicture, _ reference: TestPicture, rowStride: Int? = nil) -> [CGRect]? {
        current.withPlane { a in
            reference.withPlane { b in
                FrameChangeProbe.changedRegions(current: a, reference: b,
                                                rowStride: rowStride ?? FrameChangeProbe.rowStride(height: a.height))
            }
        }
    }

    static func identical(_ current: TestPicture, _ reference: TestPicture) -> Bool {
        current.withPlane { a in reference.withPlane { b in FrameChangeProbe.isIdentical(a, b) } }
    }
}

/// Auto pacing finds what changed on screen by comparing pixels, not by
/// trusting ScreenCaptureKit's dirty rectangles, and tells new content from
/// places that keep changing on their own.
final class ScreenChangeClassifierTests: XCTestCase {

    // MARK: - FrameChangeProbe

    func testRowSpacingStaysBetweenTwoAndEightRows() {
        XCTAssertEqual(FrameChangeProbe.rowStride(height: 1964), 8, "3024×1964: 4 pt on a Retina panel")
        XCTAssertEqual(FrameChangeProbe.rowStride(height: 1080), 4)
        XCTAssertEqual(FrameChangeProbe.rowStride(height: 300), 2)
        XCTAssertEqual(FrameChangeProbe.rowStride(height: 4320), 8)
    }

    func testAnUnchangedFrameHasNoRegions() {
        let picture = TestPicture(width: 640, height: 400)
        XCTAssertEqual(TestPicture.regions(picture, picture), [])
        XCTAssertTrue(TestPicture.identical(picture, picture))
    }

    func testASmallChangeIsFoundWhereItIs() throws {
        let reference = TestPicture(width: 640, height: 400)
        var current = reference
        current.fill(CGRect(x: 100, y: 50, width: 20, height: 30), with: 0)   // a spinner
        let regions = try XCTUnwrap(TestPicture.regions(current, reference, rowStride: 4))
        XCTAssertEqual(regions.count, 1)
        let region = regions[0]
        XCTAssertEqual(region.minX, 100, "columns are exact")
        XCTAssertEqual(region.maxX, 120)
        XCTAssertLessThanOrEqual(region.minY, 50, "rows reach to the neighbouring sampled rows")
        XCTAssertGreaterThanOrEqual(region.maxY, 80)
        XCTAssertLessThanOrEqual(region.height, 30 + 2 * 4)
    }

    func testTwoChangesFarApartOnTheSameRowsAreTwoRegions() throws {
        let reference = TestPicture(width: 1_000, height: 200)
        var current = reference
        current.fill(CGRect(x: 10, y: 4, width: 30, height: 16), with: 0)    // a spinner at the left
        current.fill(CGRect(x: 900, y: 4, width: 60, height: 16), with: 0)   // the clock at the right
        let regions = try XCTUnwrap(TestPicture.regions(current, reference, rowStride: 2))
        XCTAssertEqual(regions.count, 2)
        XCTAssertEqual(Set(regions.map { Int($0.minX) }), [10, 900])
    }

    func testChangesCloserThanTheGapAreOneRegion() throws {
        let reference = TestPicture(width: 600, height: 100)
        var current = reference
        current.fill(CGRect(x: 100, y: 10, width: 14, height: 28), with: 0)   // a glyph
        current.fill(CGRect(x: 130, y: 10, width: 14, height: 28), with: 0)   // the next one
        let regions = try XCTUnwrap(TestPicture.regions(current, reference, rowStride: 2))
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions[0].minX, 100)
        XCTAssertEqual(regions[0].maxX, 144)
    }

    func testAChangeBetweenSampledRowsIsMissedButTheFrameIsNotIdentical() throws {
        let reference = TestPicture(width: 300, height: 100)
        var current = reference
        current.fill(CGRect(x: 40, y: 9, width: 6, height: 2), with: 0)   // rows 9-10; sampled rows are 4, 12, 20…
        XCTAssertEqual(TestPicture.regions(current, reference, rowStride: 8), [])
        XCTAssertFalse(TestPicture.identical(current, reference),
                       "the full check sees it, so the frame still goes out (never skipped as a repeat)")
    }

    func testFramesOfDifferentSizesAreNotCompared() {
        XCTAssertNil(TestPicture.regions(TestPicture(width: 300, height: 100), TestPicture(width: 301, height: 100)))
        XCTAssertFalse(TestPicture.identical(TestPicture(width: 300, height: 100), TestPicture(width: 300, height: 101)))
    }

    func testFourByteFramesReportPixels() throws {
        let reference = TestPicture(width: 200, height: 40, bytesPerPixel: 4)
        var current = reference
        current.fill(CGRect(x: 50, y: 0, width: 3, height: 40), with: 0)
        let regions = try XCTUnwrap(TestPicture.regions(current, reference, rowStride: 4))
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions[0].minX, 50)
        XCTAssertEqual(regions[0].maxX, 53)
    }

    func testOddRowWidthsCompareTheirLastBytes() throws {
        let reference = TestPicture(width: 13, height: 8)
        var current = reference
        current.fill(CGRect(x: 12, y: 0, width: 1, height: 8), with: 0)
        let regions = try XCTUnwrap(TestPicture.regions(current, reference, rowStride: 2))
        XCTAssertEqual(regions.map(\.minX), [12])
    }

    func testManyScatteredChangesBecomeOneRegion() throws {
        let reference = TestPicture(width: 4_000, height: 64)
        var current = reference
        for i in 0..<40 { current.fill(CGRect(x: i * 100, y: 0, width: 2, height: 64), with: 0) }
        let regions = try XCTUnwrap(TestPicture.regions(current, reference, rowStride: 2))
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions[0].minX, 0)
        XCTAssertEqual(regions[0].maxX, 3_902)
    }

    func testAScrollIsOneLargeRegion() throws {
        let reference: TestPicture = {
            var picture = TestPicture(width: 400, height: 300)
            for line in 0..<30 { picture.fill(CGRect(x: 10, y: line * 10, width: 200 + line, height: 4), with: 0) }
            return picture
        }()
        var current = reference
        current.scrollUp(3, within: CGRect(x: 0, y: 0, width: 400, height: 300)) { _ in 128 }
        let regions = try XCTUnwrap(TestPicture.regions(current, reference, rowStride: 2))
        let area = regions.reduce(0.0) { $0 + Double($1.width * $1.height) }
        XCTAssertGreaterThan(area / Double(400 * 300), ScreenChangeClassifier.largeShare)
    }

    // MARK: - ScreenChangeClassifier

    private let frameArea = 3_024.0 * 1_964.0
    private let caret = CGRect(x: 800, y: 600, width: 4, height: 40)
    private let clock = CGRect(x: 2_800, y: 8, width: 30, height: 40)
    private let spinner = CGRect(x: 200, y: 900, width: 48, height: 48)

    func testAChangeSomewhereNewIsMeaningful() {
        var classifier = ScreenChangeClassifier()
        XCTAssertEqual(classifier.classify([caret], frameArea: frameArea, now: 0), .meaningful)
    }

    func testABlinkingCaretStopsCountingOnceItHasRepeated() {
        var classifier = ScreenChangeClassifier()
        var verdicts: [ScreenChangeClassifier.Verdict] = []
        var now = 0.0
        while now < 6 {
            verdicts.append(classifier.classify([caret], frameArea: frameArea, now: now))
            now += 0.53
        }
        // 0, 0.53 … 1.59: finding its feet; 2.12 on (5th blink, ≥ 2 s): repeating.
        XCTAssertEqual(Array(verdicts.prefix(4)), Array(repeating: .meaningful, count: 4))
        XCTAssertEqual(Array(verdicts.dropFirst(4)), Array(repeating: .repeating, count: verdicts.count - 4))
    }

    func testATickingClockRepeatsFromItsThirdSecond() {
        var classifier = ScreenChangeClassifier()
        let verdicts = (0..<10).map { classifier.classify([clock], frameArea: frameArea, now: Double($0)) }
        XCTAssertEqual(Array(verdicts.prefix(2)), [.meaningful, .meaningful])
        XCTAssertEqual(Array(verdicts.dropFirst(2)), Array(repeating: .repeating, count: 8))
    }

    func testASpinnerAtTheDisplayRateRepeatsAfterTwoSeconds() {
        var classifier = ScreenChangeClassifier()
        var lastMeaningful = -1.0
        for frame in 0..<600 {
            let now = Double(frame) / 60
            // The spinner's shape turns, so its changed box moves a little inside its place.
            let wobble = CGFloat(frame % 3) * 2
            let region = spinner.insetBy(dx: wobble, dy: 0)
            if classifier.classify([region], frameArea: frameArea, now: now) == .meaningful { lastMeaningful = now }
        }
        XCTAssertLessThan(lastMeaningful, ScreenChangeClassifier.establishAfter)
    }

    func testTypedTextStaysMeaningfulWhileItMovesOn() {
        var classifier = ScreenChangeClassifier()
        // 12 glyphs a second along a line, wrapping every 70 glyphs; each
        // frame's change is the new glyph and the caret moving past it.
        for i in 0..<240 {
            let now = Double(i) / 12
            let column = i % 70, line = i / 70
            let glyph = CGRect(x: 100 + column * 16, y: 300 + line * 40, width: 20, height: 40)
            XCTAssertEqual(classifier.classify([glyph], frameArea: frameArea, now: now), .meaningful, "glyph \(i)")
        }
    }

    func testALargeChangeIsAlwaysMeaningful() {
        var classifier = ScreenChangeClassifier()
        let scrollView = CGRect(x: 0, y: 100, width: 1_500, height: 1_500)   // ~38% of the frame
        for frame in 0..<300 {
            XCTAssertEqual(classifier.classify([scrollView], frameArea: frameArea, now: Double(frame) / 60), .meaningful)
        }
        XCTAssertTrue(classifier.places.isEmpty, "large changes never become a place")
    }

    func testSomethingNewNextToAKnownSpinnerIsMeaningful() {
        var classifier = ScreenChangeClassifier()
        for frame in 0..<180 { _ = classifier.classify([spinner], frameArea: frameArea, now: Double(frame) / 60) }
        XCTAssertEqual(classifier.classify([spinner], frameArea: frameArea, now: 3.02), .repeating)
        let message = CGRect(x: 400, y: 1_200, width: 900, height: 44)
        XCTAssertEqual(classifier.classify([spinner, message], frameArea: frameArea, now: 3.04), .meaningful)
        XCTAssertEqual(classifier.classify([spinner], frameArea: frameArea, now: 3.06), .repeating)
    }

    func testAPlaceIsForgottenAfterSixQuietSeconds() {
        var classifier = ScreenChangeClassifier()
        for second in 0..<4 { _ = classifier.classify([clock], frameArea: frameArea, now: Double(second)) }
        XCTAssertEqual(classifier.classify([clock], frameArea: frameArea, now: 4), .repeating)
        XCTAssertEqual(classifier.classify([clock], frameArea: frameArea, now: 10.5), .meaningful, "forgotten: new again")
    }

    func testTypingCannotPushAKnownSpinnerOut() {
        var classifier = ScreenChangeClassifier()
        for frame in 0..<180 { _ = classifier.classify([spinner], frameArea: frameArea, now: Double(frame) / 60) }
        for i in 0..<100 {
            let glyph = CGRect(x: 100 + (i % 70) * 16, y: 300 + (i / 70) * 40, width: 20, height: 40)
            _ = classifier.classify([glyph, spinner], frameArea: frameArea, now: 3 + Double(i) / 100)
        }
        XCTAssertLessThanOrEqual(classifier.places.count, ScreenChangeClassifier.maxPlaces)
        XCTAssertEqual(classifier.classify([spinner], frameArea: frameArea, now: 4.01), .repeating)
    }

    func testAPartOfAPlaceIsThatPlace() {
        var classifier = ScreenChangeClassifier()
        let label = CGRect(x: 100, y: 100, width: 200, height: 40)   // a status label that shimmers
        for frame in 0..<130 { _ = classifier.classify([label], frameArea: frameArea, now: Double(frame) / 60) }
        let part = CGRect(x: 180, y: 104, width: 30, height: 32)
        XCTAssertEqual(classifier.classify([part], frameArea: frameArea, now: 2.2), .repeating)
    }

    func testResetForgetsEverything() {
        var classifier = ScreenChangeClassifier()
        for second in 0..<4 { _ = classifier.classify([clock], frameArea: frameArea, now: Double(second)) }
        classifier.reset()
        XCTAssertTrue(classifier.places.isEmpty)
        XCTAssertEqual(classifier.classify([clock], frameArea: frameArea, now: 4), .meaningful)
    }

    // MARK: - FramePlane from a real pixel buffer

    func testItReadsTheLumaPlaneOfA420Frame() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 32, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer),
                       kCVReturnSuccess)
        let frame = try XCTUnwrap(buffer)
        let shape = FramePlane.withPlane(of: frame) { [$0.width, $0.height, $0.bytesPerPixel] }
        XCTAssertEqual(shape, [64, 32, 1])
        XCTAssertEqual(FramePlane.withPlane(of: frame) { FrameChangeProbe.isIdentical($0, $0) }, true)
    }

    func testItDoesNotReadOtherFormats() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_64RGBAHalf, nil, &buffer), kCVReturnSuccess)
        XCTAssertNil(FramePlane.withPlane(of: try XCTUnwrap(buffer)) { _ in true })
    }

    /// A 420v frame (the capture's format), its luma filled with `fill`.
    private func lumaFrame(width: Int = 320, height: Int = 200,
                           _ fill: (UnsafeMutablePointer<UInt8>, Int) -> Void = { _, _ in }) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           nil, &buffer), kCVReturnSuccess)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, 0)).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        memset(base, 90, bytesPerRow * height)
        fill(base, bytesPerRow)
        CVPixelBufferUnlockBaseAddress(frame, [])
        return frame
    }

    /// What the sender asks of each captured frame.
    func testComparingTwoCapturedFrames() throws {
        let reference = try lumaFrame()
        XCTAssertEqual(FrameChangeProbe.compare(try lumaFrame(), with: reference), .identical,
                       "same pixels in another buffer: an exact repeat")
        let spinner = try lumaFrame { base, bytesPerRow in
            for y in 40..<60 { memset(base + y * bytesPerRow + 100, 200, 20) }
        }
        guard case .changed(let regions) = FrameChangeProbe.compare(spinner, with: reference) else {
            return XCTFail("a change")
        }
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions.first?.minX, 100)
        XCTAssertEqual(regions.first?.maxX, 120)
        let thin = try lumaFrame { base, bytesPerRow in memset(base + 2 * bytesPerRow, 200, 50) }
        XCTAssertEqual(FrameChangeProbe.compare(thin, with: reference), .changed([]),
                       "a row the sample skips: changed, but nowhere to place it")
        XCTAssertEqual(FrameChangeProbe.compare(try lumaFrame(width: 160), with: reference), .unknown)
    }
}
