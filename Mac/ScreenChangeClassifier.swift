// The Mac sender's Auto pacing (and the Mac tests). Pure and clock-driven,
// apart from the small CVPixelBuffer adaptor at the bottom, so the change
// detection is unit tested without a capture.

import CoreGraphics
import CoreVideo
import Foundation

/// One plane of a frame's pixels, borrowed for a comparison: the luma plane of
/// a 420v/420f frame or the only plane of a BGRA one.
struct FramePlane {
    let base: UnsafeRawPointer
    let bytesPerRow: Int
    /// Pixels per row and rows.
    let width: Int
    let height: Int
    let bytesPerPixel: Int

    var rowBytes: Int { width * bytesPerPixel }

    func hasSameShape(as other: FramePlane) -> Bool {
        width == other.width && height == other.height && bytesPerPixel == other.bytesPerPixel
    }
}

/// Where a captured frame differs from the picture the receiver was last sent.
///
/// ScreenCaptureKit's dirty rectangles say where the window server composed,
/// not what changed: an app that draws with Metal or swaps a whole layer's
/// contents (Electron apps, GPU terminals, editors) reports its whole window
/// when only a spinner in it moved. Auto pacing read those rectangles as "a
/// big change" and held 15 fps for hours on a desktop that only had a spinner
/// running. Comparing pixels finds the spinner.
///
/// Cost is bounded: only every `rowStride` row is read (about 250 rows of a
/// 3024×1964 frame), and an unchanged row costs one `memcmp`. A change that
/// lies wholly between sampled rows is missed here; the frame then still goes
/// out (at the quiet pace), so nothing on screen is lost.
enum FrameChangeProbe {
    /// Horizontal gap, in pixels, that splits two changes on one row into
    /// separate regions (a clock at one end of the menu bar, a spinner at the other).
    static let splitGap = 48
    /// More regions than this are merged into one: a change that big is
    /// meaningful anyway, and the classifier's work stays bounded.
    static let maxRegions = 32

    /// About 240 sampled rows whatever the frame's height, 2 to 8 rows apart
    /// (8 rows is 4 points on a Retina display: a caret or a typed glyph
    /// always crosses a sampled row).
    static func rowStride(height: Int) -> Int {
        min(max(height / 240, 2), 8)
    }

    /// The regions (frame pixels) where `current` differs from `reference`,
    /// read on every `rowStride` row. Empty when no sampled row differs; nil
    /// when the two can't be compared (different size or format).
    static func changedRegions(current: FramePlane, reference: FramePlane, rowStride: Int) -> [CGRect]? {
        guard current.hasSameShape(as: reference), current.width > 0, current.height > 0 else { return nil }
        let stride = max(rowStride, 1)
        let gapBytes = splitGap * current.bytesPerPixel
        var open: [Box] = []
        var closed: [Box] = []
        var spans: [Range<Int>] = []
        // Rows on a fixed grid, so successive frames read the same rows.
        var y = stride / 2
        while y < current.height {
            spans.removeAll(keepingCapacity: true)
            differingSpans(current, reference, row: y, gapBytes: gapBytes, into: &spans)
            var next: [Box] = []
            for span in spans {
                let x0 = span.lowerBound / current.bytesPerPixel
                let x1 = (span.upperBound - 1) / current.bytesPerPixel + 1
                if let i = open.firstIndex(where: { $0.lastRow == y - stride && $0.overlaps(x0, x1, gap: splitGap) }) {
                    var box = open.remove(at: i)
                    box.extend(x0, x1, row: y)
                    next.append(box)
                } else if let i = next.firstIndex(where: { $0.overlaps(x0, x1, gap: splitGap) }) {
                    next[i].extend(x0, x1, row: y)
                } else {
                    next.append(Box(minX: x0, maxX: x1, firstRow: y, lastRow: y))
                }
            }
            closed.append(contentsOf: open)
            open = next
            y += stride
        }
        closed.append(contentsOf: open)
        var regions = closed.map { $0.rect(rowStride: stride, height: current.height) }
        if regions.count > maxRegions {
            regions = [regions.dropFirst().reduce(regions[0]) { $0.union($1) }]
        }
        return regions
    }

    /// Whether every pixel of the two frames is the same (stops at the first
    /// difference). For a frame the sampled rows found unchanged.
    static func isIdentical(_ current: FramePlane, _ reference: FramePlane) -> Bool {
        guard current.hasSameShape(as: reference) else { return false }
        let bytes = current.rowBytes
        for y in 0..<current.height
        where memcmp(current.base + y * current.bytesPerRow, reference.base + y * reference.bytesPerRow, bytes) != 0 {
            return false
        }
        return true
    }

    /// Byte ranges of row `y` that differ, runs closer than `gapBytes` merged.
    private static func differingSpans(_ a: FramePlane, _ b: FramePlane, row y: Int, gapBytes: Int,
                                       into spans: inout [Range<Int>]) {
        let pa = a.base + y * a.bytesPerRow
        let pb = b.base + y * b.bytesPerRow
        let count = a.rowBytes
        guard memcmp(pa, pb, count) != 0 else { return }
        // The current run of differing bytes, [runStart, runEnd).
        var runStart = -1
        var runEnd = 0
        var i = 0
        while i < count {
            let lo: Int, hi: Int
            if i + 8 <= count {
                guard pa.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                        != pb.loadUnaligned(fromByteOffset: i, as: UInt64.self) else { i += 8; continue }
                // The exact first and last differing byte within the word.
                var first = i, last = i + 7
                while pa.load(fromByteOffset: first, as: UInt8.self) == pb.load(fromByteOffset: first, as: UInt8.self) { first += 1 }
                while pa.load(fromByteOffset: last, as: UInt8.self) == pb.load(fromByteOffset: last, as: UInt8.self) { last -= 1 }
                lo = first
                hi = last + 1
                i += 8
            } else {
                guard pa.load(fromByteOffset: i, as: UInt8.self) != pb.load(fromByteOffset: i, as: UInt8.self) else { i += 1; continue }
                lo = i
                hi = i + 1
                i += 1
            }
            if runStart >= 0, lo - runEnd <= gapBytes {
                runEnd = hi
            } else {
                if runStart >= 0 { spans.append(runStart..<runEnd) }
                runStart = lo
                runEnd = hi
            }
        }
        if runStart >= 0 { spans.append(runStart..<runEnd) }
    }

    private struct Box {
        var minX: Int
        var maxX: Int
        var firstRow: Int
        var lastRow: Int

        func overlaps(_ x0: Int, _ x1: Int, gap: Int) -> Bool {
            x0 <= maxX + gap && x1 >= minX - gap
        }

        mutating func extend(_ x0: Int, _ x1: Int, row: Int) {
            minX = min(minX, x0)
            maxX = max(maxX, x1)
            lastRow = max(lastRow, row)
        }

        /// The change can reach up to a row short of the neighbouring sampled rows.
        func rect(rowStride: Int, height: Int) -> CGRect {
            let top = max(firstRow - (rowStride - 1), 0)
            let bottom = min(lastRow + rowStride, height)
            return CGRect(x: minX, y: top, width: maxX - minX, height: bottom - top)
        }
    }
}

/// Auto pacing's view of a frame's change: something new on screen, or only
/// places that keep changing on their own (a blinking caret, a clock's
/// seconds, a spinner, a progress bar).
///
/// Each changed region is matched against the places that changed recently.
/// A place that has changed at least `establishHits` times over at least
/// `establishAfter` seconds is *repeating*: its changes still go out, at the
/// quiet pace, but they no longer wake the stream or hold it at 15 fps.
/// Anything else is meaningful: a change somewhere new (typed text moves on
/// with every glyph, a new line or message appears below the last one), any
/// change of at least `largeShare` of the frame (a scroll, a window moving,
/// video), and a place during its first `establishAfter` seconds.
///
/// A place forgets after `forgetAfter` seconds without a change.
struct ScreenChangeClassifier: Equatable {
    enum Verdict: String, Equatable {
        /// Something new on screen: wakes the stream and keeps it changing.
        case meaningful
        /// Only places that keep changing on their own.
        case repeating
    }

    static let largeShare = 0.02
    static let establishHits = 3
    static let establishAfter: TimeInterval = 2
    static let forgetAfter: TimeInterval = 6
    static let maxPlaces = 24

    struct Place: Equatable {
        var rect: CGRect
        var firstSeen: TimeInterval
        var lastSeen: TimeInterval
        var hits: Int

        var isRepeating: Bool {
            hits >= ScreenChangeClassifier.establishHits && lastSeen - firstSeen >= ScreenChangeClassifier.establishAfter
        }
    }

    private(set) var places: [Place] = []

    /// Forgets every place: a new capture or a new connection.
    mutating func reset() {
        places.removeAll()
    }

    /// `regions`: where the frame differs from the picture last sent, in the
    /// same units as `frameArea`. `slack`: how far a region may reach past a
    /// place and still be part of it (the probe's row spacing vertically).
    mutating func classify(_ regions: [CGRect], frameArea: Double, now: TimeInterval,
                           slack: CGSize = CGSize(width: 2, height: 8)) -> Verdict {
        places.removeAll { now - $0.lastSeen > Self.forgetAfter }
        var verdict = Verdict.repeating
        for region in regions where !region.isEmpty {
            if frameArea <= 0 || Double(region.width * region.height) / frameArea >= Self.largeShare {
                verdict = .meaningful
                continue
            }
            if let i = bestMatch(for: region, slack: slack) {
                if !places[i].rect.insetBy(dx: -slack.width, dy: -slack.height).contains(region) {
                    let grown = places[i].rect.union(region)
                    if Double(grown.width * grown.height) / frameArea < Self.largeShare { places[i].rect = grown }
                }
                places[i].lastSeen = now
                places[i].hits += 1
                if !places[i].isRepeating { verdict = .meaningful }
            } else {
                places.append(Place(rect: region, firstSeen: now, lastSeen: now, hits: 1))
                verdict = .meaningful
            }
        }
        if places.count > Self.maxPlaces { evict() }
        return verdict
    }

    /// The place `region` belongs to: one that contains it, else the one it
    /// overlaps most, by at least half of the two together.
    private func bestMatch(for region: CGRect, slack: CGSize) -> Int? {
        var best: (index: Int, score: Double)?
        for (i, place) in places.enumerated() {
            let score: Double
            if place.rect.insetBy(dx: -slack.width, dy: -slack.height).contains(region) {
                score = 2
            } else {
                let overlap = place.rect.intersection(region)
                guard !overlap.isNull, !overlap.isEmpty else { continue }
                let shared = Double(overlap.width * overlap.height)
                let together = Double(place.rect.width * place.rect.height + region.width * region.height) - shared
                guard together > 0 else { continue }
                score = shared / together
                guard score >= 0.5 else { continue }
            }
            if score > (best?.score ?? 0) { best = (i, score) }
        }
        return best?.index
    }

    /// Too many places: the oldest one still finding its feet goes first,
    /// so typing can't push a known clock or spinner out.
    private mutating func evict() {
        while places.count > Self.maxPlaces {
            let candidates = places.indices.filter { !places[$0].isRepeating }
            let pool = candidates.isEmpty ? Array(places.indices) : candidates
            guard let oldest = pool.min(by: { places[$0].lastSeen < places[$1].lastSeen }) else { return }
            places.remove(at: oldest)
        }
    }
}

extension FramePlane {
    /// Runs `body` with the comparable plane of `buffer` locked for reading;
    /// nil for a pixel format the probe doesn't read.
    static func withPlane<T>(of buffer: CVPixelBuffer, _ body: (FramePlane) -> T) -> T? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
            return body(FramePlane(base: UnsafeRawPointer(base), bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                                   width: CVPixelBufferGetWidthOfPlane(buffer, 0),
                                   height: CVPixelBufferGetHeightOfPlane(buffer, 0), bytesPerPixel: 1))
        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
            return body(FramePlane(base: UnsafeRawPointer(base), bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                   width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                                   bytesPerPixel: 4))
        default:
            return nil
        }
    }
}

extension FrameChangeProbe {
    enum Comparison: Equatable {
        /// Every pixel of the compared plane is the same.
        case identical
        /// Where the sampled rows differ. Empty: they all match, but some
        /// row between them doesn't (a change too thin to place).
        case changed([CGRect])
        /// Not comparable: another size, or a pixel format the probe doesn't read.
        case unknown
    }

    /// Compares a captured frame with the reference: the sampled rows
    /// first, and every row only when those all match.
    static func compare(_ current: CVPixelBuffer, with reference: CVPixelBuffer) -> Comparison {
        let result = FramePlane.withPlane(of: current) { a in
            FramePlane.withPlane(of: reference) { b -> Comparison in
                guard let regions = changedRegions(current: a, reference: b,
                                                   rowStride: rowStride(height: a.height)) else { return .unknown }
                return regions.isEmpty && isIdentical(a, b) ? .identical : .changed(regions)
            }
        }
        return (result ?? nil) ?? .unknown
    }
}
