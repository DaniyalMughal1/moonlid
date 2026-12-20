import Foundation
import SkydiveCore

/// A host-side mapping from the standard phone contract (submit, status, stop)
/// to one local MCP server's tools. The Mac owner approves it; the phone only
/// ever sees the resulting capabilities. A profile names no command: the Mac
/// resolves `registered-stdio` to a service the owner registered locally.
public struct AgentProfile: Codable, Equatable, Sendable {
    public enum Connection: String, Codable, Sendable {
        case registeredStdio = "registered-stdio"
    }

    public enum Capability: String, Codable, Sendable, CaseIterable {
        case submitText, status, stop

        var agentCapability: AgentCapabilities {
            switch self {
            case .submitText: .submitText
            case .status: .status
            case .stop: .stop
            }
        }
    }

    public struct SubmitTool: Codable, Equatable, Sendable {
        public var name: String
        /// The argument that carries the reviewed text.
        public var textField: String
        /// The result field holding the task id.
        public var returnsId: String?
    }

    public struct TaskTool: Codable, Equatable, Sendable {
        public var name: String
        /// The argument that carries the task id.
        public var idField: String
        /// The result field holding the task's state (default "state", then "status").
        public var stateField: String?
        /// Extra state words, merged over the defaults.
        public var states: StateWords?
    }

    public struct StateWords: Codable, Equatable, Sendable {
        public var running: [String]?
        public var completed: [String]?
        public var failed: [String]?
        public var stopped: [String]?
    }

    public struct Tools: Codable, Equatable, Sendable {
        public var submitText: SubmitTool?
        public var status: TaskTool?
        public var stop: TaskTool?
    }

    public var version: Int
    public var id: AgentID
    public var label: String
    public var connection: Connection
    public var capabilities: [Capability]
    public var tools: Tools

    public static let reservedIDs: Set<AgentID> = [.manual, .skydive, .freefall, .openDive]

    public static func load(_ data: Data) throws -> AgentProfile {
        guard data.count <= 64 * 1024 else { throw AgentError.rejected("The profile is too large") }
        let profile: AgentProfile
        do {
            profile = try JSONDecoder().decode(AgentProfile.self, from: data)
        } catch {
            throw AgentError.rejected("Not a valid agent profile: \(Self.describe(error))")
        }
        try profile.validate()
        return profile
    }

    public func validate() throws(AgentError) {
        guard version == 1 else { throw .rejected("Profile version \(version) isn't supported (expected 1)") }
        guard id.isWellFormed else { throw .rejected("Profile ids use lowercase letters, digits, dots and dashes") }
        guard !Self.reservedIDs.contains(id) else { throw .rejected("\(id) is a built-in agent") }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, label.count <= 60, !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw .rejected("Give the agent a short label")
        }
        guard !capabilities.isEmpty else { throw .rejected("The profile maps no operations") }
        guard Set(capabilities).count == capabilities.count else { throw .rejected("A capability is listed twice") }
        for capability in capabilities {
            switch capability {
            case .submitText:
                guard let tool = tools.submitText else { throw .rejected("submitText has no tool mapping") }
                try Self.checkTool(tool.name)
                try Self.checkField(tool.textField)
                if let returnsId = tool.returnsId { try Self.checkField(returnsId) }
            case .status, .stop:
                guard let tool = capability == .status ? tools.status : tools.stop else {
                    throw .rejected("\(capability.rawValue) has no tool mapping")
                }
                try Self.checkTool(tool.name)
                try Self.checkField(tool.idField)
                if let field = tool.stateField { try Self.checkField(field) }
            }
        }
        if capabilities.contains(.status) || capabilities.contains(.stop), tools.submitText?.returnsId == nil {
            throw .rejected("status and stop need submitText.returnsId to know which task to ask about")
        }
    }

    public var declaredCapabilities: AgentCapabilities {
        capabilities.reduce(into: []) { $0.insert($1.agentCapability) }
    }

    /// MCP tool names: letters, digits, `_`, `-`, `.`; 1–128 characters.
    static func checkTool(_ name: String) throws(AgentError) {
        guard (1...128).contains(name.count),
              name.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.").contains($0) }) else {
            throw .rejected("\"\(name)\" isn't a valid tool name")
        }
    }

    static func checkField(_ name: String) throws(AgentError) {
        guard (1...64).contains(name.count),
              name.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-").contains($0) }) else {
            throw .rejected("\"\(name)\" isn't a valid field name")
        }
    }

    private static func describe(_ error: Error) -> String {
        guard let error = error as? DecodingError else { return error.localizedDescription }
        switch error {
        case .keyNotFound(let key, _): return "missing \"\(key.stringValue)\""
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
        @unknown default: return "unreadable"
        }
    }
}

/// Checks a profile against the tools a server actually offers. A capability
/// whose tool is missing, or whose schema no longer fits, is dropped, so the
/// phone never shows a button that can't work.
public struct ProfileVerification: Equatable, Sendable {
    public var supported: AgentCapabilities
    public var problems: [String]

    public static func verify(_ profile: AgentProfile, against tools: [MCPTool]) -> ProfileVerification {
        let byName = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var supported: AgentCapabilities = []
        var problems: [String] = []
        for capability in profile.capabilities {
            let (name, field): (String, String)
            switch capability {
            case .submitText:
                guard let t = profile.tools.submitText else { continue }
                (name, field) = (t.name, t.textField)
            case .status, .stop:
                guard let t = capability == .status ? profile.tools.status : profile.tools.stop else { continue }
                (name, field) = (t.name, t.idField)
            }
            guard let tool = byName[name] else {
                problems.append("\(name) isn't offered by the service")
                continue
            }
            if let problem = schemaProblem(tool, field: field, idField: capability != .submitText) {
                problems.append(problem)
                continue
            }
            supported.insert(capability.agentCapability)
        }
        // Without status, a stop can't be verified, but a mapped cancel is still offered.
        return ProfileVerification(supported: supported, problems: problems)
    }

    static func schemaProblem(_ tool: MCPTool, field: String, idField: Bool) -> String? {
        let schema = tool.inputSchema ?? .object(["type": .string("object")])
        guard schema["type"]?.stringValue == "object" || schema["type"] == nil else {
            return "\(tool.name) doesn't take named arguments any more"
        }
        let properties = schema["properties"]?.objectValue ?? [:]
        guard let property = properties[field] else {
            return "\(tool.name) no longer takes \"\(field)\""
        }
        let accepted: Set<String> = idField ? ["string", "integer", "number"] : ["string"]
        let types: [String] = property["type"]?.stringValue.map { [$0] } ?? property["type"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if !types.isEmpty, accepted.isDisjoint(with: types) {
            return "\(tool.name).\(field) is now \(types.joined(separator: "/"))"
        }
        let required = schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if let extra = required.first(where: { $0 != field }) {
            return "\(tool.name) now requires \"\(extra)\""
        }
        return nil
    }
}

/// Reads a task state from a tool result, using the profile's words.
public enum ProfileTaskState {
    static let running = ["running", "in_progress", "working", "queued", "pending", "started", "submitted", "accepted"]
    static let completed = ["completed", "complete", "done", "succeeded", "success", "finished"]
    static let failed = ["failed", "failure", "error", "errored"]
    static let stopped = ["stopped", "cancelled", "canceled", "aborted", "killed", "interrupted"]

    public static func read(_ object: [String: JSONValue]?, tool: AgentProfile.TaskTool?) -> AgentTaskState {
        guard let object else { return .unknown("no readable result") }
        let fields = tool?.stateField.map { [$0] } ?? ["state", "status"]
        guard let raw = fields.lazy.compactMap({ object[$0]?.stringValue }).first else {
            return .unknown("no state in the result")
        }
        let word = raw.lowercased()
        let words = tool?.states
        let detail = object["detail"]?.stringValue ?? object["message"]?.stringValue
        if (words?.stopped ?? []).contains(word) || stopped.contains(word) { return .stopped }
        if (words?.failed ?? []).contains(word) || failed.contains(word) { return .failed(detail ?? raw) }
        if (words?.completed ?? []).contains(word) || completed.contains(word) { return .completed(detail) }
        if (words?.running ?? []).contains(word) || running.contains(word) { return .running(detail) }
        return .unknown("reported \"\(raw.prefix(40))\"")
    }
}
