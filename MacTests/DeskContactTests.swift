import XCTest
import CoreGraphics

final class DeskContactTests: XCTestCase {
    private let flat = Array(repeating: 450.0, count: DeskSurface.grid.count)

    private let projection = DeskProjection(size: CGSize(width: 720, height: 1280),
                                            focal: CGPoint(x: 950, y: 950),
                                            principal: CGPoint(x: 360, y: 640))

    func testSlideAndLiftAcrossAngledDesk() throws {
        // Synthesize independent pinhole observations of a finger at a
        // fixed height above a desk, with camera pitch and small roll.
        for degrees in [0.0, 30, 45, 60] {
            let angle = degrees * .pi / 180
            func depth(_ point: CGPoint, lift: Double) -> Double {
                let x = (point.x * 720 - 360) / 950
                let y = (point.y * 1280 - 640) / 950
                let slope = 0.28 * x + 0.96 * y
                return (225 - lift) / (cos(angle) + sin(angle) * slope)
            }
            let desk = DeskSurface.grid.map { depth($0, lift: 0) }
            let surface = try XCTUnwrap(DeskSurface(frames: [desk, desk, flat], projection: projection))
            XCTAssertEqual(surface.tiltDegrees, degrees, accuracy: 0.01)
            XCTAssertEqual(surface.cameraHeight, 225, accuracy: 0.01)
            XCTAssertTrue(surface.matches(desk))
            XCTAssertFalse(surface.matches(flat))
            XCTAssertNil(surface.clearance(at: .zero, depth: 200))
            var finger = try XCTUnwrap(DeskFinger(rest: [12], hover: [27]))
            var time = 0.0
            for lift in [27.0, 12, 27] {
                for j in 0...10 {
                    let point = CGPoint(x: 0.75 - Double(j) * 0.05, y: 0.29 + Double(j) * 0.05)
                    let z = depth(point, lift: lift)
                    let distance = try XCTUnwrap(surface.clearance(at: point, depth: z))
                    XCTAssertEqual(distance, lift, accuracy: 0.01)
                    time += 0.04
                    finger.update(clearance: distance, time: time)
                    if j > 0 { XCTAssertEqual(finger.state, lift == 12 ? .touching : .hover) }
                }
            }
            XCTAssertEqual(finger.count, 1)
        }
    }

    func testBottomEdgeOnDeskWithNearDepthMissing() throws {
        // Lens 145 mm along the phone from the bottom edge, at 45°.
        // Simulate a sensor that returns no depth closer than 200 mm.
        let height = 145 / sqrt(2.0)
        func depth(_ p: CGPoint, lift: Double = 0) -> Double {
            let z = (height - lift) * sqrt(2) / (1 + (p.y * 1280 - 640) / 950)
            return z >= 200 && p.x >= 0.2 ? z : .nan
        }
        let desk = DeskSurface.grid.map { depth($0) }
        let surface = try XCTUnwrap(DeskSurface(frames: [desk], projection: projection))
        XCTAssertEqual(surface.cameraHeight, height, accuracy: 0.01)
        XCTAssertEqual(surface.tiltDegrees, 45, accuracy: 0.01)
        XCTAssertTrue(surface.matches(desk))
        XCTAssertLessThan(surface.area.maxY, 0.3)
        XCTAssertGreaterThanOrEqual(surface.area.minX, 0.2)
        XCTAssertNil(surface.clearance(at: CGPoint(x: 0.5, y: 0.5), depth: 145))
        var finger = try XCTUnwrap(DeskFinger(rest: [10], hover: [25]))
        var time = 0.0
        for lift in [25.0, 10, 25] {
            for y in [0.08, 0.11, 0.14] {
                let p = CGPoint(x: 0.5, y: y)
                let clearance = try XCTUnwrap(surface.clearance(at: p, depth: depth(p, lift: lift)))
                XCTAssertEqual(clearance, lift, accuracy: 0.01)
                time += 0.04
                finger.update(clearance: clearance, time: time)
            }
            XCTAssertEqual(finger.state, lift == 10 ? .touching : .hover)
        }
        XCTAssertEqual(finger.count, 1)
    }

    func testRejectsDisconnectedStrips() {
        let fragmented = DeskSurface.grid.map { p in
            p.y < 0.12 || p.y > 0.88 ? 250.0 : .nan
        }
        XCTAssertNil(DeskSurface(frames: [fragmented], projection: projection))
    }

    func testObliqueDeskWithNoiseHolesAndDistantBackground() throws {
        func depth(_ p: CGPoint) -> Double {
            300 * sqrt(2) / (1 + (p.y * 1280 - 640) / 950)
        }
        let grid = DeskSurface.grid.enumerated().map { i, p -> Double in
            if p.y < 0.39 { return 1300 }
            if i.isMultiple(of: 9) { return .nan }
            return depth(p) + Double(i % 5 - 2)
        }
        let surface = try XCTUnwrap(DeskSurface(frames: [grid], projection: projection))
        XCTAssertEqual(surface.tiltDegrees, 45, accuracy: 1)
        XCTAssertEqual(surface.cameraHeight, 300, accuracy: 2)
        XCTAssertTrue(surface.matches(grid))
        let center = CGPoint(x: 0.5, y: 0.5)
        XCTAssertNil(surface.clearance(at: center, depth: .nan))
        XCTAssertEqual(try XCTUnwrap(surface.clearance(at: center, depth: depth(center))), 0, accuracy: 1)
    }

    func testMissingDepthAndUnstableReference() throws {
        XCTAssertNil(DeskSurface(frames: [], projection: projection))
        XCTAssertNil(DeskSurface(frames: [[100]], projection: projection))
        XCTAssertNil(DeskSurface(frames: [flat.map { _ in .nan }], projection: projection))
        XCTAssertNil(DeskSurface(frames: [flat, flat.map { $0 + 25 }], projection: projection))
        var hole = flat
        hole[hole.count / 2] = .nan
        let partial = try XCTUnwrap(DeskSurface(frames: [hole], projection: projection))
        let point = CGPoint(x: 0.51, y: 0.55)
        XCTAssertEqual(try XCTUnwrap(partial.clearance(at: point, depth: 435)), 15, accuracy: 0.001)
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
                lab.process(grid: flat, projection: projection, handPresent: !values.isEmpty, readings: values, time: time)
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
        frames([30,32])
        for _ in 0..<8 {
            time += 0.04
            lab.process(grid: flat.map { _ in .nan }, projection: projection,
                        handPresent: true, readings: [10,14], time: time)
        }
        XCTAssertEqual(lab.problem, .obscured)
        XCTAssertEqual(lab.step, .test)
        XCTAssertEqual(lab.fingers.map(\.state), [.unknown, .unknown])
        frames([10,14])
        XCTAssertNil(lab.problem)
        XCTAssertEqual(lab.fingers.map(\.count), [1,1])
        lab.resetCounts()
        XCTAssertEqual(lab.fingers.map(\.count), [0,0])
        for _ in 0..<6 {
            lab.process(grid: flat.map { $0 + 40 }, projection: projection, handPresent: false, readings: [], time: time)
        }
        XCTAssertEqual(lab.step, .desk)
        XCTAssertEqual(lab.problem, .moved)
        XCTAssertTrue(lab.fingers.isEmpty)
    }
}
