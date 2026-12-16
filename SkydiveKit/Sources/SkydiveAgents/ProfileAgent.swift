import Foundation
import SkydiveCore

/// A reviewed local integration: one MCP server the Mac owner registered,
/// driven only through the tools its approved profile maps.
@MainActor
public final class ProfileAgent: AgentAdapter {
    public let profile: AgentProfile
    private let makeTransport: @MainActor () throws -> MCPTransport
    private let preflight: @MainActor () -> AgentReadiness
    private var client: MCPClient?
    private var verification: ProfileVerification?
    private var activationProblem: String?
    /// Task ids as the server sent them (string or number), by our text form.
    private var rawIDs: [String: JSONValue] = [:]
    public var requestTimeout: Duration = .seconds(15)

    /// `preflight` checks the registration (program present and unchanged) before launching.
    public init(profile: AgentProfile, preflight: @escaping @MainActor () -> AgentReadiness = { .ready },
                transport: @escaping @MainActor () throws -> MCPTransport) {
        self.profile = profile
        self.preflight = preflight
        self.makeTransport = transport
    }

    public var descriptor: AgentDescriptor {
        AgentDescriptor(id: profile.id, label: profile.label, kind: .adapter, location: .thisMac,
                        capabilities: verification?.supported ?? [])
    }

    public var problems: [String] { verification?.problems ?? [] }

    public func readiness() async -> AgentReadiness {
        let pre = preflight()
        guard pre.isReady else { return pre }
        if let activationProblem { return .unavailable(activationProblem) }
        guard let client, !client.isClosed, let verification else {
            return client?.isClosed == true ? .unavailable("The agent service stopped") : .needsSetup("Select it to start the service")
        }
        if let first = verification.problems.first { return .needsFix(first) }
        return .ready
    }

    public func activate() async throws {
        activationProblem = nil
        let pre = preflight()
        guard pre.isReady else { throw AgentError.notReady(pre.label) }
        let transport = try makeTransport()
        let client = MCPClient(transport: transport, requestTimeout: requestTimeout)
        do {
            let info = try await client.connect()
            guard info.hasTools else { throw AgentError.unsupported("The service offers no tools") }
            let tools = try await client.listTools()
            self.client = client
            verification = ProfileVerification.verify(profile, against: tools)
        } catch {
            client.close()
            let failure = (error as? MCPError)?.asAgentError ?? (error as? AgentError) ?? .transport(error.localizedDescription)
            activationProblem = failure.localizedDescription
            throw failure
        }
    }

    public func deactivate() async {
        client?.close()
        client = nil
        verification = nil
        rawIDs.removeAll()
    }

    public func submit(text: String, requestID: UUID) async throws -> String? {
        guard let tool = profile.tools.submitText, descriptor.capabilities.contains(.submitText) else {
            throw AgentError.unsupported("\(profile.label) can't take tasks")
        }
        let result = try await call(tool.name, [tool.textField: .string(text)])
        if result.isError { throw AgentError.rejected(result.text.isEmpty ? "The service refused the task" : String(result.text.prefix(200))) }
        guard let field = tool.returnsId else { return nil }
        guard let raw = result.object?[field], let id = raw.idText else {
            // The task may have started; without an id it can't be tracked or stopped from here.
            return nil
        }
        rawIDs[id] = raw
        return id
    }

    public func status(of task: AgentTask) async -> AgentTaskState {
        guard let tool = profile.tools.status, descriptor.capabilities.contains(.status) else {
            return .unknown("\(profile.label) can't report status")
        }
        guard let id = task.taskID, let raw = rawIDs[id] else { return .unknown("no task id was returned") }
        do {
            let result = try await call(tool.name, [tool.idField: raw])
            if result.isError { return .unknown("the service couldn't read the task") }
            return ProfileTaskState.read(result.object, tool: tool)
        } catch {
            return .unknown(error.localizedDescription)
        }
    }

    public func stop(_ task: AgentTask) async -> StopOutcome {
        guard let tool = profile.tools.stop, descriptor.capabilities.contains(.stop) else {
            return .unconfirmed("\(profile.label) has no mapped cancel")
        }
        guard let id = task.taskID, let raw = rawIDs[id] else { return .unconfirmed("no task id was returned") }
        do {
            let result = try await call(tool.name, [tool.idField: raw])
            if result.isError { return .unconfirmed("the service refused to cancel") }
            // Only a terminal state in the reply counts; the coordinator then polls status.
            return ProfileTaskState.read(result.object, tool: tool).isTerminal ? .confirmed : .unconfirmed("cancel sent")
        } catch {
            return .unconfirmed(error.localizedDescription)
        }
    }

    private func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        guard let client, !client.isClosed else { throw AgentError.transport("The agent service isn't running") }
        do {
            return try await client.callTool(name, arguments: arguments)
        } catch let error as MCPError {
            throw error.asAgentError
        }
    }
}

/// A Mac app the owner approved for ordinary desktop interaction: the phone
/// can bring it forward and send its shortcut; everything else is manual.
@MainActor
public final class AppProfileAgent: AgentAdapter {
    public struct Profile: Codable, Equatable, Sendable {
        public var id: AgentID
        public var label: String
        public var bundleIdentifier: String
        /// Shown on the phone; the phone sends it like Skydive's shortcut.
        public var shortcut: KeyCombo?

        public init(id: AgentID, label: String, bundleIdentifier: String, shortcut: KeyCombo?) {
            self.id = id
            self.label = label
            self.bundleIdentifier = bundleIdentifier
            self.shortcut = shortcut
        }
    }

    public let profile: Profile
    private let isInstalled: @MainActor (String) -> Bool
    private let open: @MainActor (String) async throws -> Void

    public init(profile: Profile, isInstalled: @escaping @MainActor (String) -> Bool,
                open: @escaping @MainActor (String) async throws -> Void) {
        self.profile = profile
        self.isInstalled = isInstalled
        self.open = open
    }

    public var descriptor: AgentDescriptor {
        AgentDescriptor(id: profile.id, label: profile.label, kind: .appProfile, location: .macApp(profile.label),
                        capabilities: profile.shortcut == nil ? [.openApp] : [.openApp, .shortcut])
    }

    public func readiness() async -> AgentReadiness {
        isInstalled(profile.bundleIdentifier) ? .ready : .unavailable("\(profile.label) isn't installed")
    }

    /// Brings the app forward (the phone's "Open" button). Selecting it alone doesn't.
    public func bringForward() async throws {
        guard isInstalled(profile.bundleIdentifier) else { throw AgentError.notReady("\(profile.label) isn't installed") }
        try await open(profile.bundleIdentifier)
    }

    public func status(of task: AgentTask) async -> AgentTaskState { .unknown("only visible on screen") }
}
