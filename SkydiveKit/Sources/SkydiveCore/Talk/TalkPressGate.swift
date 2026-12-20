import Foundation

/// One Talk press, from whichever surface started it (the stream's thumb
/// button or the tray). Touch-down gets a token at once, before the
/// microphone permission answer: a release that arrives first cancels the
/// press instead of being lost (the press would otherwise start after the
/// finger lifted and stay live). An older press's late release never ends a
/// newer one, and each press ends once.
public struct TalkPressGate: Sendable {
    public struct Token: Hashable, Sendable {
        public let id: UInt64
    }

    public enum Phase: Equatable, Sendable {
        case idle
        /// Waiting for permission and the audio session.
        case pending(Token, TalkMode)
        case live(Token, TalkMode)
    }

    public enum Release: Equatable, Sendable {
        /// Lifted before capture started: nothing starts, nothing to stop.
        case cancelledBeforeStart
        /// Stop the live press (end of stream, then the stop control).
        case stopLive
        /// Not this press (already ended, or an older one).
        case ignore
    }

    public private(set) var phase: Phase = .idle
    private var counter: UInt64 = 0

    public init() {}

    /// Touch-down or the hands-free toggle. nil while another press is pending or live.
    public mutating func begin(_ mode: TalkMode) -> Token? {
        guard case .idle = phase else { return nil }
        counter &+= 1
        let token = Token(id: counter)
        phase = .pending(token, mode)
        return token
    }

    /// Whether this press may still start (permission came back, the finger is still down).
    public func mayStart(_ token: Token) -> Bool {
        if case .pending(let pending, _) = phase { return pending == token }
        return false
    }

    /// Capture is running for this press.
    @discardableResult
    public mutating func started(_ token: Token) -> Bool {
        guard case .pending(let pending, let mode) = phase, pending == token else { return false }
        phase = .live(token, mode)
        return true
    }

    /// Permission denied, or the start failed: the press is over.
    public mutating func failed(_ token: Token) {
        switch phase {
        case .pending(let t, _), .live(let t, _): if t == token { phase = .idle }
        case .idle: break
        }
    }

    /// The finger lifted (hold-to-talk).
    public mutating func release(_ token: Token) -> Release {
        switch phase {
        case .pending(let t, _) where t == token:
            phase = .idle
            return .cancelledBeforeStart
        case .live(let t, _) where t == token:
            phase = .idle
            return .stopLive
        default:
            return .ignore
        }
    }

    /// Any other end (mute, route loss, the Mac, disconnect): whatever press there is ends.
    public mutating func endAny() -> Release {
        defer { phase = .idle }
        switch phase {
        case .idle: return .ignore
        case .pending: return .cancelledBeforeStart
        case .live: return .stopLive
        }
    }

    public var token: Token? {
        switch phase {
        case .idle: nil
        case .pending(let t, _), .live(let t, _): t
        }
    }
}
