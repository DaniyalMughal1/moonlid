import XCTest
import CoreGraphics

final class DeskContactTests: XCTestCase {
    private let projection = DeskProjection(size: CGSize(width: 720, height: 1280),
                                            focal: CGPoint(x: 950, y: 950),
                                            principal: CGPoint(x: 360, y: 640))
    private let rest = DeskReading(height: -90)
    private let hover = DeskReading(height: -70)
    private let down = DeskReading(pose: SIMD2(0.01, 0.22))
    private let up = DeskReading(pose: SIMD2(0.01, 0.17))

    private func samples(_ reading: DeskReading) -> [DeskReading] {
        Array(repeating: reading, count: DeskCalibration.sampleCount)
    }

    func testSlideAndLiftWithoutDeskDepth() throws {
        // Simulate a front camera, including slight phone roll. The lens
        // is 145 mm along the phone from its base resting on the desk.
        for degrees in [30.0, 45, 60] {
            let angle = degrees * .pi / 180
            let gravity = SIMD3(-0.28 * sin(angle), -0.96 * sin(angle), cos(angle))
            let height = 145 * sin(angle)
            func reading(_ point: CGPoint, lift: Double) throws -> DeskReading {
                let x = (point.x * 720 - 360) / 950
                let y = (point.y * 1280 - 640) / 950
                let slope = 0.28 * x + 0.96 * y
                let z = (height - lift) / (cos(angle) + sin(angle) * slope)
                let value = try XCTUnwrap(DeskReading.height(at: point, depth: z,
                                                            projection: projection, gravity: gravity))
                XCTAssertEqual(value, lift - height, accuracy: 0.01)
                return DeskReading(height: value)
            }
            let center = CGPoint(x: 0.5, y: 0.4)
            var finger = try XCTUnwrap(DeskFinger(rest: samples(try reading(center, lift: 12)),
                                                  hover: samples(try reading(center, lift: 27))))
            var time = 0.0
            for lift in [27.0, 12, 27] {
                for j in 0...10 {
                    let point = CGPoint(x: 0.75 - Double(j) * 0.05, y: 0.2 + Double(j) * 0.035)
                    time += 0.04
                    finger.update(try reading(point, lift: lift), time: time)
                    XCTAssertEqual(try XCTUnwrap(finger.difference), lift - 12, accuracy: 0.01)
                    if j > 0 { XCTAssertEqual(finger.state, lift == 12 ? .touching : .hover) }
                }
            }
            XCTAssertEqual(finger.count, 1)
        }
    }

    func testWideCameraCoverageAndOrientation() {
        let normal = DeskOrientation.portrait.coverage(degrees: 65, aspect: 16/9, zoom: 1)
        let wide = DeskOrientation.portrait.coverage(degrees: 78, aspect: 4/3, zoom: 1)
        let zoomed = DeskOrientation.portrait.coverage(degrees: 78, aspect: 4/3, zoom: 1.5)
        let landscape = DeskOrientation.landscapeLeft.coverage(degrees: 78, aspect: 4/3, zoom: 1)
        XCTAssertGreaterThan(wide.vertical, normal.vertical)
        XCTAssertGreaterThan(normal.vertical, zoomed.vertical)
        XCTAssertEqual(landscape.vertical, wide.horizontal)
        XCTAssertEqual(landscape.horizontal, wide.vertical)
        let upright = SIMD3<Double>(0,-1,0)
        XCTAssertEqual(DeskOrientation.landscapeRight.orientedGravity(SIMD3(-1,0,0)), upright)
        XCTAssertEqual(DeskOrientation.landscapeLeft.orientedGravity(SIMD3(1,0,0)), upright)
        XCTAssertEqual(DeskOrientation.upsideDown.orientedGravity(SIMD3(0,1,0)), upright)
    }

    func testLiveMapOnUprightAndReclinedPhone() throws {
        // Independent pinhole geometry. A positive lean points the screen
        // above the horizon and pushes the visible surface down the image.
        for degrees in [-15.0, 0, 12] {
            let lean = degrees * .pi / 180
            let gravity = SIMD3(0, -cos(lean), -sin(lean))
            let height = 145 * cos(lean)
            func depth(_ p: CGPoint, lift: Double) -> Double? {
                let slope = (p.y * 1280 - 640) / 950
                let down = slope * cos(lean) - sin(lean)
                guard down > 0 else { return nil }
                let z = (height - lift) / down
                return (150...950).contains(z) ? z : nil
            }
            let hand = CGRect(x: 0.35, y: 0.4, width: 0.3, height: 0.6)
            let desk = try XCTUnwrap(DeskMap(projection: projection, gravity: gravity, excluding: hand) { point in
                XCTAssertFalse(hand.contains(point))
                if point.x < 0.2 { return 600 } // Background
                if point.x > 0.85 { return nil }
                return depth(point, lift: 0).map { $0 + sin(point.x * 74) * 2 }
            })
            XCTAssertEqual(desk.height, -height, accuracy: 1)
            XCTAssertFalse(desk.points.contains(where: hand.contains))
            if degrees >= 0 { XCTAssertTrue(desk.points.allSatisfy { $0.y > 0.5 }) }
            func reading(_ range: Double, lift: Double) throws -> DeskReading {
                // Project an in-range physical fingertip. A fixed image
                // row can fall inside the near blind spot as tilt changes.
                let slope = ((height - lift) / range + sin(lean)) / cos(lean)
                let y = (640 + 950 * slope) / 1280
                XCTAssertTrue((0...1).contains(y))
                let point = CGPoint(x: 0.5, y: y)
                let z = try XCTUnwrap(depth(point, lift: lift))
                let h = try XCTUnwrap(DeskReading.height(at: point, depth: z, projection: projection, gravity: gravity))
                var result = DeskReading()
                result.measure(heights: [desk.height, h, h], desk: desk)
                XCTAssertEqual(try XCTUnwrap(result.height), lift - height, accuracy: 0.01)
                return result
            }
            var finger = try XCTUnwrap(DeskFinger(rest: samples(try reading(420, lift: 12)),
                                                  hover: samples(try reading(420, lift: 27))))
            var time = 0.0
            for lift in [27.0, 12, 27] {
                for range in [350.0, 420, 500] {
                    time += 0.04
                    finger.update(try reading(range, lift: lift), time: time)
                }
                XCTAssertEqual(finger.state, lift == 12 ? .touching : .hover)
            }
            XCTAssertEqual(finger.count, 1)
            if degrees == -15 {
                XCTAssertNil(depth(CGPoint(x: 0.5, y: 0.93), lift: 27))
                finger.update(DeskReading(surface: desk.height), time: time + 0.04)
                XCTAssertEqual(finger.state, .unknown)
                XCTAssertEqual(finger.count, 1)
            }
        }
    }

    func testDeskDepthRejectsWallAndBackgroundSpill() throws {
        let gravity = SIMD3<Double>(0,-1,0)
        XCTAssertNil(DeskMap(projection: projection, gravity: gravity, excluding: .null) { _ in 480 })
        XCTAssertNil(DeskMap(projection: projection, gravity: gravity, excluding: .null) { _ in nil })
        let desk = try XCTUnwrap(DeskMap(projection: projection, gravity: gravity, excluding: .null) { p in
            p.y > 0.65 ? 145 * 950 / (p.y * 1280 - 640) : nil
        })
        var reading = DeskReading(pose: down.pose)
        reading.measure(heights: [-145, -144, -132], desk: desk)
        XCTAssertNil(reading.height)
        XCTAssertEqual(reading.pose, down.pose)
        reading.measure(heights: [-145, -132, -132], desk: desk)
        XCTAssertEqual(reading.height, -132)
        var finger = try XCTUnwrap(DeskFinger(rest: samples(reading),
                                              hover: samples(DeskReading(height: -116, surface: -145))))
        finger.update(DeskReading(height: -116), time: 0)
        finger.update(DeskReading(height: -116), time: 0.04)
        XCTAssertEqual(finger.state, .hover)
        finger.update(DeskReading(height: -132, surface: -170), time: 0.08)
        XCTAssertEqual(finger.state, .unknown)
        XCTAssertEqual(finger.count, 0)
    }

    func testInvalidDepthAndMotionAreIgnored() {
        let p = CGPoint(x: 0.5, y: 0.5)
        for depth in [Double.nan, .infinity, 0, 1600] {
            XCTAssertNil(DeskReading.height(at: p, depth: depth, projection: projection, gravity: SIMD3(0,0,1)))
        }
        XCTAssertNil(DeskReading.height(at: p, depth: 200, projection: projection, gravity: .zero))
        XCTAssertNil(DeskReading.height(at: p, depth: 200, projection: projection, gravity: SIMD3(0,0,-1)))
        XCTAssertNil(DeskReading.pose(tip: p, base: p, size: projection.size))
    }

    func testPoseOnlyIgnoresWholeHandTranslation() throws {
        func pose(_ x: Double, _ y: Double, lifted: Bool) -> DeskReading {
            let vector = DeskReading.pose(tip: CGPoint(x: x + 0.01, y: y + (lifted ? 0.17 : 0.22)),
                                          base: CGPoint(x: x, y: y), size: projection.size)
            return DeskReading(pose: vector)
        }
        var lab = DeskCalibration()
        var time = 0.0
        func frames(_ lifted: Bool, x: Double, y: Double) {
            for _ in 0..<DeskCalibration.sampleCount {
                time += 0.04
                let reading = pose(x, y, lifted: lifted)
                lab.process([reading, reading], gravity: nil, time: time)
            }
        }
        lab.capture()
        frames(false, x: 0.4, y: 0.4)
        lab.capture()
        frames(true, x: 0.4, y: 0.4)
        XCTAssertEqual(lab.step, .test)
        frames(true, x: 0.2, y: 0.6)
        frames(true, x: 0.7, y: 0.1)
        XCTAssertEqual(lab.fingers.map(\.state), [.hover, .hover])
        XCTAssertEqual(lab.fingers.map(\.count), [0,0])
        frames(false, x: 0.6, y: 0.2)
        XCTAssertEqual(lab.fingers.map(\.state), [.touching, .touching])
        XCTAssertEqual(lab.fingers.map(\.count), [1,1])
    }

    func testChoosesPoseWhenDepthIsSparseOrUnreliable() throws {
        let touch = DeskReading(height: -90, pose: down.pose)
        let lifted = DeskReading(height: -70, pose: up.pose)
        let good = try XCTUnwrap(DeskFinger(rest: samples(touch), hover: samples(lifted)))
        guard case .depth = good.source else { return XCTFail("Expected depth") }
        var sparse = samples(lifted)
        for i in 0..<5 { sparse[i].height = nil }
        let bad = samples(DeskReading(height: -89, pose: up.pose))
        for readings in [sparse, bad] {
            var finger = try XCTUnwrap(DeskFinger(rest: samples(touch), hover: readings))
            guard case .pose = finger.source else { return XCTFail("Expected pose") }
            finger.update(up, time: 0.01)
            finger.update(up, time: 0.05)
            XCTAssertEqual(finger.state, .hover)
            finger.update(rest, time: 0.09)
            XCTAssertEqual(finger.state, .unknown)
        }
    }

    func testRejectsIndistinguishableOrNoisyPoses() {
        XCTAssertNil(DeskFinger(rest: samples(down), hover: samples(down)))
        XCTAssertNil(DeskFinger(rest: samples(rest), hover: samples(DeskReading(height: -88))))
        XCTAssertNil(DeskFinger(rest: samples(rest), hover: samples(DeskReading(height: .nan))))
        let noisy = (0..<DeskCalibration.sampleCount).map { DeskReading(height: -90 + Double($0 % 3 - 1) * 9) }
        XCTAssertNil(DeskFinger(rest: noisy, hover: samples(hover)))
        XCTAssertNil(DeskFinger(rest: [], hover: []))
    }

    func testHysteresisOcclusionAndStalls() throws {
        var finger = try XCTUnwrap(DeskFinger(rest: samples(rest), hover: samples(hover)))
        var time = 0.0
        func feed(_ values: [Double?]) {
            for value in values {
                time += 0.04
                finger.update(DeskReading(height: value.map { $0 - 100 }), time: time)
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

    func testCalibrationRetryMixedSourcesAndTiltReset() {
        var lab = DeskCalibration()
        var time = 0.0
        func frames(_ readings: [DeskReading]) {
            for _ in 0..<DeskCalibration.sampleCount {
                time += 0.04
                lab.process(readings, gravity: SIMD3(0,-0.707,0.707), time: time)
            }
        }
        XCTAssertEqual(lab.step, .rest)
        lab.capture()
        frames([rest, DeskReading()])
        XCTAssertEqual(lab.problem, .missingTips)
        lab.capture()
        frames([rest, down])
        XCTAssertEqual(lab.step, .hover)
        lab.capture()
        frames([hover, down])
        XCTAssertEqual(lab.problem, .unclearContact)
        XCTAssertEqual(lab.step, .hover)
        lab.capture()
        frames([hover, up])
        XCTAssertEqual(lab.step, .test)
        XCTAssertNil(lab.problem)
        frames([hover, up])
        frames([rest, up])
        XCTAssertEqual(lab.fingers.map(\.state), [.touching, .hover])
        frames([DeskReading(), down])
        XCTAssertEqual(lab.fingers.map(\.state), [.unknown, .touching])
        XCTAssertEqual(lab.fingers.map(\.count), [1,1])
        lab.resetCounts()
        XCTAssertEqual(lab.fingers.map(\.count), [0,0])
        lab.process([], gravity: SIMD3(0,-0.8,0.6), time: time + 0.04)
        XCTAssertEqual(lab.step, .rest)
        XCTAssertEqual(lab.problem, .moved)
        XCTAssertTrue(lab.fingers.isEmpty)
    }
}
