import Foundation

/// What the Mac checks again at dispatch for one phone's press, as plain
/// facts: the session's negotiated features, the lock, the virtual microphone
/// and its check, this phone's voice grant, and for keys Control and
/// Accessibility. The host fills them in; `TalkPrecondition` decides.
public struct TalkPreconditionFacts: Equatable, Sendable {
    /// Both sides negotiated `.micStream` and `.focusedTalk` on this session.
    public var negotiated: Bool
    public var macLocked: Bool
    public var loopbackPresent: Bool
    public var loopbackProven: Bool
    /// "Allow live speech" for this phone on the Mac.
    public var liveSpeechAllowed: Bool
    /// This phone's Control is on.
    public var controlAllowed: Bool
    public var accessibilityTrusted: Bool

    public init(negotiated: Bool, macLocked: Bool, loopbackPresent: Bool, loopbackProven: Bool,
                liveSpeechAllowed: Bool, controlAllowed: Bool, accessibilityTrusted: Bool) {
        self.negotiated = negotiated
        self.macLocked = macLocked
        self.loopbackPresent = loopbackPresent
        self.loopbackProven = loopbackProven
        self.liveSpeechAllowed = liveSpeechAllowed
        self.controlAllowed = controlAllowed
        self.accessibilityTrusted = accessibilityTrusted
    }
}

/// The coordinator's precondition: the first missing step, or nil when the
/// press may go ahead. nil means ready and must stay nil all the way to the
/// coordinator: a hook that turns it into a failure blocks every press.
public enum TalkPrecondition {
    /// `facts` nil: the Mac no longer has this phone's session.
    public static func firstMissing(_ facts: TalkPreconditionFacts?, needsKeys: Bool) -> TalkSetupStep? {
        guard let facts else { return .reconnect }
        // "Update" is only ever suggested when the session really lacks Talk.
        if !facts.negotiated { return .unsupported }
        if facts.macLocked { return .unlockMac }
        if !facts.loopbackPresent { return .loopbackMissing }
        if !facts.loopbackProven { return .proveLoopback }
        if !facts.liveSpeechAllowed { return .allowMicOnMac }
        if needsKeys {
            if !facts.controlAllowed { return .allowControl }
            if !facts.accessibilityTrusted { return .grantAccessibility }
        }
        return nil
    }

    /// The hook for a host held weakly. The host's facts pass through
    /// `firstMissing` unchanged, so a ready phone gets nil and a real gap keeps
    /// its own step. A host that's gone fails safe (`.reconnect`): nothing is
    /// pressed and nothing suggests an update.
    public static func hook<Host: AnyObject>(_ host: Host,
                                             facts: @escaping (Host, _ peerID: String) -> TalkPreconditionFacts?)
        -> (_ peerID: String, _ needsKeys: Bool) -> TalkSetupStep? {
        { [weak host] peerID, needsKeys in
            guard let host else { return .reconnect }
            return firstMissing(facts(host, peerID), needsKeys: needsKeys)
        }
    }
}
