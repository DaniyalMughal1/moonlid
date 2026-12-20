import Foundation

// The hook helper's message to the Mac app. This file is compiled into both
// SkydiveCore and the helper tool (`MacAgentHook`), so it depends on
// Foundation only and on nothing else in this module.
//
// The helper reads the hook's stdin once, keeps only the fields below and
// forgets the rest: never a prompt, a path, a command, tool input or output,
// a transcript path or a message. It prints nothing, exits 0 and decides
// nothing, so the agent behaves exactly as if no hook were installed.

/// One hook invocation, reduced to routing metadata.
public struct AgentHookPayload: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    /// Upper bounds the Mac also enforces on what it accepts.
    public static let maxIDLength = 128
    public static let maxLineBytes = 4096

    public var v: Int
    /// "claude" or "codex".
    public var source: String
    /// The hook event name, from a fixed allowlist.
    public var event: String
    /// The agent's own session ID (stays on this Mac).
    public var session: String
    /// The turn: Claude's `prompt_id`, Codex's `turn_id`.
    public var turn: String?
    /// For tool events: "question" (AskUserQuestion), "plan" (ExitPlanMode) or "other".
    public var toolClass: String?
    /// For Claude's Notification event: its `notification_type`, from a fixed allowlist.
    public var notification: String?
    /// A subagent's event (Claude `agent_id` present).
    public var subagent: Bool
    /// For Interrupt: who interrupted ("user", "session", "system") and why
    /// ("stop", "permission_denied", "rewind", "other").
    public var interruptSource: String?
    public var interruptReason: String?
    /// When the hook ran (seconds since 1970, the helper's clock).
    public var at: Double
    /// The app that launched the agent's process (`__CFBundleIdentifier`), when it looks like a bundle ID.
    public var hostApp: String?

    public init(source: String, event: String, session: String, turn: String? = nil, toolClass: String? = nil,
                notification: String? = nil, subagent: Bool = false, interruptSource: String? = nil,
                interruptReason: String? = nil, at: Double, hostApp: String? = nil) {
        self.v = Self.currentVersion
        self.source = source
        self.event = event
        self.session = session
        self.turn = turn
        self.toolClass = toolClass
        self.notification = notification
        self.subagent = subagent
        self.interruptSource = interruptSource
        self.interruptReason = interruptReason
        self.at = at
        self.hostApp = hostApp
    }

    public static let sources: Set<String> = ["claude", "codex"]

    /// Events the helper forwards. Anything else is dropped in the helper.
    public static let events: [String: Set<String>] = [
        "claude": ["UserPromptSubmit", "PermissionRequest", "PreToolUse", "PostToolUse", "PostToolUseFailure",
                   "Notification", "Elicitation", "ElicitationResult", "Stop", "StopFailure", "SubagentStop",
                   "Interrupt", "SessionStart", "SessionEnd"],
        "codex": ["UserPromptSubmit", "PermissionRequest", "PreToolUse", "PostToolUse", "Stop", "SubagentStop",
                  "Interrupt", "SessionStart", "SessionEnd"],
    ]

    public static let notificationTypes: Set<String> = [
        "permission_prompt", "idle_prompt", "elicitation_dialog", "elicitation_url_dialog", "elicitation_complete",
        "elicitation_response", "agent_needs_input", "agent_completed",
    ]
    static let interruptSources: Set<String> = ["user", "session", "system"]
    static let interruptReasons: Set<String> = ["stop", "permission_denied", "rewind", "other"]

    /// Builds the payload from a hook's stdin JSON. Returns nil for anything
    /// malformed, oversized or not on the allowlists.
    public static func extract(source: String, stdin: Data, environment: [String: String], now: Date) -> AgentHookPayload? {
        guard sources.contains(source),
              let object = try? JSONSerialization.jsonObject(with: stdin) as? [String: Any],
              let event = object["hook_event_name"] as? String, events[source]?.contains(event) == true,
              let session = identifier(object["session_id"]) else { return nil }
        let turn = identifier(object[source == "codex" ? "turn_id" : "prompt_id"])
        var toolClass: String?
        if let tool = object["tool_name"] as? String {
            switch tool {
            case "AskUserQuestion", "request_user_input": toolClass = "question"
            case "ExitPlanMode": toolClass = "plan"
            default: toolClass = "other"
            }
        }
        var notification: String?
        if event == "Notification" {
            guard let type = object["notification_type"] as? String, notificationTypes.contains(type) else { return nil }
            notification = type
        }
        var interruptSource: String?, interruptReason: String?
        if event == "Interrupt" {
            interruptSource = (object["source"] as? String).flatMap { interruptSources.contains($0) ? $0 : nil }
            interruptReason = (object["reason"] as? String).flatMap { interruptReasons.contains($0) ? $0 : nil }
        }
        let subagent = object["agent_id"] is String
        return AgentHookPayload(source: source, event: event, session: session, turn: turn, toolClass: toolClass,
                                notification: notification, subagent: subagent, interruptSource: interruptSource,
                                interruptReason: interruptReason, at: now.timeIntervalSince1970,
                                hostApp: bundleID(environment["__CFBundleIdentifier"]))
    }

    /// Checks a payload that arrived over IPC: same allowlists and bounds as `extract`.
    public var isWellFormed: Bool {
        guard v == Self.currentVersion, Self.sources.contains(source), Self.events[source]?.contains(event) == true,
              Self.identifier(session) != nil, at.isFinite else { return false }
        if let turn, Self.identifier(turn) == nil { return false }
        if let toolClass, !["question", "plan", "other"].contains(toolClass) { return false }
        if let notification, !Self.notificationTypes.contains(notification) { return false }
        if let interruptSource, !Self.interruptSources.contains(interruptSource) { return false }
        if let interruptReason, !Self.interruptReasons.contains(interruptReason) { return false }
        if let hostApp, Self.bundleID(hostApp) == nil { return false }
        return true
    }

    /// Opaque IDs: UUID-like strings only (letters, digits, `-`, `_`, `.`, `:`), bounded.
    static func identifier(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty, string.utf8.count <= maxIDLength,
              string.unicodeScalars.allSatisfy({ allowedID.contains($0) }) else { return nil }
        return string
    }

    static func bundleID(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 100, value.contains("."),
              value.unicodeScalars.allSatisfy({ allowedBundle.contains($0) }) else { return nil }
        return value
    }

    private static let allowedID = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:")
    private static let allowedBundle = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.")
}

/// The one line the helper writes to the Mac app's socket: the shared secret
/// from the app's private directory, then the payload.
public struct AgentHookEnvelope: Codable, Equatable, Sendable {
    public var token: String
    public var payload: AgentHookPayload

    public init(token: String, payload: AgentHookPayload) {
        self.token = token
        self.payload = payload
    }

    public func line() throws -> Data {
        var data = try JSONEncoder().encode(self)
        data.append(0x0A)
        return data
    }

    public static func parse(_ line: Data) -> AgentHookEnvelope? {
        guard line.count <= AgentHookPayload.maxLineBytes,
              let envelope = try? JSONDecoder().decode(AgentHookEnvelope.self, from: line),
              envelope.payload.isWellFormed else { return nil }
        return envelope
    }
}
