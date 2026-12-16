import Foundation

/// The agents the Mac offers. The Mac owner registers them; the phone can
/// only choose among them by id.
@MainActor
public final class AgentRegistry {
    public private(set) var order: [AgentID] = []
    private var adapters: [AgentID: any AgentAdapter] = [:]

    public init(_ initial: [any AgentAdapter] = [ManualDesktopAgent()]) {
        for adapter in initial { try? register(adapter) }
        if adapters[.manual] == nil { try? register(ManualDesktopAgent()) }
    }

    public func register(_ adapter: any AgentAdapter) throws(AgentError) {
        let id = adapter.descriptor.id
        guard id.isWellFormed else { throw .rejected("Agent ids use lowercase letters, digits, dots and dashes") }
        guard adapters[id] == nil else { throw .rejected("An agent called \(id) is already registered") }
        adapters[id] = adapter
        order.append(id)
    }

    /// Manual desktop can't be removed: streaming stays usable without any agent.
    public func unregister(_ id: AgentID) {
        guard id != .manual else { return }
        adapters[id] = nil
        order.removeAll { $0 == id }
    }

    public func adapter(_ id: AgentID) -> (any AgentAdapter)? { adapters[id] }
    public var descriptors: [AgentDescriptor] { order.compactMap { adapters[$0]?.descriptor } }

    /// Skydive can't be used on this Mac (ChatGPT isn't installed, or Skydive
    /// isn't registered). Skydive that only needs the owner's setup still counts.
    private func skydiveUnavailable(_ readiness: [AgentID: AgentReadiness]) -> Bool {
        guard adapters[.skydive] != nil else { return true }
        if case .unavailable? = readiness[.skydive] { return true }
        return false
    }

    /// Freefall first when Skydive is unavailable; Manual always last.
    public func orderedChoices(readiness: [AgentID: AgentReadiness]) -> [AgentID] {
        var ids = order.filter { $0 != .manual }
        if skydiveUnavailable(readiness), let i = ids.firstIndex(of: .freefall) {
            ids.insert(ids.remove(at: i), at: 0)
        }
        return ids + (adapters[.manual] == nil ? [] : [.manual])
    }

    /// The remembered choice if it still exists, else Skydive unless it's
    /// unavailable (it may still need the owner's setup), else Freefall when
    /// it's in this build (even if it still needs a model), else Manual.
    public func initialChoice(remembered: AgentID?, readiness: [AgentID: AgentReadiness]) -> AgentID {
        if let remembered, adapters[remembered] != nil { return remembered }
        if !skydiveUnavailable(readiness) { return .skydive }
        if adapters[.freefall] != nil {
            if case .unavailable? = readiness[.freefall] { return .manual }
            return .freefall
        }
        return .manual
    }
}

/// The single, serialized owner of "which agent gets work". Only one agent
/// receives tasks, screen context or speech at a time. Every request is bound
/// to the selection generation and its own request id; stale or duplicate
/// requests are rejected, and a failed request is never forwarded elsewhere.
@MainActor
public final class AgentCoordinator {
    public enum Phase: Equatable, Sendable {
        case ready
        case activating
        case switching(to: AgentID)
        /// A stop was sent but not confirmed. Nothing new starts until the owner
        /// checks the screen and confirms (`confirmStopped`).
        case stopUnconfirmed(reason: String, pending: AgentID?)
        /// The selected agent failed to start. Choosing again (or a fallback) is up to the owner.
        case failed(String)
    }

    public enum Outcome: Equatable, Sendable {
        case ok(String)
        case rejected(String)

        public var isOK: Bool { if case .ok = self { true } else { false } }
        public var detail: String {
            switch self { case .ok(let s), .rejected(let s): s }
        }
    }

    /// What the host does around a switch, lock or disconnect.
    public struct Hooks {
        public var pauseInput: @MainActor () -> Void
        public var stopMicrophone: @MainActor () -> Void
        public var clearDrafts: @MainActor () -> Void
        public var remember: @MainActor (AgentID) -> Void

        public init(pauseInput: @escaping @MainActor () -> Void = {}, stopMicrophone: @escaping @MainActor () -> Void = {},
                    clearDrafts: @escaping @MainActor () -> Void = {}, remember: @escaping @MainActor (AgentID) -> Void = { _ in }) {
            self.pauseInput = pauseInput
            self.stopMicrophone = stopMicrophone
            self.clearDrafts = clearDrafts
            self.remember = remember
        }
    }

    public let registry: AgentRegistry
    public private(set) var selected: AgentID
    public private(set) var generation: UInt64 = 1
    public private(set) var phase: Phase = .ready
    public private(set) var task: AgentTask?
    public private(set) var readiness: [AgentID: AgentReadiness] = [:]
    /// Lock, lost control or disconnect: no new actions until `resume()`.
    public private(set) var suspendedReason: String?
    public var isSuspended: Bool { suspendedReason != nil }
    public var onChange: (@MainActor () -> Void)?

    private let hooks: Hooks
    private let now: () -> Date
    private let sleep: (Duration) async -> Void
    /// How long a stop may take to reach a terminal state, and how often to look.
    public var stopTimeout: Duration = .seconds(10)
    public var pollInterval: Duration = .milliseconds(500)
    private var tail: Task<Void, Never>?
    private var recentRequests: [UUID] = []
    private var recentRequestSet: Set<UUID> = []

    public init(registry: AgentRegistry, initial: AgentID, hooks: Hooks = Hooks(), now: @escaping () -> Date = Date.init,
                sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.registry = registry
        self.selected = registry.adapter(initial) == nil ? .manual : initial
        self.hooks = hooks
        self.now = now
        self.sleep = sleep
    }

    public var selectedDescriptor: AgentDescriptor {
        registry.adapter(selected)?.descriptor ?? ManualDesktopAgent().descriptor
    }

    // MARK: Serialization

    /// Runs operations one at a time in arrival order, even across awaits.
    private func serialized<T: Sendable>(_ operation: @escaping @MainActor () async -> T) async -> T {
        let previous = tail
        let work = Task { @MainActor in
            await previous?.value
            return await operation()
        }
        tail = Task { _ = await work.value }
        return await work.value
    }

    private func changed() { onChange?() }

    /// True the first time a request id is seen. Bounded memory.
    private func firstSighting(_ id: UUID) -> Bool {
        guard !recentRequestSet.contains(id) else { return false }
        recentRequestSet.insert(id)
        recentRequests.append(id)
        if recentRequests.count > 512 { recentRequestSet.remove(recentRequests.removeFirst()) }
        return true
    }

    // MARK: Readiness

    public func refreshReadiness() async {
        await serialized { [self] in
            for id in registry.order {
                guard let adapter = registry.adapter(id) else { continue }
                readiness[id] = await adapter.readiness()
            }
            changed()
        }
    }

    public private(set) var started = false

    /// Activates the selected agent (launch on selection). Runs once.
    public func start() async {
        await serialized { [self] in
            guard !started else { return }
            started = true
            await activateSelected()
        }
    }

    /// Deactivates the selected agent (app quit); `start()` may run again later.
    public func shutDown() async {
        await serialized { [self] in
            guard started else { return }
            if let current = task, !current.state.isTerminal { _ = await stopAndVerify(current) }
            await registry.adapter(selected)?.deactivate()
            started = false
            changed()
        }
    }

    // MARK: Selecting

    /// Before anything has started: choose the agent `start()` will launch
    /// (the remembered choice at app launch). Launches nothing.
    public func preselect(_ id: AgentID) async {
        await serialized { [self] in
            guard !started, registry.adapter(id) != nil, id != selected else { return }
            selected = id
            generation += 1
            changed()
        }
    }

    /// `seenGeneration`: the generation the requester last saw (nil from the Mac's own UI).
    @discardableResult
    public func select(_ id: AgentID, seenGeneration: UInt64? = nil, requestID: UUID? = nil) async -> Outcome {
        await serialized { [self] in
            if let requestID, !firstSighting(requestID) { return .rejected("Already received") }
            guard registry.adapter(id) != nil else { return .rejected("That agent isn't available on this Mac") }
            if let seenGeneration, seenGeneration != generation { return .rejected("The agent list changed. Choose again.") }
            // While paused, only the owner at the Mac (no request id) may switch.
            if suspendedReason != nil, requestID != nil { return .rejected("Paused: \(suspendedReason ?? "")") }
            if case .stopUnconfirmed = phase {
                return .rejected("Stop unconfirmed. Check the screen and confirm the previous task stopped first.")
            }
            if id == selected, phase == .ready {
                // Selecting the running agent again restarts it, but only when it
                // isn't ready (its settings changed on the Mac, or its helper went
                // away): that is what "select it again" means. A ready one stays.
                let already = Outcome.ok("\(selectedDescriptor.label) is already selected")
                guard started, let adapter = registry.adapter(id) else { return already }
                let current = await adapter.readiness()
                readiness[id] = current
                if current.isReady { return already }
            }

            phase = .switching(to: id)
            changed()
            hooks.pauseInput()
            hooks.stopMicrophone()
            hooks.clearDrafts()
            if let current = task, !current.state.isTerminal {
                let outcome = await stopAndVerify(current)
                if case .unconfirmed(let why) = outcome {
                    phase = .stopUnconfirmed(reason: why, pending: id)
                    changed()
                    return .rejected("Stop unconfirmed: \(why)")
                }
            }
            return await finishSwitch(to: id)
        }
    }

    /// The owner checked the screen: the previous task is no longer running.
    @discardableResult
    public func confirmStopped(seenGeneration: UInt64? = nil, requestID: UUID? = nil) async -> Outcome {
        await serialized { [self] in
            if let requestID, !firstSighting(requestID) { return .rejected("Already received") }
            if let seenGeneration, seenGeneration != generation { return .rejected("Out of date. Look again.") }
            guard case .stopUnconfirmed(_, let pending) = phase else { return .rejected("Nothing is waiting for confirmation") }
            if var current = task {
                current.state = .stopped
                task = current
            }
            guard let pending else {
                phase = .ready
                changed()
                return .ok("Marked as stopped")
            }
            return await finishSwitch(to: pending)
        }
    }

    private func finishSwitch(to id: AgentID) async -> Outcome {
        if started, let old = registry.adapter(selected) { await old.deactivate() }
        generation += 1
        selected = id
        task = nil
        hooks.remember(id)
        started = true
        await activateSelected()
        if case .failed(let why) = phase { return .rejected(why) }
        return .ok("\(selectedDescriptor.label) selected")
    }

    private func activateSelected() async {
        guard let adapter = registry.adapter(selected) else { return }
        phase = .activating
        changed()
        do {
            try await adapter.activate()
            readiness[selected] = await adapter.readiness()
            phase = .ready
        } catch {
            readiness[selected] = .unavailable(error.localizedDescription)
            phase = .failed("\(adapter.descriptor.label) didn't start: \(error.localizedDescription)")
        }
        changed()
    }

    // MARK: Tasks

    @discardableResult
    public func submit(text: String, requestID: UUID, generation requestGeneration: UInt64, agent: AgentID) async -> Outcome {
        await serialized { [self] in
            guard firstSighting(requestID) else { return .rejected("Already received. Nothing was sent again.") }
            guard requestGeneration == generation, agent == selected else {
                return .rejected("The selected agent changed. Nothing was sent.")
            }
            if let why = suspendedReason { return .rejected("Paused: \(why)") }
            guard phase == .ready else { return .rejected("Not ready: \(phaseLabel)") }
            guard let adapter = registry.adapter(selected), adapter.descriptor.capabilities.contains(.submitText) else {
                return .rejected("\(selectedDescriptor.label) doesn't take tasks from the phone")
            }
            if let current = task, !current.state.isTerminal {
                return .rejected("A task is still running. Stop it first.")
            }
            let reviewed: ReviewedPrompt
            switch PromptText.review(text, revision: 0) {
            case .success(let ok): reviewed = ok
            case .failure(let problem): return .rejected(problem.description)
            }
            let ready = await adapter.readiness()
            readiness[selected] = ready
            guard ready.isReady else { return .rejected(ready.label) }

            var submitted = AgentTask(requestID: requestID, taskID: nil, agentID: selected, generation: generation,
                                      state: .submitted, submittedAt: now())
            do {
                submitted.taskID = try await adapter.submit(text: reviewed.text, requestID: requestID)
            } catch {
                // Reported, never retried and never forwarded to another agent.
                submitted.state = .failed(error.localizedDescription)
                task = submitted
                changed()
                return .rejected("\(adapter.descriptor.label) didn't accept it: \(error.localizedDescription)")
            }
            task = submitted
            changed()
            // A lock or disconnect that arrived while submitting cancels it at once.
            if suspendedReason != nil, let current = task {
                let outcome = await stopAndVerify(current)
                if case .unconfirmed(let why) = outcome { phase = .stopUnconfirmed(reason: why, pending: nil) }
                changed()
            }
            return .ok("Sent to \(adapter.descriptor.label)")
        }
    }

    @discardableResult
    public func stop(generation requestGeneration: UInt64? = nil, taskID: String? = nil, requestID: UUID? = nil) async -> Outcome {
        await serialized { [self] in
            if let requestID, !firstSighting(requestID) { return .rejected("Already received") }
            if let requestGeneration, requestGeneration != generation { return .rejected("That task belongs to an earlier selection") }
            guard let current = task, !current.state.isTerminal else {
                return .rejected(selectedDescriptor.capabilities.contains(.onScreenPanel)
                                 ? "Use \(selectedDescriptor.label)'s own Stop on screen" : "Nothing is running")
            }
            if let taskID, taskID != current.taskID { return .rejected("That task is no longer current") }
            let outcome = await stopAndVerify(current)
            switch outcome {
            case .confirmed:
                changed()
                return .ok("Stopped")
            case .unconfirmed(let why):
                phase = .stopUnconfirmed(reason: why, pending: nil)
                changed()
                return .rejected("Stop unconfirmed: \(why)")
            }
        }
    }

    /// Sends the stop and waits for a terminal state. Never claims success from sending alone.
    private func stopAndVerify(_ current: AgentTask) async -> StopOutcome {
        guard let adapter = registry.adapter(current.agentID) else { return .unconfirmed("The agent is gone") }
        let caps = adapter.descriptor.capabilities
        guard caps.contains(.stop) else {
            setTaskState(.unknown("stop it with \(adapter.descriptor.label)'s own control"), for: current)
            return .unconfirmed("\(adapter.descriptor.label) can't be stopped from here")
        }
        let outcome = await adapter.stop(current)
        if outcome == .confirmed {
            let state = caps.contains(.status) ? await adapter.status(of: current) : .stopped
            setTaskState(state.isTerminal ? state : .stopped, for: current)
            return .confirmed
        }
        guard caps.contains(.status) else { return outcome }
        let attempts = max(1, Int((stopTimeout / pollInterval).rounded(.up)))
        for _ in 0..<attempts {
            let state = await adapter.status(of: current)
            if state.isTerminal {
                setTaskState(state, for: current)
                return .confirmed
            }
            await sleep(pollInterval)
        }
        setTaskState(.unknown("stop not confirmed"), for: current)
        return outcome
    }

    private func setTaskState(_ state: AgentTaskState, for current: AgentTask) {
        guard task?.requestID == current.requestID, var updated = task else { return }
        updated.state = state
        // Display-only detail (a dry-run preview, a text reply); never acted on.
        if let adapter = registry.adapter(current.agentID) { updated.extras = adapter.extras(of: updated) }
        task = updated
    }

    /// Polls the selected agent for the current task's state.
    public func refreshStatus() async {
        await serialized { [self] in
            guard let current = task, !current.state.isTerminal, current.generation == generation,
                  let adapter = registry.adapter(current.agentID), adapter.descriptor.capabilities.contains(.status) else { return }
            let state = await adapter.status(of: current)
            guard task?.requestID == current.requestID, let before = task else { return }
            setTaskState(state, for: current)
            guard task != before else { return }
            changed()
        }
    }

    @discardableResult
    public func respond(toApproval approvalID: String, approve: Bool, generation requestGeneration: UInt64, requestID: UUID) async -> Outcome {
        await serialized { [self] in
            guard firstSighting(requestID) else { return .rejected("Already received") }
            guard requestGeneration == generation else { return .rejected("That approval belongs to an earlier selection") }
            if approve, let why = suspendedReason { return .rejected("Paused: \(why)") }
            guard let current = task, case .awaitingApproval(let pending) = current.state, pending.id == approvalID else {
                return .rejected("That approval is no longer current")
            }
            if let expires = pending.expiresAt, now() >= expires { return .rejected("That approval expired") }
            guard let adapter = registry.adapter(current.agentID) else { return .rejected("The agent is gone") }
            do {
                try await adapter.respond(to: pending, of: current, approve: approve)
            } catch {
                return .rejected(error.localizedDescription)
            }
            let state = await adapter.status(of: current)
            setTaskState(state, for: current)
            changed()
            return .ok(approve ? "Approved" : "Rejected")
        }
    }

    // MARK: Lock, lost control, disconnect

    /// Stops new actions and mutes input at once, then cancels any running task.
    /// An availability hold grants no permission to continue an agent task.
    public func suspend(_ reason: String) async {
        await suspendNow(reason).value
    }

    /// Pauses at once (new work is refused from this moment); the returned
    /// task finishes cancelling whatever was running.
    @discardableResult
    public func suspendNow(_ reason: String) -> Task<Void, Never> {
        suspendedReason = reason
        hooks.stopMicrophone()
        hooks.pauseInput()
        changed()
        return Task { @MainActor in
            await serialized { [self] in
                guard let current = task, !current.state.isTerminal else { return }
                let outcome = await stopAndVerify(current)
                if case .unconfirmed(let why) = outcome, phase == .ready {
                    phase = .stopUnconfirmed(reason: why, pending: nil)
                }
                changed()
            }
        }
    }

    /// Back to normal. Nothing that was cancelled resumes on its own.
    public func resume() {
        guard suspendedReason != nil else { return }
        suspendedReason = nil
        changed()
    }

    // MARK: What the phone may do

    public var phaseLabel: String {
        switch phase {
        case .ready: suspendedReason.map { "Paused · \($0)" } ?? (readiness[selected]?.label ?? "Ready")
        case .activating: "Starting \(selectedDescriptor.label)…"
        case .switching(let to): "Switching to \(registry.adapter(to)?.descriptor.label ?? to.rawValue)…"
        case .stopUnconfirmed(let why, _): "Stop unconfirmed · \(why)"
        case .failed(let why): why
        }
    }

    public var allowedActions: Set<AgentAction> {
        var allowed: Set<AgentAction> = [.refresh]
        let caps = selectedDescriptor.capabilities
        let running = task.map { !$0.state.isTerminal } ?? false
        if running, caps.contains(.stop) { allowed.insert(.stop) }
        if case .stopUnconfirmed = phase {
            allowed.insert(.confirmStopped)
            return allowed
        }
        guard suspendedReason == nil else { return allowed }
        switch phase {
        case .ready, .failed: allowed.insert(.select)
        case .activating, .switching, .stopUnconfirmed: return allowed
        }
        guard phase == .ready else { return allowed }
        let ready = readiness[selected]?.isReady ?? false
        if caps.contains(.submitText), ready, !running { allowed.insert(.submitText) }
        if caps.contains(.approvals), case .awaitingApproval? = task?.state { allowed.insert(.approve) }
        if ready, !caps.isDisjoint(with: [.voiceText, .voiceVirtualMic]) { allowed.insert(.voice) }
        if caps.contains(.shortcut) { allowed.insert(.shortcut) }
        if caps.contains(.onScreenPanel) { allowed.insert(.panel) }
        if caps.contains(.openApp) { allowed.insert(.openApp) }
        return allowed
    }

    /// Ready agents other than the selected one, for "try another agent" after a failure.
    /// Choosing one is a fresh selection; nothing is transferred.
    public var fallbacks: [AgentID] {
        let failed: Bool = {
            if case .failed = phase { return true }
            if case .failed? = task?.state { return true }
            return false
        }()
        guard failed else { return [] }
        return registry.orderedChoices(readiness: readiness).filter { $0 != selected && (readiness[$0]?.isReady ?? ($0 == .manual)) }
    }

    public func stateMessage(micRoute: MicRoute) -> AgentStateMessage {
        AgentStateMessage(
            generation: generation, selected: selected,
            choices: registry.orderedChoices(readiness: readiness).compactMap { id in
                registry.adapter(id).map { AgentChoice(descriptor: $0.descriptor, readiness: readiness[id] ?? .checking) }
            },
            phase: phaseLabel, stopUnconfirmed: { if case .stopUnconfirmed = phase { true } else { false } }(),
            task: task, allowed: allowedActions.sorted { $0.rawValue < $1.rawValue }, fallbacks: fallbacks,
            micRoute: micRoute.label)
    }
}
