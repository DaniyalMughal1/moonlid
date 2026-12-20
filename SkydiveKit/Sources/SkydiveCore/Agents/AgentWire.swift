import Foundation

/// What the phone may do right now. The Mac is authoritative; the phone
/// renders only these.
public enum AgentAction: String, Codable, Hashable, Sendable, CaseIterable {
    case select
    case submitText
    case stop
    case confirmStopped
    case approve
    case voice
    case shortcut
    /// Skydive's tray: insert into its panel, submit separately, Stop on screen.
    case panel
    case openApp
    case refresh
}

public struct AgentChoice: Codable, Equatable, Hashable, Sendable {
    public var descriptor: AgentDescriptor
    public var readiness: AgentReadiness

    public init(descriptor: AgentDescriptor, readiness: AgentReadiness) {
        self.descriptor = descriptor
        self.readiness = readiness
    }
}

/// Mac → phone (agent-aware phones only), on every change.
public struct AgentStateMessage: Codable, Equatable, Sendable {
    public var generation: UInt64
    public var selected: AgentID
    public var choices: [AgentChoice]
    public var phase: String
    public var stopUnconfirmed: Bool
    public var task: AgentTask?
    public var allowed: [AgentAction]
    /// Offered after a failure. Choosing one is a fresh selection; nothing is transferred.
    public var fallbacks: [AgentID]
    public var micRoute: String
    /// The message's version. Absent (nil) from Macs that predate it (version 1).
    /// Version 2 adds the task's optional `preview` and `reply`. Every addition
    /// is optional, so either side ignores what it doesn't know.
    public var version: Int?

    /// The version this build writes.
    public static let currentVersion = 2

    public init(generation: UInt64, selected: AgentID, choices: [AgentChoice], phase: String, stopUnconfirmed: Bool,
                task: AgentTask?, allowed: [AgentAction], fallbacks: [AgentID], micRoute: String,
                version: Int? = AgentStateMessage.currentVersion) {
        self.version = version
        self.generation = generation
        self.selected = selected
        self.choices = choices
        self.phase = phase
        self.stopUnconfirmed = stopUnconfirmed
        self.task = task
        self.allowed = allowed
        self.fallbacks = fallbacks
        self.micRoute = micRoute
    }

    public var selectedChoice: AgentChoice? { choices.first { $0.descriptor.id == selected } }
    public func allows(_ action: AgentAction) -> Bool { allowed.contains(action) }
}

/// Phone → Mac. Each carries the generation the phone saw and its own request id.
/// The phone never sends commands, paths, scripts or model endpoints: only ids.
public enum AgentCommand: Codable, Equatable, Sendable {
    case select(agent: AgentID, seenGeneration: UInt64, requestID: UUID)
    case submit(agent: AgentID, text: String, generation: UInt64, requestID: UUID)
    case stop(agent: AgentID, taskID: String?, generation: UInt64, requestID: UUID)
    case confirmStopped(generation: UInt64, requestID: UUID)
    case approval(approvalID: String, approve: Bool, generation: UInt64, requestID: UUID)
    /// Bring the selected app-profile agent's app forward.
    case openApp(agent: AgentID, generation: UInt64, requestID: UUID)
    case refresh

    public var requestID: UUID? {
        switch self {
        case .select(_, _, let id), .submit(_, _, _, let id), .stop(_, _, _, let id), .confirmStopped(_, let id),
             .approval(_, _, _, let id), .openApp(_, _, let id): id
        case .refresh: nil
        }
    }
}

// MARK: Microphone routing

public enum MicRoute: Equatable, Sendable {
    /// Decoded audio plays into the virtual microphone (Skydive listens there).
    case virtualMic
    /// Decoded audio is transcribed on this Mac and submitted as text.
    case localTranscription
    /// One-hold Talk into the Mac's focused app: the Mac sends that app's own
    /// shortcut (set up on the Mac) and plays the audio into the virtual mic.
    case focusedApp
    case refused(String)

    public var label: String {
        switch self {
        case .virtualMic: "Virtual microphone"
        case .localTranscription: "Transcribed on this Mac"
        case .focusedApp: "Focused app"
        case .refused(let why): why
        }
    }
}

public enum MicRoutePolicy {
    /// Where a phone's microphone audio may go. A phone that predates agent
    /// selection keeps the old virtual-microphone path, but only while Skydive
    /// or Manual is selected: it must never unknowingly talk to another agent.
    public static func route(selected: AgentDescriptor, peerKnowsAgents: Bool, suspended: Bool,
                             focusedTalk: Bool = false) -> MicRoute {
        if suspended { return .refused("Microphone paused while the Mac is locked or control is lost") }
        // Focused-app Talk is its own negotiated route: it works with Manual
        // Desktop (no agent capabilities) and with Skydive, without pretending
        // the focused app is Skydive and without changing the selected agent.
        // Freefall and other agents keep their own routes.
        if focusedTalk {
            switch selected.kind {
            case .manual, .skydive: return .focusedApp
            case .freefall: break
            case .adapter, .appProfile:
                // An agent that takes no speech (an app you only open, or one
                // whose voice route isn't set up) leaves Talk into the focused
                // app working, so Claude's or another app's dictation stays usable.
                if !selected.capabilities.contains(.voiceText), !selected.capabilities.contains(.voiceVirtualMic) {
                    return .focusedApp
                }
            }
        }
        guard peerKnowsAgents else {
            switch selected.kind {
            case .skydive, .manual: return .virtualMic
            case .freefall, .adapter, .appProfile:
                return .refused("Update the iPhone app to talk to \(selected.label)")
            }
        }
        if selected.capabilities.contains(.voiceVirtualMic) { return .virtualMic }
        if selected.capabilities.contains(.voiceText) { return .localTranscription }
        return .refused("\(selected.label) doesn't take speech")
    }
}
