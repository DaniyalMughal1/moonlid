// Compiled into every receiver (iOS, the Mac receiver) through Shared/, and
// into the Mac tests. Pure: no clock of its own.

import Foundation

/// The receiver's `stalls` (PHONE-STATS, the performance overlay): frames that
/// arrived later than the Mac's own spacing explains.
///
/// It used to count every gap of more than 50 ms between two frames. Auto
/// pacing sends 15, 5 or 2 frames a second on purpose and a still screen sends
/// none, so at 15 fps every frame was a "stall" (`stalls` ≈ 15 in each one-second
/// window) although nothing was late, and a quiet stream looked like a broken
/// one.
///
/// Each frame carries the time the Mac submitted it to the encoder (`cap`, ms
/// on the Mac's clock), so the gap the Mac meant is the difference of two
/// `cap`s. A frame is a stall when it arrived more than `thresholdMs` later
/// than that gap explains: the encoder, the network or this device held it
/// back. A frame the Mac held on purpose (pacing, a still screen) is stamped
/// when it is finally submitted, so it never counts. Without the Mac's times
/// (an old sender), or across a jump of the Mac's clock, the old rule applies.
struct VideoStallCounter: Equatable {
    static let thresholdMs = 50.0
    /// A sender gap outside 0...this is a clock step, not a cadence.
    static let maxSenderGapMs = 3_600_000.0

    private var lastArrivalMs: Double?
    private var lastSenderMs: Double?

    /// Whether a frame arriving `arrivalGapMs` after the one before is a stall,
    /// given the Mac's gap between submitting the two (nil: unknown).
    static func isStall(arrivalGapMs: Double, senderGapMs: Double?) -> Bool {
        if let senderGapMs, senderGapMs >= 0, senderGapMs <= maxSenderGapMs {
            return arrivalGapMs - senderGapMs > thresholdMs
        }
        return arrivalGapMs > thresholdMs
    }

    /// One frame: `arrivalMs` on this device's clock, `senderMs` its `cap`
    /// (nil when the frame carried none). Whether it counts as a stall.
    mutating func noteFrame(arrivalMs: Double, senderMs: Double?) -> Bool {
        defer {
            lastArrivalMs = arrivalMs
            lastSenderMs = senderMs
        }
        guard let lastArrivalMs else { return false }
        let senderGap = senderMs.flatMap { now in lastSenderMs.map { now - $0 } }
        return Self.isStall(arrivalGapMs: arrivalMs - lastArrivalMs, senderGapMs: senderGap)
    }

    /// A new connection or a video reset: the next frame has nothing to follow.
    mutating func reset() {
        lastArrivalMs = nil
        lastSenderMs = nil
    }
}
