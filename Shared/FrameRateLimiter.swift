// Compiled into BOTH the Mac and iOS targets (see project.yml `sources`).
// Pure, platform-neutral, clock-only — kept separate from `MacSender` so
// it's directly unit-testable without VideoToolbox/ScreenCaptureKit.

import Foundation

/// Gates actual `VTCompressionSessionEncodeFrame` submissions to at most
/// `effectiveFPS` per second — the missing piece the black-screen regression
/// exposed: `SCStreamConfiguration.minimumFrameInterval` and VideoToolbox's
/// `kVTCompressionPropertyKey_ExpectedFrameRate` are both requests/hints, not
/// admission control. MEOW deliberately asks ScreenCaptureKit for roughly
/// double the target rate (capture headroom — see `MacSender.startCapture`),
/// so without this, a fast source can submit encode calls at up to ~2x the
/// intended rate, which is exactly the throughput this whole system exists
/// to stay under.
///
/// A deadline-based fractional limiter, not frame-count modulo/skipping:
/// modulo needs an integer frame count per source cadence to divide evenly,
/// which breaks the moment the target is an arbitrary codec-safe integer FPS
/// (118, 106, 55, ...) rather than a clean divisor of the source rate.
struct FrameRateLimiter {
    private var fps: Int
    private var nextDeadline: TimeInterval?

    init(fps: Int) {
        self.fps = max(fps, 1)
    }

    private var interval: TimeInterval { 1.0 / Double(fps) }

    /// Changes the target rate. Always resyncs (drops any pending deadline)
    /// rather than rescaling it — a rate change means the caller just
    /// rebuilt the encoder at the new rate (`setupEncoder`), so the next
    /// admitted frame should be judged against the NEW interval starting
    /// now, never a deadline computed under the old one.
    mutating func reconfigure(fps: Int) {
        self.fps = max(fps, 1)
        nextDeadline = nil
    }

    /// Forces the next call to admit and resync, with no memory of prior
    /// timing — a new capture generation/reconnect has no continuity with
    /// whatever cadence came before it.
    mutating func reset() {
        nextDeadline = nil
    }

    /// `now`: a monotonic clock reading in seconds (e.g.
    /// `ProcessInfo.processInfo.systemUptime`, the same clock MEOW's other
    /// throttled-log policies already key off) — never a frame/presentation
    /// timestamp, which can repeat, jump, or run on a different clock than
    /// admission is paced on.
    mutating func shouldAdmit(now: TimeInterval) -> Bool {
        guard let deadline = nextDeadline else {
            nextDeadline = now + interval
            return true
        }
        guard now >= deadline else { return false }
        // Advance from the deadline just met, not from `now` — keeps the
        // long-term rate accurate rather than drifting slower every time
        // encode work eats into the gap between admissions. BUT cap the
        // catch-up: after a gap longer than one interval (idle capture,
        // paused video, a slow stall), resync to `now` instead of admitting
        // a burst of "owed" frames back-to-back.
        nextDeadline = (now - deadline > interval) ? now + interval : deadline + interval
        return true
    }
}

extension FrameRateLimiter {
    /// When the next frame may be admitted; nil when one would be admitted now.
    var nextAdmission: TimeInterval? { nextDeadline }

    /// One frame interval at the current rate.
    var frameInterval: TimeInterval { interval }
}

/// Frame admission for one stream: the rate limit plus its trailing edge (#123).
///
/// The limit turns away a frame that comes too soon. While the picture keeps
/// changing that's right, because a newer frame follows within an interval.
/// When the picture stops, the frame turned away was the last change and
/// nothing follows it: ScreenCaptureKit sends no frame for an unchanged
/// screen, and Window view composes only when a window changed. The receiver
/// then shows a stale picture until something else moves. Measured on an M2
/// with a 60 Hz display (2026-11-05): at 30 FPS, 16 of 40 animations ended
/// with their final frame turned away.
///
/// So a frame turned away is held. If nothing newer goes out by one frame
/// interval after the limit's next deadline, the picture has stopped and the
/// held frame goes out then. During continuous motion a newer frame always
/// arrives before that, so pacing and latency stay as they were.
struct FrameAdmission {
    enum Decision: Equatable {
        /// Encode the frame now.
        case send
        /// Keep the frame as the latest one. `retryAt`: arm a retry for that
        /// time (the same clock as `now`); nil when one is already armed.
        case hold(retryAt: TimeInterval?)
    }

    private var limiter: FrameRateLimiter
    /// When the held frame goes out if nothing newer does; nil when nothing is held.
    private(set) var retryAt: TimeInterval?

    init(fps: Int) {
        limiter = FrameRateLimiter(fps: fps)
    }

    var isHolding: Bool { retryAt != nil }

    /// A rate change: the limit resyncs (see `FrameRateLimiter.reconfigure`).
    /// A held frame stays held; its retry admits it at the new rate.
    mutating func reconfigure(fps: Int) {
        limiter.reconfigure(fps: fps)
    }

    /// A new frame, or a held one whose retry came due.
    mutating func offer(now: TimeInterval) -> Decision {
        if limiter.shouldAdmit(now: now) {
            retryAt = nil
            return .send
        }
        return hold(now: now)
    }

    /// The limit admitted a frame but the encoder was too busy to take it:
    /// hold it like one the limit turned away.
    mutating func encoderBusy(now: TimeInterval) -> Decision {
        hold(now: now)
    }

    /// A retry fired: whether a frame is still held. Either way nothing is
    /// held afterwards; offer the frame again to send it (or hold it anew).
    mutating func retryFired() -> Bool {
        defer { retryAt = nil }
        return retryAt != nil
    }

    /// The latest frame went out some other way (a replay), or nothing may go
    /// out any more.
    mutating func clearHold() {
        retryAt = nil
    }

    private mutating func hold(now: TimeInterval) -> Decision {
        guard retryAt == nil else { return .hold(retryAt: nil) }
        let at = max(limiter.nextAdmission ?? now, now) + limiter.frameInterval
        retryAt = at
        return .hold(retryAt: at)
    }
}

/// A captured frame that repeats the picture already on the receiver.
///
/// ScreenCaptureKit hands over no pixels for an idle frame (nothing changed),
/// and those never reach the encoder. A `.complete` frame can still list no
/// dirty rectangle at all: the pixels are the same as the frame before. That
/// happens when only the pointer moves while it isn't drawn into the picture
/// (the local cursor echo draws it on the receiver). Encoding and sending
/// such a frame costs a hardware encode, bandwidth and a phone redraw for a
/// picture the phone already shows, so it is skipped. The pixels still
/// replace the kept frame, so a keyframe replay after a reconnect or a drop
/// sends the current picture.
enum StaticFrameFilter {
    /// `dirtyRectCount`: how many rectangles the frame's dirty-rect list
    /// holds; nil when it carries no list (unknown: treated as changed).
    /// `cursorInPicture`: the capture draws the pointer. A pointer move may
    /// then change pixels without a dirty rectangle, so the frame is kept.
    /// `keyframePending`: a keyframe is owed, and any frame may carry it.
    static func isRedundant(dirtyRectCount: Int?, cursorInPicture: Bool, keyframePending: Bool) -> Bool {
        dirtyRectCount == 0 && !cursorInPicture && !keyframePending
    }
}

/// How often the local cursor echo samples the pointer.
///
/// It used to poll at a fixed 120 Hz (and the sprite at 30 Hz on the main
/// thread) for the whole session, even with the pointer at rest for
/// minutes. After `idleAfter` seconds without movement both slow down; the
/// first movement seen puts them back at full rate, so the worst added
/// delay is one idle interval (50 ms).
struct CursorPollCadence: Equatable {
    static let activePositionInterval: TimeInterval = 0.008   // 120 Hz
    static let idlePositionInterval: TimeInterval = 0.05      // 20 Hz
    static let activeSpriteInterval: TimeInterval = 0.033     // 30 Hz
    static let idleSpriteInterval: TimeInterval = 0.1         // 10 Hz
    static let idleAfter: TimeInterval = 2

    enum Change: Equatable { case becameIdle, becameActive }

    private(set) var isIdle = false
    private var lastMovedAt: TimeInterval?

    /// One poll. Returns the change to apply to the timers, nil when none.
    mutating func poll(moved: Bool, now: TimeInterval) -> Change? {
        if moved || lastMovedAt == nil {
            lastMovedAt = now
            guard isIdle else { return nil }
            isIdle = false
            return .becameActive
        }
        guard !isIdle, let lastMovedAt, now - lastMovedAt >= Self.idleAfter else { return nil }
        isIdle = true
        return .becameIdle
    }

    var positionInterval: TimeInterval { isIdle ? Self.idlePositionInterval : Self.activePositionInterval }
    var spriteInterval: TimeInterval { isIdle ? Self.idleSpriteInterval : Self.activeSpriteInterval }
}

/// Auto pacing: how many frames a second a default-cap stream sends right
/// now, from what is happening on the screen. Pure and clock-driven, so it
/// is unit tested without a capture.
///
/// - Input from the receiver (touch, scroll, keys, pointer): the full cap
///   (30 by default) at once, held for `interactiveHold` after the last one.
/// - The picture keeps changing without input (an agent writing text):
///   `changingFPS`.
/// - Nothing meaningful changed for `quietAfter`: `quietFPS`. A static
///   screen sends nothing at all (`StaticFrameFilter`, and ScreenCaptureKit
///   sends no frame for it).
///
/// Steps up happen on the event itself; steps down only after a hold since
/// the last event, so it can't oscillate faster than the holds. Only the
/// sender's frame admission (`FrameAdmission`) follows it: the encoder and
/// the capture stream stay configured for the cap, so a tap never rebuilds
/// either. The admission's trailing edge still delivers the last change.
struct AutoFramePacing: Equatable {
    enum Activity: String, Equatable { case interactive, changing, quiet }

    static let interactiveHold: TimeInterval = 1.5
    static let quietAfter: TimeInterval = 3
    static let changingFPS = 15
    static let quietFPS = 5
    /// A change smaller than this share of the frame (a blinking caret, a
    /// clock's seconds) doesn't count as meaningful: it still goes out, at
    /// the current pace, but doesn't wake the stream.
    static let meaningfulAreaShare = 0.001

    private(set) var activity: Activity = .interactive
    private var lastInputAt: TimeInterval
    private var lastChangeAt: TimeInterval?

    /// Starts interactive, as if input just arrived: a stream begins when
    /// someone opens it.
    init(now: TimeInterval) {
        lastInputAt = now
    }

    static func isMeaningful(dirtyArea: Double, frameArea: Double) -> Bool {
        guard frameArea > 0 else { return true }
        return dirtyArea / frameArea >= meaningfulAreaShare
    }

    /// The frame rate for `activity` under `ceiling` (the encoder's rate,
    /// with every user, receiver, codec and heat limit already in it).
    func fps(ceiling: Int) -> Int {
        let ceiling = max(ceiling, 1)
        switch activity {
        case .interactive: return ceiling
        case .changing: return min(ceiling, Self.changingFPS)
        case .quiet: return min(ceiling, Self.quietFPS)
        }
    }

    /// Receiver input. Returns the new activity when it changed.
    mutating func noteInput(now: TimeInterval) -> Activity? {
        lastInputAt = now
        return set(.interactive)
    }

    /// A captured frame with a meaningful change.
    mutating func noteChange(now: TimeInterval) -> Activity? {
        lastChangeAt = now
        if let stepped = tick(now: now) { return stepped }
        return activity == .quiet ? set(.changing) : nil
    }

    /// Steps down once a hold has passed. Call it now and then (each
    /// frame, each ping); returns the new activity when it changed.
    mutating func tick(now: TimeInterval) -> Activity? {
        switch activity {
        case .interactive:
            guard now - lastInputAt >= Self.interactiveHold else { return nil }
            return set(recentlyChanged(now) ? .changing : .quiet)
        case .changing:
            return recentlyChanged(now) ? nil : set(.quiet)
        case .quiet:
            return nil
        }
    }

    private func recentlyChanged(_ now: TimeInterval) -> Bool {
        now - (lastChangeAt ?? -.infinity) < Self.quietAfter
    }

    private mutating func set(_ next: Activity) -> Activity? {
        guard next != activity else { return nil }
        activity = next
        return next
    }
}

/// The sender's video work over one log window, for the periodic `videoWork`
/// line in the Mac log. Counts and rates only: never pixels, text or audio.
struct VideoWorkWindow: Equatable {
    static let seconds: TimeInterval = 10

    /// Display frames ScreenCaptureKit delivered with pixels.
    var captured = 0
    /// Of those, frames that repeated the picture and were not encoded.
    var staticSkipped = 0
    /// Frames submitted to the hardware encoder (replays included).
    var encoded = 0
    /// Encoded video frames handed to the connection, and their bytes.
    var sent = 0
    var sentBytes = 0

    func logLine(seconds: TimeInterval, targetFPS: Int, reason: String, pace: String, heat: String,
                 videoOn: Bool, encoderKbps: Int) -> String {
        let span = max(seconds, 0.001)
        let sentFPS = Double(sent) / span
        let sentKbps = Int((Double(sentBytes) * 8 / span / 1000).rounded())
        return "videoWork: " + String(format: "%.1fs", seconds)
            + " target=\(targetFPS)fps reason=\(reason) pace=\(pace) heat=\(heat) video=\(videoOn ? "on" : "off")"
            + " captured=\(captured) static=\(staticSkipped) encoded=\(encoded) sent=\(sent)"
            + " sentFps=" + String(format: "%.1f", sentFPS)
            + " sentKbps=\(sentKbps) encoderKbps=\(encoderKbps)"
    }
}
