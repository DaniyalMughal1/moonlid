import Foundation

/// Recovery timing for real-device tests (Wi-Fi to 5G, launching away, a drop
/// during Talk): after a connected session is lost on its own, how long until
/// the picture and input are back, and over which route. Log lines only,
/// nothing on the wire and nothing kept:
///
///     recoveryTiming: picture back 2140 ms after the loss (2930 ms after the last frame), session at 1530 ms, via Relay, was Wi-Fi
///     recoveryTiming: input back 2390 ms after the loss via Relay
///
/// "After the last frame" is what the person saw freeze; "after the loss" is
/// from when the loss was detected. A Disconnect here, the Mac closing the
/// session or an incompatible peer ends the run with no line. The clock is
/// monotonic and includes sleep, so time with the app away counts.
struct RecoveryTimelineCore: Equatable {
    struct Run: Equatable {
        var lostAtMs: Int64
        var lastFrameAtMs: Int64?
        var wasRoute: String?
        var sessionAtMs: Int64?
        var pictureLogged = false
        var inputLogged = false
    }

    /// Input granted later than this after the session is someone allowing
    /// it, not recovery: the run ends without an input line.
    static let inputWindowMs: Int64 = 60_000

    private(set) var run: Run?
    private(set) var lastFrameMs: Int64?
    private(set) var route: String?

    /// A connected session was lost and will be recovered automatically.
    mutating func lost(nowMs: Int64) -> String? {
        // Lost again before the picture came back: the person has been
        // without a picture since the first loss, so that run continues.
        if var current = run, !current.pictureLogged {
            current.sessionAtMs = nil
            run = current
            return nil
        }
        run = Run(lostAtMs: nowMs, lastFrameAtMs: lastFrameMs, wasRoute: route)
        return nil
    }

    /// Disconnect here, the Mac closed the session, or nothing will recover it.
    mutating func cancel() -> String? {
        run = nil
        return nil
    }

    mutating func session(nowMs: Int64) -> String? {
        guard var current = run, current.sessionAtMs == nil else { return nil }
        current.sessionAtMs = nowMs
        run = current
        return nil
    }

    mutating func route(_ label: String) -> String? {
        route = label
        return nil
    }

    mutating func frame(nowMs: Int64) -> String? {
        lastFrameMs = nowMs
        guard var current = run, let sessionAt = current.sessionAtMs, !current.pictureLogged else { return nil }
        current.pictureLogged = true
        run = current.inputLogged ? nil : current
        var line = "picture back \(nowMs - current.lostAtMs) ms after the loss"
        if let lastFrame = current.lastFrameAtMs { line += " (\(nowMs - lastFrame) ms after the last frame)" }
        line += ", session at \(sessionAt - current.lostAtMs) ms, via \(route ?? "unknown"), was \(current.wasRoute ?? "unknown")"
        return line
    }

    mutating func input(allowed: Bool, nowMs: Int64) -> String? {
        guard allowed, var current = run, let sessionAt = current.sessionAtMs, !current.inputLogged else { return nil }
        guard nowMs - sessionAt <= Self.inputWindowMs else {
            run = nil
            return nil
        }
        current.inputLogged = true
        run = current.pictureLogged ? nil : current
        return "input back \(nowMs - current.lostAtMs) ms after the loss via \(route ?? "unknown")"
    }
}

/// The receiver's one timeline. Called from the pipeline (loss, session),
/// the transport classification (route), the decoder (each decoded frame)
/// and the control channel (input grant); a lock keeps them in order.
final class RecoveryTimeline: @unchecked Sendable {
    static let shared = RecoveryTimeline()

    private let lock = NSLock()
    private var core = RecoveryTimelineCore()

    static func nowMs() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000) }

    func lost() { update { $0.lost(nowMs: Self.nowMs()) } }
    func cancel() { update { $0.cancel() } }
    func session() { update { $0.session(nowMs: Self.nowMs()) } }
    func route(_ label: String) { update { $0.route(label) } }
    func frame() { update { $0.frame(nowMs: Self.nowMs()) } }
    func input(allowed: Bool) { update { $0.input(allowed: allowed, nowMs: Self.nowMs()) } }

    private func update(_ body: (inout RecoveryTimelineCore) -> String?) {
        lock.lock()
        let line = body(&core)
        lock.unlock()
        if let line { Log.info("recoveryTiming: \(line)") }
    }
}
