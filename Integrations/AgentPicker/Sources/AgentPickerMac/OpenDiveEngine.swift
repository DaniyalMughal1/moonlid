// Moonlid · OpenDive adapter (GPL-3.0, see LICENSE at the repository root).
//
// The small boundary between Moonlid's OpenDive adapter and whatever runs
// the work: the deterministic fake here, or the DiveKit bridge in
// ../../Bridge. The adapter owns ids, approvals, stop and invalidation; an
// engine only starts one reviewed task, reports what happens and stops.

#if os(macOS)
import Foundation
import SkydiveCore

/// Where OpenDive may act: the app and display the user started from. The
/// host fills it from what it knows at Send time (focused app, the display
/// the phone is viewing, including an Extend display).
public struct OpenDiveTarget: Equatable, Sendable {
    public var bundleID: String
    public var pid: Int32
    public var displayID: UInt32
    /// The display is Moonlid's Extend display (a virtual display streamed to the phone).
    public var isExtendDisplay: Bool

    public init(bundleID: String, pid: Int32, displayID: UInt32, isExtendDisplay: Bool = false) {
        self.bundleID = bundleID
        self.pid = pid
        self.displayID = displayID
        self.isExtendDisplay = isExtendDisplay
    }
}

/// What an engine reports for a run. Captions and command lines are not
/// part of it: they stay inside the engine.
public enum OpenDivePhase: Equatable, Sendable {
    /// Focus returned to the target and it was validated; the provider session is opening.
    case connecting
    case thinking
    /// Executing desktop commands on the Mac.
    case acting
    case finished(String)
    /// `outcomeUnknown`: an approved action may already have happened.
    case failed(String, outcomeUnknown: Bool)
}

/// The engine waits for the owner before one action.
public struct OpenDiveApprovalRequest: Equatable, Sendable {
    /// App, action and reason as the engine checked them locally.
    public var summary: String
    /// How long the engine will wait; the adapter may shorten it, never lengthen it.
    public var timeout: Duration

    public init(summary: String, timeout: Duration) {
        self.summary = summary
        self.timeout = timeout
    }
}

public enum OpenDiveEngineStop: Equatable, Sendable {
    /// The engine verified that nothing is running or pending.
    case ended
    /// The stop was sent but its effect couldn't be verified.
    case uncertain(String)
}

/// Callbacks the adapter installs. Every call carries the run it belongs to.
public struct OpenDiveEngineHandlers {
    public var phase: @MainActor (UInt64, OpenDivePhase) -> Void
    /// Resolved exactly once with the owner's answer; false on timeout, stop or invalidation.
    public var approval: @MainActor (UInt64, OpenDiveApprovalRequest) async -> Bool

    public init(phase: @escaping @MainActor (UInt64, OpenDivePhase) -> Void = { _, _ in },
                approval: @escaping @MainActor (UInt64, OpenDiveApprovalRequest) async -> Bool = { _, _ in false }) {
        self.phase = phase
        self.approval = approval
    }
}

@MainActor
public protocol OpenDiveEngine: AnyObject {
    /// The provider model, shown as "Cloud · Google · <model>".
    var model: String { get }
    var handlers: OpenDiveEngineHandlers { get set }
    /// Local checks only, no network: permissions, logging, unsupported scope.
    func blockers() -> [String]
    /// Starts one reviewed task. Nothing may reach the provider before this call.
    func start(task: String, run: UInt64, target: OpenDiveTarget) throws
    /// Cancels the run and reports whether it verifiably ended.
    func stop(run: UInt64) async -> OpenDiveEngineStop
    /// Releases the provider session, monitors and held input. Idempotent.
    func shutDown()
}

// MARK: Credentials

/// The Gemini key, wrapped so it never prints. Read only by the engine's
/// transport factory after an explicit Send.
public struct OpenDiveCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let secret: String

    public init?(_ secret: String) {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        self.secret = trimmed
    }

    /// The only way to read it: for the transport factory, nothing else.
    public func withSecret<T>(_ body: (String) throws -> T) rethrows -> T { try body(secret) }

    public var description: String { "OpenDiveCredential(redacted)" }
    public var debugDescription: String { description }
    /// `dump`, debuggers' summaries and reflection see no stored value either.
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// The explicit Mac-local key source the owner set up after opting in. There
/// is no fallback: no environment variable, no .env search, no other app's key.
@MainActor
public protocol OpenDiveCredentialSource: AnyObject {
    /// Presence only. Never reads or returns the key.
    var hasCredential: Bool { get }
    func credential() -> OpenDiveCredential?
}

/// Demo and tests only.
@MainActor
public final class InMemoryCredentialSource: OpenDiveCredentialSource {
    private var stored: OpenDiveCredential?
    public private(set) var reads = 0

    public init(_ credential: OpenDiveCredential? = nil) { stored = credential }

    public var hasCredential: Bool { stored != nil }

    public func credential() -> OpenDiveCredential? {
        reads += 1
        return stored
    }

    public func set(_ credential: OpenDiveCredential?) { stored = credential }
}

// MARK: Settings

/// The owner's OpenDive choices, stored on the Mac.
public struct OpenDiveSettings: Codable, Equatable, Sendable {
    public enum ShareScope: String, Codable, Sendable {
        /// Only the app and the display the task started from (the default).
        case startingAppAndDisplay
        /// The starting display, any app on it.
        case startingDisplay
    }

    /// The owner turned OpenDive on, at the Mac.
    public var enabled = false
    public var consent: OpenDiveConsent?
    public var shareScope: ShareScope = .startingAppAndDisplay
    /// Talk through Moonlid's on-Mac transcription and the review step. Off
    /// until the Talk owner wires that route; OpenDive's own microphone is never used.
    public var offersTalk = false

    public init() {}
}

/// What the owner agreed to before the first task.
public struct OpenDiveConsent: Codable, Equatable, Sendable {
    public var model: String
    public var scope: OpenDiveSettings.ShareScope
    public var acceptedAt: Date

    public init(model: String, scope: OpenDiveSettings.ShareScope, acceptedAt: Date) {
        self.model = model
        self.scope = scope
        self.acceptedAt = acceptedAt
    }

    /// Consent is for one model and one scope. Anything wider needs a new agreement.
    public func covers(model: String, scope: OpenDiveSettings.ShareScope) -> Bool {
        guard model == self.model else { return false }
        switch (self.scope, scope) {
        case (.startingDisplay, _): return true
        case (.startingAppAndDisplay, .startingAppAndDisplay): return true
        case (.startingAppAndDisplay, .startingDisplay): return false
        }
    }
}
#endif
