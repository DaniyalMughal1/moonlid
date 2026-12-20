import Foundation

/// One session of one source, by the source's own ID. Never leaves the Mac:
/// phones see only the tracker's opaque routing ID.
public struct SessionKey: Hashable, Sendable, Codable, CustomStringConvertible {
    public var source: AlertSource
    public var id: String
    public init(_ source: AlertSource, _ id: String) {
        self.source = source
        self.id = id
    }
    /// Short, for logs.
    public var description: String { "\(source.rawValue):\(id.prefix(8))" }
    /// Whole, for the Mac's list of followed sessions.
    public var storageKey: String { "\(source.rawValue):\(id)" }
}

/// A source adapter's normalized event.
public struct AgentSignal: Equatable, Sendable {
    /// What produced a wait, so two reports of one wait merge and a second,
    /// distinct request of the same kind opens a new one.
    public enum Origin: String, Sendable {
        /// Claude/Codex `PermissionRequest`: one per prompt.
        case permissionHook
        /// `PreToolUse` of a tool that waits for the owner (AskUserQuestion, ExitPlanMode).
        case toolHook
        /// An MCP elicitation.
        case elicitation
        /// A delayed notification that turned out to be the only report of a wait.
        case notification
        /// The agent's own status, read by polling.
        case poll
    }

    public enum Event: Equatable, Sendable {
        /// A main turn began (a prompt, or a background agent reporting back).
        case turnStarted
        /// Positive evidence the agent waits for the owner.
        case waitBegan(AlertKind, Origin)
        /// A delayed report that may repeat an open wait (Claude's `permission_prompt`
        /// Notification fires about 6 s after the prompt) or be the only signal (a sandbox request).
        case waitHint(AlertKind)
        /// Positive evidence a wait ended (an elicitation result; Codex's next tool output).
        case waitResolved
        /// The main agent stopped: a candidate end of the main turn, confirmed separately.
        case turnStopped
        case turnFailed
        case turnInterrupted(byUser: Bool)
        /// A subagent finished: never an alert.
        case subagentStopped
        case sessionStarted
        case sessionEnded
    }

    public var session: SessionKey
    public var turn: String?
    public var event: Event
    public var at: Date
    public var hostApp: String?

    public init(session: SessionKey, turn: String? = nil, event: Event, at: Date, hostApp: String? = nil) {
        self.session = session
        self.turn = turn
        self.event = event
        self.at = at
        self.hostApp = hostApp
    }

    /// Maps a hook helper payload. nil: nothing to track (progress, idle notices, unknown events).
    public static func from(_ payload: AgentHookPayload) -> AgentSignal? {
        guard payload.isWellFormed else { return nil }
        let source: AlertSource = payload.source == "codex" ? .codex : .claudeCode
        let key = SessionKey(source, payload.session)
        let at = Date(timeIntervalSince1970: payload.at)
        func make(_ event: Event) -> AgentSignal {
            AgentSignal(session: key, turn: payload.turn, event: event, at: at, hostApp: payload.hostApp)
        }
        let toolKind: AlertKind? = switch payload.toolClass {
        case "question": .question
        case "plan": .plan
        default: nil
        }
        switch payload.event {
        case "UserPromptSubmit":
            return payload.subagent ? nil : make(.turnStarted)
        case "PermissionRequest":
            return make(.waitBegan(toolKind ?? .permission, .permissionHook))
        case "PreToolUse":
            guard let toolKind else { return nil }
            return make(.waitBegan(toolKind, .toolHook))
        case "PostToolUse", "PostToolUseFailure":
            // Claude: only the waiting tools end a wait this way. A parallel tool's
            // output proves nothing about a permission prompt (status checks do).
            // Codex runs one tool at a time and has no status to check.
            if source == .codex { return payload.subagent ? nil : make(.waitResolved) }
            return toolKind == nil ? nil : make(.waitResolved)
        case "Notification":
            switch payload.notification {
            case "permission_prompt": return make(.waitHint(.permission))
            case "elicitation_dialog", "elicitation_url_dialog": return make(.waitHint(.question))
            case "agent_needs_input": return make(.waitHint(.input))
            case "elicitation_complete", "elicitation_response": return make(.waitResolved)
            // idle_prompt and agent_completed never establish success or a wait.
            default: return nil
            }
        case "Elicitation":
            return make(.waitBegan(.question, .elicitation))
        case "ElicitationResult":
            return make(.waitResolved)
        case "Stop":
            return make(payload.subagent ? .subagentStopped : .turnStopped)
        case "SubagentStop":
            return make(.subagentStopped)
        case "StopFailure":
            return payload.subagent ? nil : make(.turnFailed)
        case "Interrupt":
            let byUser = payload.interruptSource == "user" || payload.interruptReason == "permission_denied"
                || (source == .codex && payload.interruptSource == nil)
            return make(.turnInterrupted(byUser: byUser))
        case "SessionStart":
            return make(.sessionStarted)
        case "SessionEnd":
            return make(.sessionEnded)
        default:
            return nil
        }
    }
}

// MARK: Observed status (polling)

/// What a source's own status listing says about one session.
public enum ObservedActivity: Equatable, Sendable {
    case busy
    case waiting(AlertKind)
    case idle
    case failed
    case stopped
    /// Listed, but nothing reliable (a background session blocked without a live process).
    case unknown
}

public struct ObservedSession: Equatable, Sendable {
    public var id: String
    public var activity: ObservedActivity
    /// The source's own session name (for the Mac's session picker only).
    public var name: String?
    public var background: Bool
    public init(id: String, activity: ObservedActivity, name: String? = nil, background: Bool = false) {
        self.id = id
        self.activity = activity
        self.name = name
        self.background = background
    }
}

/// One complete listing of a source's sessions, taken at `at`.
public struct SourceSnapshot: Equatable, Sendable {
    public var source: AlertSource
    public var at: Date
    public var sessions: [ObservedSession]
    public init(source: AlertSource, at: Date, sessions: [ObservedSession]) {
        self.source = source
        self.at = at
        self.sessions = sessions
    }

    public func activity(of id: String) -> ObservedActivity? { sessions.first { $0.id == id }?.activity }
}

/// `claude agents --json [--all]`: a JSON array of sessions. Only the state
/// fields are decoded (`cwd` and everything else are skipped).
public enum ClaudeAgentsListing {
    private struct Row: Decodable {
        var sessionId: String?
        var id: String?
        var kind: String?
        var status: String?
        var waitingFor: String?
        var state: String?
        var name: String?
        var pid: Int?
    }

    public static let maxBytes = 1 << 20

    public static func parse(_ data: Data, at: Date) -> SourceSnapshot? {
        guard data.count <= maxBytes, let rows = try? JSONDecoder().decode([Row].self, from: data) else { return nil }
        var sessions: [ObservedSession] = []
        for row in rows {
            guard let id = row.sessionId ?? row.id, AgentHookPayload.identifier(id) != nil else { continue }
            let background = row.kind == "background"
            sessions.append(ObservedSession(id: id, activity: activity(row), name: row.name.map { String($0.prefix(60)) },
                                            background: background))
        }
        return SourceSnapshot(source: .claudeCode, at: at, sessions: sessions)
    }

    private static func activity(_ row: Row) -> ObservedActivity {
        switch row.status {
        case "busy": return .busy
        case "idle": return .idle
        case "waiting": return .waiting(waitKind(row.waitingFor))
        default: break
        }
        // No live process: a background session's last state.
        switch row.state {
        case "working": return .busy
        case "done": return .idle
        case "failed": return .failed
        case "stopped": return .stopped
        // "blocked" also covers an expired login and a first prompt not yet sent.
        default: return .unknown
        }
    }

    /// `waitingFor`: "permission prompt", "input needed", "sandbox request", "worker request", "dialog open".
    static func waitKind(_ waitingFor: String?) -> AlertKind {
        switch waitingFor {
        case "permission prompt", "sandbox request", "worker request": .permission
        case "input needed": .question
        default: .input
        }
    }
}

// MARK: Codex app-server (sessions Moonlid hosts itself)

/// Maps Codex app-server JSON-RPC traffic for a thread Moonlid itself started.
/// It can't see desktop chats it didn't start. Approvals and user-input
/// requests open waits; `serverRequest/resolved` closes them; `turn/completed`
/// ends the turn by its final status.
public enum CodexAppServerEvents {
    public static func signal(method: String, params: [String: Any], at: Date) -> AgentSignal? {
        guard let thread = (params["threadId"] as? String).flatMap({ AgentHookPayload.identifier($0) }) else { return nil }
        let key = SessionKey(.codex, thread)
        let turn = (params["turnId"] as? String) ?? ((params["turn"] as? [String: Any])?["id"] as? String)
        switch method {
        case "turn/started":
            return AgentSignal(session: key, turn: turn, event: .turnStarted, at: at)
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval",
             "item/permissions/requestApproval":
            return AgentSignal(session: key, turn: turn, event: .waitBegan(.permission, .permissionHook), at: at)
        case "item/tool/requestUserInput", "tool/requestUserInput", "mcpServer/elicitation/request":
            return AgentSignal(session: key, turn: turn, event: .waitBegan(.question, .elicitation), at: at)
        case "serverRequest/resolved":
            return AgentSignal(session: key, turn: turn, event: .waitResolved, at: at)
        case "turn/completed":
            let status = ((params["turn"] as? [String: Any])?["status"] as? String) ?? (params["status"] as? String)
            switch status {
            case "completed": return AgentSignal(session: key, turn: turn, event: .turnStopped, at: at)
            case "interrupted": return AgentSignal(session: key, turn: turn, event: .turnInterrupted(byUser: true), at: at)
            case "failed": return AgentSignal(session: key, turn: turn, event: .turnFailed, at: at)
            default: return nil
            }
        default:
            return nil
        }
    }
}
