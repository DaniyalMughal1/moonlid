import Foundation

/// The phone's view of agent selection. The Mac is authoritative: this only
/// renders what the last state message allows and builds commands bound to
/// the generation it showed. Nothing here retries or forwards on its own.
public struct PhoneAgentState: Equatable, Sendable {
    public enum Change: Equatable, Sendable {
        case none
        /// A different agent or a fresh selection: clear drafts and stop talking.
        case agentChanged
    }

    public private(set) var state: AgentStateMessage?
    /// The last state is from before the connection dropped.
    public private(set) var stale = false
    /// Speech transcribed on the Mac, for review. Never sent without a tap.
    public private(set) var transcript: String?

    public init() {}

    public var selected: AgentChoice? { state?.selectedChoice }

    public mutating func receive(_ message: AgentStateMessage) -> Change {
        let previous = state
        state = message
        stale = false
        guard let previous, previous.generation == message.generation, previous.selected == message.selected else {
            transcript = nil
            return previous == nil ? .none : .agentChanged
        }
        return .none
    }

    /// Accepted only for the agent selection it was spoken to.
    @discardableResult
    public mutating func receiveTranscript(generation: UInt64, text: String) -> Bool {
        guard let state, !stale, state.generation == generation else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        transcript = trimmed
        return true
    }

    public mutating func takeTranscript() -> String? {
        defer { transcript = nil }
        return transcript
    }

    public mutating func connectionLost() {
        stale = state != nil
        transcript = nil
    }

    public func allows(_ action: AgentAction) -> Bool {
        guard let state, !stale else { return false }
        return state.allows(action)
    }

    // MARK: Commands (nil when the Mac's last state doesn't allow it)

    /// Another agent, or the selected one again while it isn't ready (the Mac
    /// then restarts it with the owner's current settings).
    public func select(_ id: AgentID, requestID: UUID = UUID()) -> AgentCommand? {
        guard let state, allows(.select), let choice = state.choices.first(where: { $0.descriptor.id == id }) else { return nil }
        if id == state.selected, choice.readiness.isReady { return nil }
        return .select(agent: id, seenGeneration: state.generation, requestID: requestID)
    }

    public func submit(_ text: String, requestID: UUID = UUID()) -> AgentCommand? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let state, allows(.submitText), !trimmed.isEmpty else { return nil }
        return .submit(agent: state.selected, text: trimmed, generation: state.generation, requestID: requestID)
    }

    public func stop(requestID: UUID = UUID()) -> AgentCommand? {
        guard let state, allows(.stop) else { return nil }
        return .stop(agent: state.selected, taskID: state.task?.taskID, generation: state.generation, requestID: requestID)
    }

    public func confirmStopped(requestID: UUID = UUID()) -> AgentCommand? {
        guard let state, allows(.confirmStopped) else { return nil }
        return .confirmStopped(generation: state.generation, requestID: requestID)
    }

    public func respond(approve: Bool, requestID: UUID = UUID()) -> AgentCommand? {
        guard let state, allows(.approve), case .awaitingApproval(let approval)? = state.task?.state else { return nil }
        return .approval(approvalID: approval.id, approve: approve, generation: state.generation, requestID: requestID)
    }

    public func openApp(requestID: UUID = UUID()) -> AgentCommand? {
        guard let state, allows(.openApp) else { return nil }
        return .openApp(agent: state.selected, generation: state.generation, requestID: requestID)
    }

    /// The selected agent takes text requests (Freefall, added agents): the
    /// tray offers "Send to …" instead of typing into the focused app.
    public var sendsToAgent: Bool { selected?.descriptor.capabilities.contains(.submitText) == true }

    /// Skydive's shortcut: always on a Mac without agents (the original tray),
    /// otherwise only while Skydive is the selected agent.
    public var showsShortcut: Bool { state == nil || allows(.shortcut) }

    /// Speech goes to text on the Mac for review (hold to talk only).
    public var talksAsText: Bool { state?.micRoute == MicRoute.localTranscription.label }

    // MARK: What the tray says (plain words, never more than the Mac saw)

    /// The task's line. A dry run's preview and a text-only reply say plainly
    /// that nothing was done on the Mac.
    public var taskLine: String? {
        guard let task = state?.task else { return nil }
        if task.reply != nil, task.state.isTerminal { return "Text reply ready. Nothing was done on your Mac." }
        if task.preview != nil, case .completed = task.state { return "Dry run finished. Nothing was run on your Mac." }
        return task.state.label
    }

    /// How a stop stands. "Stopped" appears only in the task line, and only
    /// once the Mac saw the task end or the owner confirmed it.
    public var stopLine: String? {
        guard let state else { return nil }
        if state.stopUnconfirmed { return "Stop sent. Check the screen." }
        if let selected, selected.descriptor.capabilities.contains(.onScreenPanel) {
            return "Stop \(selected.descriptor.label) with its own Stop on the Mac screen. This phone can't see whether it stopped."
        }
        return nil
    }

    /// The selected agent is stopped on screen (Skydive's own Stop), not from here.
    public var stopsOnScreen: Bool { selected?.descriptor.capabilities.contains(.onScreenPanel) == true }
}
