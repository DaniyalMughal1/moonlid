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

// Camera buffers are rotated into the interface orientation before Vision
// runs. Rotate the device axes to match, then account for the unmirrored
// front camera's image right and down being opposite screen right and up.
enum DeskOrientation {
    case portrait, upsideDown, landscapeLeft, landscapeRight

    func orientedGravity(_ g: SIMD3<Double>) -> SIMD3<Double> {
        switch self {
        case .portrait: g
        case .upsideDown: SIMD3(-g.x, -g.y, g.z)
        case .landscapeLeft: SIMD3(g.y, -g.x, g.z)
        case .landscapeRight: SIMD3(-g.y, g.x, g.z)
        }
    }

    // The sensor reports its field of view along the native horizontal
    // axis. Maximize the downward reach first, then the width across the desk.
    func coverage(degrees: Double, aspect: Double, zoom: Double) -> (vertical: Double, horizontal: Double) {
        let long = tan(degrees * .pi / 360) / zoom
        let short = long / aspect
        switch self {
        case .portrait, .upsideDown: return (long, short)
        case .landscapeLeft, .landscapeRight: return (short, long)
        }
    }
}

// A horizontal desk has one height along gravity, even near the bottom of
// an upright camera image. Look for that height in the live depth map,
// without asking for an empty desk or blocking calibration on this fit.
struct DeskMap {
    let height: Double
    let points: [CGPoint]

    init?(projection: DeskProjection, gravity: SIMD3<Double>, excluding hand: CGRect,
          depth: (CGPoint) -> Double?) {
        var samples: [(point: CGPoint, height: Double)] = []
        for row in 1...19 {
            for column in 1...19 {
                let p = CGPoint(x: Double(column) / 20, y: Double(row) / 20)
                guard !hand.contains(p), let z = depth(p),
                      let h = DeskReading.height(at: p, depth: z, projection: projection, gravity: gravity),
                      (-600 ... -20).contains(h) else { continue }
                samples.append((p, h))
            }
        }
        guard samples.count >= 16 else { return nil }
        samples.sort { $0.height < $1.height }
        var start = 0
        var best = 0..<0
        for end in samples.indices {
            while samples[end].height - samples[start].height > 10 { start += 1 }
            if end - start + 1 > best.count { best = start..<(end + 1) }
        }
        // A single row on a vertical wall can also have constant height.
        // Require support across the image and along the desk.
        guard best.count >= 16 else { return nil }
        let patch = samples[best].map(\.point)
        let bounds = patch.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        guard bounds.width >= 0.30, bounds.height >= 0.095 else { return nil }
        height = samples[best.lowerBound + best.count / 2].height
        points = patch
    }
}

struct DeskReading {
    // Both heights are relative to the lens. Keep them in the same
    // coordinate system when the desk is briefly hidden by a hand.
    var height: Double?
    var surface: Double?
    var pose: SIMD2<Double>?

    static func height(at point: CGPoint, depth: Double, projection: DeskProjection,
                       gravity: SIMD3<Double>) -> Double? {
        guard (50...1500).contains(depth), (0.95...1.05).contains(simd_length(gravity)) else { return nil }
        let down = SIMD3(-gravity.x, -gravity.y, gravity.z)
        let distance = depth * simd_dot(projection.ray(point), down)
        guard (2...1500).contains(distance) else { return nil }
        return -distance
    }

    mutating func measure(heights: [Double], desk: DeskMap?) {
        surface = desk?.height
        // Reject samples that landed on the table through a fingertip
        // silhouette. At shallow angles the tip can obscure the entire pad.
        let valid = heights.filter { sample in
            guard let surface else { return sample.isFinite }
            return (2...80).contains(sample - surface)
        }
        height = valid.count >= 2 ? median(valid) : nil
    }

    // Relative to the base of this finger, so a sideways translation of
    // the whole hand doesn't look like a tap. Use equal units on both axes.
    static func pose(tip: CGPoint, base: CGPoint, size: CGSize) -> SIMD2<Double>? {
        let scale = max(size.width, size.height)
        guard scale > 0 else { return nil }
        let vector = SIMD2((tip.x - base.x) * size.width, (tip.y - base.y) * size.height) / scale
        return (0.025...1).contains(simd_length(vector)) ? vector : nil
    }
}

private func median(_ samples: [Double]) -> Double {
    let sorted = samples.sorted()
    return sorted[sorted.count / 2]
}

struct DeskFinger {
    enum State { case unknown, hover, touching }
    enum Source {
        case depth
        case pose(direction: SIMD2<Double>)
    }
    let source: Source
    private let resting: Double
    private let referenceSurface: Double?
    let separation: Double
    private(set) var state: State = .unknown
    private(set) var count = 0
    private var candidate: State = .unknown
    private var consecutive = 0
    private var previousTime: TimeInterval?
    private(set) var difference: Double?

    // Learn one signal per finger. Never switch units during a tap.
    init?(rest: [DeskReading], hover: [DeskReading]) {
        let minimum = 3 * DeskCalibration.sampleCount / 4
        func fit(_ a: [Double], _ b: [Double], gap: Double) -> (Double, Double)? {
            guard min(a.count, b.count) >= minimum else { return nil }
            let low = median(a), high = median(b)
            let noise = max(median(a.map { abs($0 - low) }), median(b.map { abs($0 - high) }))
            guard high - low >= max(gap, noise * 4) else { return nil }
            return (low, high - low)
        }

        let a = rest.compactMap(\.height).filter(\.isFinite)
        let b = hover.compactMap(\.height).filter(\.isFinite)
        if let (low, delta) = fit(a, b, gap: 6), delta <= 45 {
            source = .depth
            let surfaces = rest.compactMap { $0.height == nil ? nil : $0.surface }
            referenceSurface = surfaces.count >= minimum ? median(surfaces) : nil
            resting = low
            separation = delta
            return
        }

        // Learn the observed direction of the finger lift in the image.
        // The score describes similarity to the two poses, not millimetres.
        let p = rest.compactMap(\.pose).filter { simd_length($0).isFinite }
        let q = hover.compactMap(\.pose).filter { simd_length($0).isFinite }
        guard min(p.count, q.count) >= minimum else { return nil }
        let move = SIMD2(median(q.map(\.x)) - median(p.map(\.x)),
                         median(q.map(\.y)) - median(p.map(\.y)))
        guard simd_length(move) >= 0.012 else { return nil }
        let axis = simd_normalize(move)
        guard let (low, delta) = fit(p.map { simd_dot($0, axis) },
                                     q.map { simd_dot($0, axis) }, gap: 0.012) else { return nil }
        source = .pose(direction: axis)
        referenceSurface = nil
        resting = low
        separation = delta
    }

    mutating func resetCount() { count = 0 }

    // Only a witnessed hover -> touch counts. Never infer an edge across
    // occlusion, a stalled camera or a finger entering the test area.
    mutating func update(_ reading: DeskReading, time: TimeInterval) {
        if let last = previousTime, time - last > 0.18 || time <= last {
            state = .unknown
            consecutive = 0
        }
        previousTime = time
        let value: Double?
        let tolerance: Double
        switch source {
        case .depth:
            // A large change in surface height invalidates the resting
            // reference. Missing desk depth alone needn't lose the finger.
            if let referenceSurface, let current = reading.surface, abs(current - referenceSurface) > 10 {
                value = nil
            } else {
                value = reading.height
            }
            tolerance = 8
        case .pose(let axis):
            value = reading.pose.map { simd_dot($0, axis) }
            tolerance = separation * 0.6
        }
        guard let value, value.isFinite, value >= resting - tolerance else {
            state = .unknown
            difference = nil
            consecutive = 0
            return
        }
        let delta = value - resting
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
    enum Step { case rest, hover, test }
    enum Problem { case missingTips, unclearContact, moved }
    static let sampleCount = 12

    private(set) var step: Step = .rest
    private(set) var problem: Problem?
    private(set) var fingers: [DeskFinger] = []
    private(set) var collecting = false
    private var samples: [[DeskReading]] = []
    var progress: Double { Double(samples.count) / Double(Self.sampleCount) }
    private var missedSamples = 0
    private var rest: [[DeskReading]] = []
    private var referenceGravity: SIMD3<Double>?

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

    // Readings are in index / middle order, with empty values on tracking loss.
    mutating func process(_ readings: [DeskReading], gravity: SIMD3<Double>?, time: TimeInterval) {
        if let referenceGravity, let gravity, simd_distance(referenceGravity, gravity) > 0.06 {
            self = DeskCalibration()
            problem = .moved
            return
        }
        if step == .test {
            for i in fingers.indices {
                fingers[i].update(readings.count == 2 ? readings[i] : DeskReading(), time: time)
            }
            return
        }
        guard collecting else { return }
        guard readings.count == 2, readings.allSatisfy({ $0.height != nil || $0.pose != nil }) else {
            missedSamples += 1
            if missedSamples >= 8 {
                collecting = false
                samples.removeAll()
                problem = .missingTips
            }
            return
        }
        if step == .rest && samples.isEmpty { referenceGravity = gravity }
        samples.append(readings)
        guard samples.count == Self.sampleCount else { return }

        collecting = false
        defer { samples.removeAll() }
        if step == .rest {
            rest = samples
            step = .hover
            return
        }
        let calibrated = (0..<2).compactMap { i in
            DeskFinger(rest: rest.map { $0[i] }, hover: samples.map { $0[i] })
        }
        guard calibrated.count == 2 else {
            problem = .unclearContact
            return
        }
        fingers = calibrated
        step = .test
    }
}
