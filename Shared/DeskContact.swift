import CoreGraphics
import Foundation

// All coordinates are normalized in the oriented, unmirrored camera image,
// origin at top left. Depth is measured along the camera axis in millimetres.
struct DeskSurface {
    static let zone = CGRect(x: 0.12, y: 0.20, width: 0.76, height: 0.60)
    private static let columns = 17
    private static let rows = 13
    static let grid: [CGPoint] = (0..<(columns * rows)).map { i in
        let u = CGFloat(i % columns) / CGFloat(columns - 1)
        let v = CGFloat(i / columns) / CGFloat(rows - 1)
        return CGPoint(x: zone.minX + zone.width * u, y: zone.minY + zone.height * v)
    }

    private let depths: [Double]
    var distance: Double { median(depths.filter(\.isFinite)) }

    // Capture an empty desk at several points over time. Work in image
    // space so the reference includes the same lens distortion as the hand.
    init?(frames: [[Double]]) {
        guard !frames.isEmpty, frames.allSatisfy({ $0.count == Self.grid.count }) else { return nil }
        var map = [Double]()
        for i in Self.grid.indices {
            let samples = frames.map { $0[i] }.filter { (100...1500).contains($0) }
            let center = samples.isEmpty ? Double.nan : median(samples)
            let stable = samples.count * 3 >= frames.count * 2 &&
                median(samples.map { abs($0 - center) }) < 5
            map.append(stable ? center : .nan)
        }
        // A few holes at the edge shouldn't invalidate the whole desk.
        // A cell with missing corners won't produce a contact reading.
        guard map.filter(\.isFinite).count * 5 >= map.count * 4 else { return nil }
        depths = map
    }

    // Inverse depth varies approximately linearly on a tilted plane.
    func depth(at point: CGPoint) -> Double? {
        guard Self.zone.contains(point) else { return nil }
        let u = (point.x - Self.zone.minX) / Self.zone.width * CGFloat(Self.columns - 1)
        let v = (point.y - Self.zone.minY) / Self.zone.height * CGFloat(Self.rows - 1)
        let col = min(Int(u), Self.columns - 2), row = min(Int(v), Self.rows - 2)
        let i = row * Self.columns + col
        let x = u - CGFloat(col), y = v - CGFloat(row)
        func interpolate(_ j: Int) -> Double {
            (1 - x) / depths[j] + x / depths[j + 1]
        }
        let result = 1 / ((1 - y) * interpolate(i) + y * interpolate(i + Self.columns))
        return result.isFinite ? result : nil
    }

    // Ignore the hand obscuring part of the reference. A large shift
    // across most of the frame means the stand or desk probably moved.
    func matches(_ grid: [Double]) -> Bool {
        guard grid.count == depths.count else { return false }
        return zip(grid, depths).filter { abs($0 - $1) < 12 }.count > depths.count / 3
    }
}

private func median(_ samples: [Double]) -> Double {
    let sorted = samples.sorted()
    return sorted[sorted.count / 2]
}

struct DeskFinger {
    enum State { case unknown, hover, touching }
    private(set) var state: State = .unknown
    private(set) var count = 0
    private var candidate: State = .unknown
    private var consecutive = 0
    private var previousTime: TimeInterval?
    private(set) var difference: Double?
    let resting: Double
    let separation: Double

    init?(rest: [Double], hover: [Double]) {
        guard !rest.isEmpty, !hover.isEmpty,
              rest.allSatisfy(\.isFinite), hover.allSatisfy(\.isFinite) else { return nil }
        let low = median(rest), high = median(hover)
        let noise = max(median(rest.map { abs($0 - low) }), median(hover.map { abs($0 - high) }))
        guard low > 2, low < 55, high - low >= max(6, noise * 4) else { return nil }
        resting = low
        separation = high - low
    }

    mutating func resetCount() { count = 0 }

    // Only a witnessed hover -> touch counts. Never infer an edge across
    // occlusion, a stalled camera or a finger entering the test area.
    mutating func update(clearance: Double?, time: TimeInterval) {
        if let last = previousTime, time - last > 0.18 || time <= last {
            state = .unknown
            consecutive = 0
        }
        previousTime = time
        guard let clearance, clearance.isFinite, clearance > 2, clearance >= resting - 8 else {
            state = .unknown
            difference = nil
            consecutive = 0
            return
        }
        let delta = clearance - resting
        difference = delta
        let next: State
        if delta <= separation * 0.30 { next = .touching }
        else if delta >= separation * 0.55 { next = .hover }
        else { next = state }
        consecutive = next == candidate ? consecutive + 1 : 1
        candidate = next
        guard consecutive >= 2, state != next else { return }
        if state == .hover && next == .touching { count += 1 }
        state = next
    }
}

struct DeskCalibration {
    enum Step { case desk, rest, hover, test }
    enum Problem { case unstableDesk, missingTips, unclearContact, moved, handInFrame }
    static let sampleCount = 12

    private(set) var step: Step = .desk
    private(set) var problem: Problem?
    private(set) var surface: DeskSurface?
    private(set) var fingers: [DeskFinger] = []
    private(set) var collecting = false
    private var samples: [[Double]] = []
    var progress: Double { Double(samples.count) / Double(Self.sampleCount) }
    private var missedSamples = 0
    private var rest: [[Double]] = []
    private var mismatches = 0

    mutating func capture() {
        guard step != .test, !collecting else { return }
        problem = nil
        samples.removeAll()
        missedSamples = 0
        collecting = true
    }

    mutating func resetCounts() {
        for i in fingers.indices { fingers[i].resetCount() }
    }

    // readings are the two pad clearances, in index / middle order.
    mutating func process(grid: [Double], handPresent: Bool, readings: [Double?], time: TimeInterval) {
        if let surface, !surface.matches(grid) {
            mismatches += 1
            for i in fingers.indices { fingers[i].update(clearance: nil, time: time) }
            if mismatches >= 6 {
                self = DeskCalibration()
                problem = .moved
            }
            return
        }
        mismatches = 0
        if step == .test {
            for i in fingers.indices {
                fingers[i].update(clearance: readings.count == 2 ? readings[i] : nil, time: time)
            }
            return
        }
        guard collecting else { return }
        if step == .desk {
            guard !handPresent else { fail(.handInFrame); return }
            samples.append(grid)
        } else {
            let values = readings.compactMap { $0 }
            guard values.count == 2 else {
                missedSamples += 1
                if missedSamples >= 5 { fail(.missingTips) }
                return
            }
            samples.append(values)
        }
        guard samples.count == Self.sampleCount else { return }
        collecting = false
        defer { samples.removeAll() }
        switch step {
        case .desk:
            guard let reference = DeskSurface(frames: samples) else { fail(.unstableDesk); return }
            surface = reference
            step = .rest
        case .rest:
            guard (0..<2).allSatisfy({ i in (2...55).contains(median(samples.map { $0[i] })) }) else {
                fail(.unclearContact)
                return
            }
            rest = samples
            step = .hover
        case .hover:
            let calibrated = (0..<2).compactMap { i in
                DeskFinger(rest: rest.map { $0[i] }, hover: samples.map { $0[i] })
            }
            guard calibrated.count == 2 else {
                step = .rest
                fail(.unclearContact)
                return
            }
            fingers = calibrated
            step = .test
        case .test: break
        }
    }

    private mutating func fail(_ reason: Problem) {
        collecting = false
        samples.removeAll()
        problem = reason
    }
}
