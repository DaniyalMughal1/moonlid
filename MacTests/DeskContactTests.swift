import XCTest
import CoreGraphics

final class DeskContactTests: XCTestCase {
    private let flat = Array(repeating: 450.0, count: DeskSurface.grid.count)

    func testTiltedSurfaceAndBoundaries() throws {
        func z(_ p: CGPoint) -> Double { 500 / (1 + 0.2 * p.x - 0.4 * p.y) }
        let tilted = DeskSurface.grid.map(z)
        let surface = try XCTUnwrap(DeskSurface(frames: [tilted, tilted, flat]))
        let point = CGPoint(x: 0.39, y: 0.47)
        XCTAssertEqual(try XCTUnwrap(surface.depth(at: point)), z(point), accuracy: 0.001)
        XCTAssertNil(surface.depth(at: .zero))
        XCTAssertTrue(surface.matches(tilted))
        XCTAssertFalse(surface.matches(flat))
    }

    func testMissingDepthAndUnstableReference() throws {
        XCTAssertNil(DeskSurface(frames: []))
        XCTAssertNil(DeskSurface(frames: [[100]]))
        XCTAssertNil(DeskSurface(frames: [flat.map { _ in .nan }]))
        XCTAssertNil(DeskSurface(frames: [flat, flat.map { $0 + 25 }]))
        var hole = flat
        hole[hole.count / 2] = .nan
        let partial = try XCTUnwrap(DeskSurface(frames: [hole]))
        XCTAssertNil(partial.depth(at: CGPoint(x: 0.51, y: 0.51)))
        XCTAssertEqual(partial.depth(at: CGPoint(x: 0.25, y: 0.35)), 450)
        XCTAssertNil(DeskFinger(rest: [0], hover: [15]))
        XCTAssertNil(DeskFinger(rest: [12], hover: [15]))
        XCTAssertNil(DeskFinger(rest: [12], hover: [.nan]))
        XCTAssertNil(DeskFinger(rest: [6,12,18], hover: [20,20,20]))
    }

    func testHysteresisOcclusionAndStalls() throws {
        var finger = try XCTUnwrap(DeskFinger(rest: [10], hover: [30]))
        var time = 0.0
        func feed(_ values: [Double?]) {
            for value in values {
                time += 0.04
                finger.update(clearance: value, time: time)
            }
        }
        feed([30,30,10,19])
        XCTAssertEqual(finger.state, .hover)
        feed([11,12,18,19])
        XCTAssertEqual(finger.state, .touching)
        XCTAssertEqual(finger.count, 1)
        feed([nil])
        XCTAssertEqual(finger.state, .unknown)
        XCTAssertNil(finger.difference)
        feed([12,12,30,30])
        time += 0.3
        feed([10,10,30,30,nil,10,10])
        XCTAssertEqual(finger.count, 1)
        feed([30,30,11,11])
        XCTAssertEqual(finger.count, 2)
        feed([.nan])
        XCTAssertEqual(finger.state, .unknown)
    }

    func testCalibrationAndIndependentFingers() {
        var lab = DeskCalibration()
        var time = 0.0
        func frames(_ values: [Double?], number: Int = DeskCalibration.sampleCount) {
            for _ in 0..<number {
                time += 0.04
                lab.process(grid: flat, handPresent: !values.isEmpty, readings: values, time: time)
            }
        }
        lab.capture()
        frames([10,14])
        XCTAssertEqual(lab.problem, .handInFrame)
        lab.capture()
        frames([])
        XCTAssertEqual(lab.step, .rest)
        lab.capture()
        frames([10,nil])
        XCTAssertEqual(lab.problem, .missingTips)
        lab.capture()
        frames([10,nil], number: 2)
        XCTAssertTrue(lab.collecting)
        frames([10,14])
        lab.capture()
        frames([11,15])
        XCTAssertEqual(lab.problem, .unclearContact)
        XCTAssertEqual(lab.step, .rest)
        lab.capture()
        frames([10,14])
        lab.capture()
        frames([30,32])
        XCTAssertEqual(lab.step, .test)
        frames([30,32])
        frames([11,31])
        XCTAssertEqual(lab.fingers.map(\.state), [.touching, .hover])
        frames([nil,15])
        XCTAssertEqual(lab.fingers.map(\.state), [.unknown, .touching])
        XCTAssertEqual(lab.fingers.map(\.count), [1,1])
        lab.resetCounts()
        XCTAssertEqual(lab.fingers.map(\.count), [0,0])
        for _ in 0..<6 {
            lab.process(grid: flat.map { $0 + 40 }, handPresent: false, readings: [], time: time)
        }
        XCTAssertEqual(lab.step, .desk)
        XCTAssertEqual(lab.problem, .moved)
        XCTAssertTrue(lab.fingers.isEmpty)
    }
}
