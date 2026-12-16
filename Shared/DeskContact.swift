import CoreGraphics
import Foundation
import simd

// Normalized coordinates in the oriented, unmirrored image (top left
// origin). The depth map gives camera Z, so each ray has a Z of one.
struct DeskProjection {
    let size: CGSize
    let focal: CGPoint
    let principal: CGPoint
    var distortionCenter: CGPoint = .zero
    var rectification: [Float] = []

    func ray(_ point: CGPoint) -> SIMD3<Double> {
        var x = point.x * size.width, y = point.y * size.height
        if rectification.count > 1 {
            let dx = x - distortionCenter.x, dy = y - distortionCenter.y
            let radius = hypot(max(distortionCenter.x, size.width - distortionCenter.x),
                               max(distortionCenter.y, size.height - distortionCenter.y))
            let t = min(hypot(dx, dy) / radius, 1) * Double(rectification.count - 1)
            let i = min(Int(t), rectification.count - 2)
            let adjustment = Double(rectification[i]) +
                (t - Double(i)) * Double(rectification[i + 1] - rectification[i])
            x += dx * adjustment
            y += dy * adjustment
        }
        return SIMD3((x - principal.x) / focal.x, (y - principal.y) / focal.y, 1)
    }
}

struct DeskSurface {
    static let zone = CGRect(x: 0.10, y: 0.05, width: 0.80, height: 0.90)
    private static let columns = 17
    private static let rows = 19
    static let grid: [CGPoint] = (0..<(columns * rows)).map { i in
        let u = CGFloat(i % columns) / CGFloat(columns - 1)
        let v = CGFloat(i / columns) / CGFloat(rows - 1)
        return CGPoint(x: zone.minX + zone.width * u, y: zone.minY + zone.height * v)
    }

    private let projection: DeskProjection
    private let normal: SIMD3<Double>
    private let reference: [(index: Int, factor: Double)]
    let area: CGRect
    let cameraHeight: Double
    var tiltDegrees: Double { acos(min(1, abs(normal.z))) * 180 / .pi }

    // Fit a plane to valid patches of the empty desk. A slanted view can
    // include a wall or distant background along the top of the box.
    init?(frames: [[Double]], projection: DeskProjection) {
        guard !frames.isEmpty, frames.allSatisfy({ $0.count == Self.grid.count }) else { return nil }
        let rays = Self.grid.map(projection.ray)
        var points: [SIMD3<Double>] = []
        var rows = Array(repeating: [SIMD3<Double>](), count: Self.rows)
        var depths = Array(repeating: Double.nan, count: rays.count)
        for i in rays.indices {
            let samples = frames.map { $0[i] }.filter { (100...1500).contains($0) }
            guard samples.count * 3 >= frames.count * 2 else { continue }
            let center = median(samples)
            guard median(samples.map { abs($0 - center) }) < 6 else { continue }
            let p = rays[i] * center
            points.append(p)
            depths[i] = center
            rows[i / Self.columns].append(p)
        }
        // With the bottom edge on the desk, only the far end of the
        // image may return depth. Spread anchors across measured rows.
        let covered = rows.filter { $0.count >= Self.columns / 2 }
        guard covered.count >= 3 else { return nil }
        let count = min(5, covered.count)
        var anchors: [SIMD3<Double>] = []
        for i in 0..<count {
            let row = covered[i * (covered.count - 1) / (count - 1)]
            anchors += [row[0], row[row.count / 2], row[row.count - 1]]
        }
        var best: [SIMD3<Double>] = []
        for (i, a) in anchors.enumerated() {
            for j in (i + 1)..<anchors.count {
                for c in anchors.dropFirst(j + 1) {
                    let cross = simd_cross(anchors[j] - a, c - a)
                    guard simd_length_squared(cross) > 1 else { continue }
                    let n = simd_normalize(cross)
                    let inliers = points.filter { abs(simd_dot(n, $0 - a)) < 7 }
                    if inliers.count > best.count { best = inliers }
                }
            }
        }
        guard best.count * 2 > points.count else { return nil }
        // Solve p · w = 1. Normalizing w yields the desk normal and
        // 1 / |w| is the perpendicular distance from camera to surface.
        var matrix = simd_double3x3(diagonal: .zero)
        var sum = SIMD3<Double>.zero
        for p in best {
            matrix += simd_double3x3(columns: (p * p.x, p * p.y, p * p.z))
            sum += p
        }
        guard matrix.determinant > 0 else { return nil }
        let w = matrix.inverse * sum
        let n = simd_normalize(w)
        let height = 1 / simd_length(w)
        guard (60...1500).contains(height), n.z > 0.30 else { return nil }
        let factors = rays.map { simd_dot(n, $0) }
        let supported = rays.indices.map { abs(height - depths[$0] * factors[$0]) < 10 }
        guard let area = Self.trackingArea(supported) else { return nil }
        self.area = area
        self.projection = projection
        normal = n
        cameraHeight = height
        reference = rays.indices.filter { supported[$0] }.map { ($0, factors[$0]) }
    }

    // Find the largest rectangle of measured desk, bridging isolated
    // holes in a row. Never extrapolate across a band of missing depth.
    private static func trackingArea(_ supported: [Bool]) -> CGRect? {
        var best: CGRect?
        var bestSize = 0
        for top in 0..<(rows - 2) {
            var valid = Array(repeating: true, count: columns)
            for bottom in top..<rows {
                var width = 0
                for x in 0..<columns {
                    let i = bottom * columns + x
                    let gap = x > 0 && x < columns - 1 && supported[i - 1] && supported[i + 1]
                    valid[x] = valid[x] && (supported[i] || gap)
                    width = valid[x] ? width + 1 : 0
                    let height = bottom - top + 1
                    let size = (width - 1) * (height - 1)
                    guard width >= columns / 2, height >= 3, size > bestSize else { continue }
                    let origin = grid[top * columns + x - width + 1]
                    best = CGRect(x: origin.x, y: origin.y,
                                  width: grid[i].x - origin.x, height: grid[i].y - origin.y)
                    bestSize = size
                }
            }
        }
        return best
    }

    // At 45° the same physical lift can produce very different changes
    // in camera Z at the near and far edges. Project onto the desk normal.
    func clearance(at point: CGPoint, depth: Double) -> Double? {
        guard area.contains(point), (50...1500).contains(depth) else { return nil }
        let factor = simd_dot(normal, projection.ray(point))
        guard factor > 0.10 else { return nil }
        return cameraHeight - depth * factor
    }

    func matches(_ grid: [Double]) -> Bool {
        guard grid.count == Self.grid.count else { return false }
        let visible = reference.filter { abs(cameraHeight - grid[$0.index] * $0.factor) < 10 }
        return visible.count > reference.count / 4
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
    enum Problem { case unstableDesk, missingTips, unclearContact, moved, handInFrame, obscured }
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
    mutating func process(grid: [Double], projection: DeskProjection, handPresent: Bool, readings: [Double?], time: TimeInterval) {
        if let surface, !surface.matches(grid) {
            for i in fingers.indices { fingers[i].update(clearance: nil, time: time) }
            // A hand can cover most of a narrow strip of visible desk.
            if handPresent {
                mismatches = 0
                fail(.obscured)
                return
            }
            mismatches += 1
            if mismatches >= 6 {
                self = DeskCalibration()
                problem = .moved
            }
            return
        }
        mismatches = 0
        if problem == .obscured { problem = nil }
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
            guard let reference = DeskSurface(frames: samples, projection: projection) else { fail(.unstableDesk); return }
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
