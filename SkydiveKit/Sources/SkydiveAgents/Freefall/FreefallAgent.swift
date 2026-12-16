#if os(macOS)
import Foundation
import SkydiveCore

/// Freefall, built in: the Mac submits one reviewed request at a time through
/// Freefall's documented MCP tools and keeps the returned task id. Speech is
/// transcribed on this Mac and arrives here as text.
@MainActor
public final class FreefallAgent: AgentAdapter {
    public struct Environment {
        /// The current settings (read on every check).
        public var settings: @MainActor () -> FreefallSettings
        public var installation: @MainActor () -> FreefallInstallation?
        /// "Ready", "Needs model" or a specific fix, for the chosen planner.
        public var modelReadiness: @MainActor (FreefallSettings) async -> AgentReadiness
        /// Builds this session's plan (port, private folder, model endpoint, keys).
        public var makePlan: @MainActor (FreefallSettings, FreefallInstallation) throws -> FreefallLaunchPlan
        /// Swappable executor launch (tests use a stand-in that never touches the Mac).
        public var executorOverride: ((FreefallLaunchPlan.Command) -> QuietChildHandle)?
        /// The owner's model server on this Mac, for a text-only reply (loopback by type).
        public var replyEndpoint: @MainActor () -> LoopbackEndpoint
        /// Why Live is off for the chosen model, read when a session starts and shown with its previews.
        public var liveRefusal: @MainActor () -> String?
        /// Sends the text-only request (swappable in tests).
        public var sendTextReply: @Sendable (LocalTextReplier, String) async throws -> AgentTextReply

        public init(settings: @escaping @MainActor () -> FreefallSettings, installation: @escaping @MainActor () -> FreefallInstallation?,
                    modelReadiness: @escaping @MainActor (FreefallSettings) async -> AgentReadiness,
                    makePlan: @escaping @MainActor (FreefallSettings, FreefallInstallation) throws -> FreefallLaunchPlan,
                    executorOverride: ((FreefallLaunchPlan.Command) -> QuietChildHandle)? = nil,
                    replyEndpoint: @escaping @MainActor () -> LoopbackEndpoint = { .ollamaDefault },
                    liveRefusal: @escaping @MainActor () -> String? = { nil },
                    sendTextReply: @escaping @Sendable (LocalTextReplier, String) async throws -> AgentTextReply = { try await $0.reply(to: $1) }) {
            self.settings = settings
            self.installation = installation
            self.modelReadiness = modelReadiness
            self.makePlan = makePlan
            self.executorOverride = executorOverride
            self.replyEndpoint = replyEndpoint
            self.liveRefusal = liveRefusal
            self.sendTextReply = sendTextReply
        }
    }

    private let env: Environment
    public private(set) var supervisor: FreefallSupervisor?
    private var toolProblem: String?
    /// The owner's settings the running session was started with.
    private var running: FreefallSettings?
    private var runningMode: FreefallSettings.Mode? { running?.mode }
    private var runningPlanner: FreefallSettings.Planner? { running?.planner }
    /// Why Live is off for the session's model, as it was when the session started.
    private var runningRefusal: String?
    /// The current Dry-run task's preview or text reply.
    public private(set) var locked: FreefallLockedTask?

    /// The task's state changed outside a status poll (a text reply finished).
    public var onTaskChange: (@MainActor () -> Void)?

    /// An approval arrived or ended: the host refreshes the task's status at once.
    public var onApprovalChange: (@MainActor () -> Void)?

    public init(_ env: Environment) { self.env = env }

    public var descriptor: AgentDescriptor {
        let settings = env.settings()
        let mode = settings.planner == .demo ? "Demo · dry run" : (runningMode ?? settings.mode).label
        return AgentDescriptor(id: .freefall, label: "Freefall", kind: .freefall, location: settings.location,
                               capabilities: [.submitText, .status, .stop, .voiceText, .approvals], mode: mode)
    }

    public func readiness() async -> AgentReadiness {
        guard let installation = env.installation() else { return .unavailable("Freefall isn't included in this build") }
        if let problem = installation.problems().first { return .unavailable(problem) }
        let settings = env.settings()
        guard settings.planner != nil else { return .needsSetup("Needs model") }
        let model = await env.modelReadiness(settings)
        guard model.isReady else { return model }
        if let toolProblem { return .needsFix(toolProblem) }
        guard let supervisor else { return .needsSetup("Select Freefall to start it") }
        // A task still running keeps the session it started with; new tasks wait for a restart.
        if supervisor.phase == .running, let why = changedSinceStart(settings) { return .needsFix(why) }
        switch supervisor.phase {
        case .running:
            switch supervisor.probe() {
            case .attached: return .ready
            case .noExecutor: return .needsFix("Freefall's executor disconnected; select Freefall again")
            case .notRunning: return .unavailable("Freefall's service stopped")
            case .problem(let why): return .needsFix(why)
            }
        case .starting(let what): return .needsSetup(what)
        case .failed(let why): return .unavailable(why)
        case .stopped: return .needsSetup("Select Freefall to start it")
        }
    }

    public func activate() async throws {
        guard let installation = env.installation() else { throw AgentError.unavailableBuild }
        if let problem = installation.problems().first { throw AgentError.notReady(problem) }
        let settings = env.settings()
        let model = await env.modelReadiness(settings)
        guard model.isReady else { throw AgentError.notReady(model.label) }
        let plan = try env.makePlan(settings, installation)
        let supervisor = FreefallSupervisor(plan: plan)
        if let override = env.executorOverride {
            supervisor.makeExecutor = { override($0).child }
        }
        supervisor.onApprovalChange = { [weak self] in self?.onApprovalChange?() }
        self.supervisor = supervisor
        running = settings
        runningRefusal = env.liveRefusal()
        try await supervisor.start()
        try await verifyTools()
    }

    /// The tools this host maps must still exist with the arguments it sends.
    private func verifyTools() async throws {
        guard let client = supervisor?.client else { throw AgentError.transport("Freefall isn't connected") }
        let tools = try await client.listTools()
        let byName = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let expectations: [(String, String?)] = [(FreefallPin.runTask, "text"), (FreefallPin.taskStatus, "id"), (FreefallPin.stop, nil)]
        for (name, field) in expectations {
            guard let tool = byName[name] else {
                toolProblem = "Freefall no longer offers \(name)"
                throw AgentError.unsupported(toolProblem!)
            }
            if let field, tool.inputSchema?["properties"]?[field] == nil {
                toolProblem = "\(name) no longer takes \"\(field)\""
                throw AgentError.unsupported(toolProblem!)
            }
        }
        toolProblem = nil
    }

    public func deactivate() async {
        locked?.cancel()
        locked = nil
        supervisor?.stop()
        supervisor = nil
        running = nil
        runningRefusal = nil
    }

    /// What the owner changed on the Mac since this session started that the
    /// session can't take on while it runs: the model, the mode, what's captured
    /// or which model server. Selecting Freefall again starts a new session.
    private func changedSinceStart(_ settings: FreefallSettings) -> String? {
        guard let running else { return nil }
        if settings.planner != running.planner {
            let name = switch settings.planner {
            case .local(let model)?: model
            case .cloud(_, let model)?: model
            case .demo?: "the demo"
            case nil: "no model"
            }
            return "Select Freefall again to switch to \(name)"
        }
        if settings.mode != running.mode { return "Select Freefall again for \(settings.mode.label) to apply" }
        if settings.capture != running.capture || settings.server != running.server {
            return "Select Freefall again for the new settings to apply"
        }
        return nil
    }

    public func submit(text: String, requestID: UUID) async throws -> String? {
        // A successful MCP reply must mean the session the Mac started, with its executor.
        try requireAttached()
        // Never a new task on a model or mode the owner has since changed away from.
        if let why = changedSinceStart(env.settings()) { throw AgentError.notReady(why) }
        let mode = runningMode ?? .dryRun
        let result = try await call(FreefallPin.runTask, ["text": .string(text), "mode": .string(mode.rawValue)])
        if result.isError { throw AgentError.rejected(Self.clean(result.text)) }
        guard let id = result.object?["task_id"]?.idText else {
            throw AgentError.transport("Freefall accepted the task but returned no task id")
        }
        locked?.cancel()
        locked = nil
        if mode == .dryRun {
            let task = FreefallLockedTask(taskID: id, request: text)
            task.onChange = { [weak self] in self?.onTaskChange?() }
            locked = task
        }
        return id
    }

    public func status(of task: AgentTask) async -> AgentTaskState {
        guard let id = task.taskID, let number = Int(id) else { return .unknown("no task id") }
        // A text reply, once started, stands for the task (Freefall's part has ended).
        if let locked, locked.taskID == id, let replying = locked.replyState { return replying }
        guard (try? requireAttached()) != nil else { return .unknown("Freefall's executor isn't attached") }
        // Only one task runs at a time, so an open confirmation belongs to it.
        if let open = supervisor?.relay?.pendingApprovals.first {
            return .awaitingApproval(AgentApproval(id: open.id, summary: open.summary, expiresAt: open.expiresAt))
        }
        do {
            let result = try await call(FreefallPin.taskStatus, ["id": .number(Double(number))])
            if result.isError { return .unknown(Self.clean(result.text)) }
            return present(FreefallTaskState.read(result.object), taskID: id)
        } catch {
            return .unknown(error.localizedDescription)
        }
    }

    /// Dry run: what Freefall proposed becomes a preview (never run); no
    /// usable plan becomes a text-only reply from the same local model.
    private func present(_ report: AgentTaskState, taskID: String) -> AgentTaskState {
        guard let locked, locked.taskID == taskID else { return report }
        // Attributed to the session's own model, even if the owner has chosen another since.
        let decision = FreefallLockedOutcome.decide(state: report, planner: runningPlanner, mode: runningMode ?? .dryRun,
                                                    stopRequested: locked.stopRequested, lockedBecause: runningRefusal)
        let endpoint = env.replyEndpoint()
        let send = env.sendTextReply
        return locked.state(after: report, decision: decision) { model, text in
            try await send(LocalTextReplier(endpoint: endpoint, model: model), text)
        }
    }

    public func extras(of task: AgentTask) -> AgentTaskExtras {
        guard let locked, locked.taskID == task.taskID else { return .none }
        return locked.extras
    }

    /// `freefall_stop` cancels the active task; the coordinator then confirms it
    /// reached "stopped" through status before calling it stopped.
    public func stop(_ task: AgentTask) async -> StopOutcome {
        // A text reply being written on this Mac: cancelled, and seen to end.
        if let locked, locked.taskID == task.taskID, await locked.stop() { return .confirmed }
        // Anything waiting for the owner is answered "no" before the stop.
        supervisor?.relay?.denyAll()
        do {
            let result = try await call(FreefallPin.stop, [:])
            if result.isError { return .unconfirmed(Self.clean(result.text)) }
            guard result.object?["stopped"]?.boolValue == true else { return .unconfirmed("Freefall didn't acknowledge the stop") }
            return .unconfirmed("stop sent")
        } catch {
            return .unconfirmed(error.localizedDescription)
        }
    }

    /// The owner's answer, sent to Freefall's service as its `confirm.reply`.
    public func respond(to approval: AgentApproval, of task: AgentTask, approve: Bool) async throws {
        guard let relay = supervisor?.relay else { throw AgentError.notReady("Freefall isn't running") }
        guard relay.reply(approval.id, approved: approve) else {
            throw AgentError.rejected("That request expired or was already answered; Freefall took it as no")
        }
    }

    private func requireAttached() throws {
        guard let supervisor, supervisor.phase == .running else { throw AgentError.notReady("Freefall isn't running") }
        guard supervisor.probe() == .attached else {
            throw AgentError.notReady("Freefall's executor isn't attached; nothing was sent")
        }
    }

    private func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        guard let client = supervisor?.client, !client.isClosed else { throw AgentError.transport("Freefall isn't connected") }
        do {
            return try await client.callTool(name, arguments: arguments)
        } catch let error as MCPError {
            throw error.asAgentError
        }
    }

    /// "Error executing tool freefall_run_task: busy, stop the active task first" → "busy, stop the active task first".
    nonisolated static func clean(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: ": ", options: [], range: trimmed.startIndex..<trimmed.endIndex), trimmed.hasPrefix("Error executing tool") {
            return String(trimmed[range.upperBound...].prefix(200))
        }
        return String(trimmed.prefix(200))
    }
}

/// Lets tests supply the executor process.
public struct QuietChildHandle {
    let child: QuietChild
    public static func command(_ command: FreefallLaunchPlan.Command) -> QuietChildHandle {
        QuietChildHandle(child: QuietChild(command, keepStdinOpen: false))
    }
}

extension AgentError {
    static let unavailableBuild = AgentError.notReady("Freefall isn't included in this build")
}
#endif
