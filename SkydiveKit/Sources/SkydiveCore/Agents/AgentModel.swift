import Foundation

// The multi-agent model. An *agent* controls the work (Skydive, Freefall, a
// registered adapter); a *model* reasons for an agent (Freefall's decider).
// Manual desktop control is always available and is not an agent.

public struct AgentID: RawRepresentable, Codable, Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
    public var description: String { rawValue }

    public static let manual: AgentID = "manual"
    public static let skydive: AgentID = "skydive"
    public static let freefall: AgentID = "freefall"
    /// OpenDive (Gemini, cloud): registered only in the optional Mac build, after the owner turns it on there.
    public static let openDive: AgentID = "opendive"

    /// Registered ids: lowercase letters, digits, dots and dashes, 1–64 characters.
    public var isWellFormed: Bool {
        !rawValue.isEmpty && rawValue.count <= 64
            && rawValue.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-").contains($0) }
    }
}

public enum AgentKind: String, Codable, Sendable {
    /// No AI: view and control the Mac.
    case manual
    /// ChatGPT's Skydive, driven through its own on-screen panel.
    case skydive
    /// The built-in Freefall engine.
    case freefall
    /// A Mac-approved app with optional shortcut: manual interaction only.
    case appProfile
    /// A reviewed local integration (MCP tools mapped by a profile).
    case adapter
}

/// Where the reasoning happens, shown next to the agent's name.
public enum AgentLocation: Codable, Equatable, Hashable, Sendable {
    case none
    case thisMac
    /// Inside another Mac app that sends its own data where it sends it (ChatGPT).
    case macApp(String)
    case cloud(provider: String, model: String)

    public var label: String {
        switch self {
        case .none: "No AI"
        case .thisMac: "On this Mac"
        case .macApp(let app): "Through \(app)"
        case .cloud(let provider, let model): "Cloud · \(provider) · \(model)"
        }
    }
}

/// What an agent can actually do. The phone shows only these controls.
public struct AgentCapabilities: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// The Mac submits reviewed text as a task and gets a task back.
    public static let submitText = AgentCapabilities(rawValue: 1 << 0)
    /// The Mac can read the task's state.
    public static let status = AgentCapabilities(rawValue: 1 << 1)
    /// The Mac can cancel the task and confirm that it ended.
    public static let stop = AgentCapabilities(rawValue: 1 << 2)
    /// Speech is transcribed on the Mac and submitted as text.
    public static let voiceText = AgentCapabilities(rawValue: 1 << 3)
    /// Speech goes to a virtual microphone the agent listens to (Skydive).
    public static let voiceVirtualMic = AgentCapabilities(rawValue: 1 << 4)
    /// A configured keyboard shortcut opens the agent.
    public static let shortcut = AgentCapabilities(rawValue: 1 << 5)
    /// The agent asks before sensitive actions; the phone can approve or reject.
    public static let approvals = AgentCapabilities(rawValue: 1 << 6)
    /// The agent runs in its own on-screen panel; the user types, submits and stops there (Skydive's tray).
    public static let onScreenPanel = AgentCapabilities(rawValue: 1 << 7)
    /// The Mac can bring the agent's app to the front.
    public static let openApp = AgentCapabilities(rawValue: 1 << 8)
}

public enum AgentReadiness: Codable, Equatable, Hashable, Sendable {
    case ready
    /// Something the owner sets up once ("Needs model").
    case needsSetup(String)
    /// A specific fix ("Grant Accessibility to the Freefall executor").
    case needsFix(String)
    case unavailable(String)
    case checking

    public var isReady: Bool { self == .ready }

    public var label: String {
        switch self {
        case .ready: "Ready"
        case .needsSetup(let what): what
        case .needsFix(let fix): fix
        case .unavailable(let why): why
        case .checking: "Checking…"
        }
    }
}

public struct AgentDescriptor: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: AgentID
    public var label: String
    public var kind: AgentKind
    public var location: AgentLocation
    public var capabilities: AgentCapabilities
    /// "Dry run", "Live", or nil when the agent has no modes.
    public var mode: String?

    public init(id: AgentID, label: String, kind: AgentKind, location: AgentLocation,
                capabilities: AgentCapabilities, mode: String? = nil) {
        self.id = id
        self.label = label
        self.kind = kind
        self.location = location
        self.capabilities = capabilities
        self.mode = mode
    }
}

/// A sensitive action waiting for the owner's decision.
public struct AgentApproval: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var summary: String
    public var expiresAt: Date?

    public init(id: String, summary: String, expiresAt: Date? = nil) {
        self.id = id
        self.summary = summary
        self.expiresAt = expiresAt
    }
}

public enum AgentTaskState: Codable, Equatable, Hashable, Sendable {
    case submitted
    case running(String?)
    case awaitingApproval(AgentApproval)
    case completed(String?)
    case failed(String)
    case stopped
    /// The integration can't verify the state (UI-only agents, a silent service).
    case unknown(String)

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .stopped: true
        case .submitted, .running, .awaitingApproval, .unknown: false
        }
    }

    public var label: String {
        switch self {
        case .submitted: "Submitted"
        case .running(let detail): detail.map { "Working · \($0)" } ?? "Working"
        case .awaitingApproval(let approval): "Needs approval · \(approval.summary)"
        case .completed(let summary): summary.map { "Done · \($0)" } ?? "Done"
        case .failed(let why): "Failed · \(why)"
        case .stopped: "Stopped"
        case .unknown(let why): "Status unknown · \(why)"
        }
    }
}

/// What an agent's dry run said it would do. Display only: it was not run
/// on the Mac, and nothing on the phone can run it (wire version 2+).
public struct AgentPreview: Codable, Equatable, Hashable, Sendable {
    /// What the agent reported, as it reported it. Never acted on.
    public var proposal: String
    /// The local model that proposed it; nil for a scripted demo (no model).
    public var model: String?
    /// Why actions on the Mac are off, in plain words.
    public var lockedBecause: String?

    public init(proposal: String, model: String?, lockedBecause: String? = nil) {
        self.proposal = proposal
        self.model = model
        self.lockedBecause = lockedBecause
    }

    public static let heading = "Preview only: not run on your Mac"
    public var isDemo: Bool { model == nil }
    public var sourceLabel: String { model.map { "Suggested by \($0) on this Mac" } ?? "Scripted demo, not a model" }
}

/// A text-only answer from a local model, given when the planner returned
/// nothing usable. It has no tools and did nothing on the Mac (wire version 2+).
public struct AgentTextReply: Codable, Equatable, Hashable, Sendable {
    public var text: String
    public var model: String

    public init(text: String, model: String) {
        self.text = text
        self.model = model
    }

    public var heading: String { "Text reply from \(model) (local)" }
    public static let note = "Text only. Nothing was done on your Mac."
}

/// Display-only detail an agent adds to its task. Never acted on.
public struct AgentTaskExtras: Equatable, Sendable {
    public var preview: AgentPreview?
    public var reply: AgentTextReply?

    public init(preview: AgentPreview? = nil, reply: AgentTextReply? = nil) {
        self.preview = preview
        self.reply = reply
    }

    public static let none = AgentTaskExtras()
}

/// One submitted request, bound to the agent and selection it was made under.
public struct AgentTask: Codable, Equatable, Hashable, Sendable {
    public var requestID: UUID
    /// The agent's own id for the task, when it returns one.
    public var taskID: String?
    public var agentID: AgentID
    public var generation: UInt64
    public var state: AgentTaskState
    public var submittedAt: Date
    /// Optional, newer Macs only: what a dry run proposed (never run).
    public var preview: AgentPreview?
    /// Optional, newer Macs only: a text-only local reply.
    public var reply: AgentTextReply?

    public init(requestID: UUID, taskID: String?, agentID: AgentID, generation: UInt64, state: AgentTaskState, submittedAt: Date,
                preview: AgentPreview? = nil, reply: AgentTextReply? = nil) {
        self.requestID = requestID
        self.taskID = taskID
        self.agentID = agentID
        self.generation = generation
        self.state = state
        self.submittedAt = submittedAt
        self.preview = preview
        self.reply = reply
    }

    public var extras: AgentTaskExtras {
        get { AgentTaskExtras(preview: preview, reply: reply) }
        set {
            preview = newValue.preview
            reply = newValue.reply
        }
    }
}

public enum StopOutcome: Equatable, Sendable {
    /// The agent reported a terminal state after the stop.
    case confirmed
    /// The stop was sent but its effect couldn't be verified.
    case unconfirmed(String)
}

public enum AgentError: Error, Equatable, Sendable, LocalizedError {
    case notReady(String)
    case unsupported(String)
    case rejected(String)
    case transport(String)
    case timeout(String)

    public var errorDescription: String? {
        switch self {
        case .notReady(let why), .unsupported(let why), .rejected(let why), .transport(let why), .timeout(let why): why
        }
    }
}

/// One agent the Mac can hand work to. Implementations live on the Mac; the
/// phone only ever sees `AgentDescriptor`s and the allowed actions.
@MainActor
public protocol AgentAdapter: AnyObject {
    var descriptor: AgentDescriptor { get }
    func readiness() async -> AgentReadiness
    /// Selected: start whatever the agent needs (launch on selection).
    func activate() async throws
    /// Deselected: stop its listener, service and any overlay.
    func deactivate() async
    /// Submit one reviewed request. Throws if it was not accepted.
    func submit(text: String, requestID: UUID) async throws -> String?
    func status(of task: AgentTask) async -> AgentTaskState
    /// Cancel and verify. Must not claim `.confirmed` without a terminal state.
    func stop(_ task: AgentTask) async -> StopOutcome
    func respond(to approval: AgentApproval, of task: AgentTask, approve: Bool) async throws
    /// Display-only detail for the task (a dry-run preview, a text-only reply).
    func extras(of task: AgentTask) -> AgentTaskExtras
}

extension AgentAdapter {
    public func activate() async throws {}
    public func deactivate() async {}
    public func submit(text: String, requestID: UUID) async throws -> String? {
        throw AgentError.unsupported("\(descriptor.label) doesn't take tasks from the phone")
    }
    public func status(of task: AgentTask) async -> AgentTaskState { .unknown("\(descriptor.label) can't report status") }
    public func stop(_ task: AgentTask) async -> StopOutcome { .unconfirmed("Use \(descriptor.label)'s own Stop") }
    public func respond(to approval: AgentApproval, of task: AgentTask, approve: Bool) async throws {
        throw AgentError.unsupported("\(descriptor.label) has no approvals")
    }
    public func extras(of task: AgentTask) -> AgentTaskExtras { .none }
}

// MARK: Built-in adapters with no Mac services

/// View and control the Mac with no AI. Always ready.
@MainActor
public final class ManualDesktopAgent: AgentAdapter {
    public let descriptor = AgentDescriptor(id: .manual, label: "Manual desktop", kind: .manual, location: .none, capabilities: [])
    public init() {}
    public func readiness() async -> AgentReadiness { .ready }
}

/// Skydive keeps its existing behavior: the phone's tray types into Skydive's
/// own panel (insert once, submit separately, Stop on screen), and speech goes
/// to the virtual microphone. The Mac can't see Skydive's state, so status is
/// unknown and readiness is what the owner confirmed in the interaction test.
@MainActor
public final class SkydiveAgent: AgentAdapter {
    public var descriptor: AgentDescriptor {
        AgentDescriptor(id: .skydive, label: "Skydive", kind: .skydive, location: .macApp("ChatGPT"),
                        capabilities: [.onScreenPanel, .shortcut, .voiceVirtualMic])
    }
    private let appInstalled: () -> Bool
    private let ownerConfirmed: () -> Bool

    /// `ownerConfirmed`: the owner ticked that Skydive's panel, typing, submission and Stop work here.
    public init(appInstalled: @escaping () -> Bool, ownerConfirmed: @escaping () -> Bool) {
        self.appInstalled = appInstalled
        self.ownerConfirmed = ownerConfirmed
    }

    public func readiness() async -> AgentReadiness {
        guard appInstalled() else { return .unavailable("ChatGPT isn't installed on this Mac") }
        guard ownerConfirmed() else { return .needsSetup("Open Skydive and confirm its panel works") }
        return .ready
    }

    public func status(of task: AgentTask) async -> AgentTaskState { .unknown("Skydive's state is only visible on screen") }
}
