// Moonlid · OpenDive adapter (GPL-3.0, see LICENSE at the repository root).
//
// OpenDive behind Moonlid's AgentAdapter contract (SkydiveCore). The phone
// sends reviewed text; this adapter starts exactly one engine run for it,
// owns the task and approval ids, relays one-shot approvals that time out to
// Reject, stops and verifies, and drops anything that arrives for a run it
// no longer tracks. It never resumes, replays or retries.

#if os(macOS)
import Foundation
import SkydiveCore

@MainActor
public final class OpenDiveAgent: AgentAdapter {
    public struct Environment {
        /// The owner's settings, read on every check.
        public var settings: @MainActor () -> OpenDiveSettings
        public var credentials: any OpenDiveCredentialSource
        /// The app and display the task would start from, as the host sees them at Send time.
        public var target: @MainActor () -> OpenDiveTarget?
        public var now: @MainActor () -> Date
        /// Waits before an unanswered approval counts as Reject (tests pass a controllable one).
        public var sleep: @Sendable (Duration) async -> Void

        public init(settings: @escaping @MainActor () -> OpenDiveSettings, credentials: any OpenDiveCredentialSource,
                    target: @escaping @MainActor () -> OpenDiveTarget?, now: @escaping @MainActor () -> Date = Date.init,
                    sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
            self.settings = settings
            self.credentials = credentials
            self.target = target
            self.now = now
            self.sleep = sleep
        }
    }

    private struct Run {
        let number: UInt64
        let taskID: String
        let requestID: UUID
        var state: AgentTaskState
        /// No more engine events are accepted for this run.
        var closed = false
        var stopRequested = false
    }

    private struct PendingApproval {
        let approval: AgentApproval
        let run: UInt64
        let continuation: CheckedContinuation<Bool, Never>
        var timer: Task<Void, Never>?
    }

    /// Longest an approval may wait, whatever the engine asks for.
    public var maxApprovalWait: Duration = .seconds(60)
    /// Longest task text accepted (PromptText already bounds reviewed text; this is a second check).
    public static let maxTaskLength = 2_000

    public let engine: any OpenDiveEngine
    private let env: Environment
    private var run: Run?
    private var runCounter: UInt64 = 0
    private var approvalCounter = 0
    private var pending: PendingApproval?
    private var seenRequests: Set<UUID> = []
    /// Why the last task's outcome is unknown. New tasks wait for the owner.
    public private(set) var outcomeUnknown: String?
    /// Turned off or consent withdrawn on the Mac.
    public private(set) var revoked: String?
    /// Engine callbacks dropped because they belonged to an earlier or closed run.
    public private(set) var staleEventsIgnored = 0
    /// The task's state changed outside a status poll (approval asked or ended, task ended).
    public var onChange: (@MainActor () -> Void)?

    public init(engine: any OpenDiveEngine, environment: Environment) {
        self.engine = engine
        self.env = environment
        engine.handlers = OpenDiveEngineHandlers(
            phase: { [weak self] run, phase in self?.engineReported(run: run, phase) },
            approval: { [weak self] run, request in await self?.engineAsks(run: run, request) ?? false })
    }

    // MARK: AgentAdapter

    public var descriptor: AgentDescriptor {
        var capabilities: AgentCapabilities = [.submitText, .status, .stop, .approvals]
        // Speech only through Moonlid's transcription and review, once the host offers it.
        if env.settings().offersTalk { capabilities.insert(.voiceText) }
        return AgentDescriptor(id: .openDive, label: "OpenDive", kind: .adapter,
                               location: .cloud(provider: "Google", model: engine.model), capabilities: capabilities)
    }

    public func readiness() async -> AgentReadiness {
        if let blocker = setupBlocker() { return blocker }
        if let unknown = outcomeUnknown { return .needsFix("Check the Mac: \(unknown). Then choose OpenDive again") }
        return .ready
    }

    /// The first thing that keeps OpenDive from taking a task. Plain words; never a key or a path.
    private func setupBlocker() -> AgentReadiness? {
        let settings = env.settings()
        if let revoked { return .needsSetup(revoked) }
        guard settings.enabled else { return .needsSetup("Turn on OpenDive on the Mac") }
        guard settings.consent?.covers(model: engine.model, scope: settings.shareScope) == true else {
            return .needsSetup("Review what OpenDive shares, on the Mac")
        }
        guard env.credentials.hasCredential else { return .needsSetup("Add a Gemini API key on the Mac") }
        if let blocker = engine.blockers().first { return .needsFix(blocker) }
        return nil
    }

    /// Selected. Nothing starts and nothing is sent until a reviewed Send.
    public func activate() async throws {
        let settings = env.settings()
        guard settings.enabled else { throw AgentError.notReady("Turn on OpenDive on the Mac first") }
        revoked = nil
    }

    /// Deselected (a switch or app quit). The coordinator stopped the task, or
    /// the owner confirmed it stopped, before this runs.
    public func deactivate() async {
        await invalidate("Switched away from OpenDive")
        run = nil
        outcomeUnknown = nil
    }

    public func submit(text: String, requestID: UUID) async throws -> String? {
        guard seenRequests.insert(requestID).inserted else { throw AgentError.rejected("Already received. Nothing was sent again.") }
        if let current = run, !current.state.isTerminal {
            throw AgentError.rejected("OpenDive is still working on the last task. Stop it first.")
        }
        if let unknown = outcomeUnknown {
            throw AgentError.rejected("Check the Mac first: \(unknown)")
        }
        if let blocker = setupBlocker() { throw AgentError.notReady(blocker.label) }
        let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, task.count <= Self.maxTaskLength else { throw AgentError.rejected("The task text isn't usable") }
        guard let target = env.target() else {
            throw AgentError.rejected("Moonlid couldn't confirm which app and display OpenDive would use. Nothing was sent.")
        }

        runCounter += 1
        let taskID = "opendive-\(runCounter)-\(UUID().uuidString.prefix(8).lowercased())"
        run = Run(number: runCounter, taskID: taskID, requestID: requestID, state: .submitted)
        do {
            try engine.start(task: task, run: runCounter, target: target)
        } catch {
            run?.state = .failed(Self.clip(error.localizedDescription))
            run?.closed = true
            throw AgentError.rejected("OpenDive didn't start: \(Self.clip(error.localizedDescription))")
        }
        return taskID
    }

    public func status(of task: AgentTask) async -> AgentTaskState {
        guard let run, task.taskID == run.taskID else { return .unknown("That task is no longer current") }
        return run.state
    }

    public func stop(_ task: AgentTask) async -> StopOutcome {
        guard let current = run, task.taskID == current.taskID else { return .unconfirmed("That task is no longer current") }
        if current.state.isTerminal { return .confirmed }
        if current.closed, case .unknown(let why) = current.state { return .unconfirmed(why) }
        run?.stopRequested = true
        // Stopping during an approval rejects it.
        resolvePending(approve: false)
        let result = await engine.stop(run: current.number)
        guard run?.number == current.number else { return .unconfirmed("That task is no longer current") }
        run?.closed = true
        switch result {
        case .ended:
            run?.state = .stopped
            onChange?()
            return .confirmed
        case .uncertain(let why):
            run?.state = .unknown(why)
            outcomeUnknown = why
            onChange?()
            return .unconfirmed(why)
        }
    }

    public func respond(to approval: AgentApproval, of task: AgentTask, approve: Bool) async throws {
        guard let waiting = pending, waiting.approval.id == approval.id,
              let current = run, waiting.run == current.number, task.taskID == current.taskID else {
            throw AgentError.rejected("That approval is no longer current")
        }
        if let expires = waiting.approval.expiresAt, env.now() >= expires {
            resolvePending(approve: false)
            throw AgentError.rejected("That approval expired")
        }
        if approve, setupBlocker() != nil {
            resolvePending(approve: false)
            throw AgentError.rejected("OpenDive isn't set up any more. Nothing was approved.")
        }
        resolvePending(approve: approve)
    }

    // MARK: Lock, disconnect, revoke

    /// Cancels the outstanding approval, stops the run, closes the provider
    /// session and drops late results. Nothing resumes on its own afterwards.
    public func invalidate(_ reason: String) async {
        resolvePending(approve: false)
        if let current = run, !current.state.isTerminal, !current.closed {
            run?.stopRequested = true
            let result = await engine.stop(run: current.number)
            if run?.number == current.number {
                run?.closed = true
                switch result {
                case .ended: run?.state = .stopped
                case .uncertain(let why):
                    run?.state = .unknown(why)
                    outcomeUnknown = why
                }
            }
        }
        engine.shutDown()
        onChange?()
    }

    /// The owner turned OpenDive off or withdrew consent on the Mac.
    public func revoke(_ reason: String) async {
        revoked = reason
        await invalidate(reason)
    }

    /// The owner checked the Mac after an unconfirmed stop (the Mac's own button).
    public func ownerCheckedOutcome() {
        guard run.map({ $0.state.isTerminal || $0.closed }) ?? true else { return }
        outcomeUnknown = nil
        if let current = run, case .unknown = current.state { run?.state = .stopped }
        onChange?()
    }

    /// Resolves an approval whose time is up by the clock (the host may call it on wake).
    public func expireApprovals() {
        guard let waiting = pending, let expires = waiting.approval.expiresAt, env.now() >= expires else { return }
        resolvePending(approve: false)
    }

    /// The approval's own timer: its wait is over, whatever the wall clock says
    /// (a clock set back must not keep an approval open).
    private func approvalTimedOut(_ id: String) {
        guard pending?.approval.id == id else { return }
        resolvePending(approve: false)
    }

    public var pendingApproval: AgentApproval? { pending?.approval }

    // MARK: Engine callbacks

    private func engineReported(run number: UInt64, _ phase: OpenDivePhase) {
        guard var current = run, current.number == number, !current.closed else {
            staleEventsIgnored += 1
            return
        }
        let waiting: Bool = if case .awaitingApproval = current.state { true } else { false }
        switch phase {
        case .connecting:
            current.state = .running("Connecting to Google")
        case .thinking:
            if !waiting { current.state = .running("Thinking") }
        case .acting:
            if !waiting { current.state = .running("Acting on your Mac") }
        case .finished(let summary):
            current.state = .completed(Self.clip(summary))
            current.closed = true
        case .failed(let why, let unknown):
            // A stop in progress decides the final state itself.
            guard !current.stopRequested else { return }
            current.closed = true
            if unknown {
                current.state = .unknown(Self.clip(why))
                outcomeUnknown = Self.clip(why)
            } else {
                current.state = .failed(Self.clip(why))
            }
        }
        run = current
        if current.closed { resolvePending(approve: false) }
        onChange?()
    }

    private func engineAsks(run number: UInt64, _ request: OpenDiveApprovalRequest) async -> Bool {
        guard let current = run, current.number == number, !current.closed, !current.stopRequested,
              setupBlocker() == nil else {
            staleEventsIgnored += 1
            return false
        }
        // One at a time; a second request while one waits is refused.
        guard pending == nil else { return false }
        approvalCounter += 1
        let wait = min(request.timeout, maxApprovalWait)
        let approval = AgentApproval(id: "\(current.taskID)-a\(approvalCounter)", summary: Self.clip(request.summary, 160),
                                     expiresAt: env.now().addingTimeInterval(Self.seconds(wait)))
        run?.state = .awaitingApproval(approval)
        let sleep = env.sleep
        let answer = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            pending = PendingApproval(approval: approval, run: number, continuation: continuation)
            pending?.timer = Task { @MainActor [weak self] in
                await sleep(wait)
                guard !Task.isCancelled else { return }
                self?.approvalTimedOut(approval.id)
            }
            onChange?()
        }
        return answer
    }

    /// Exactly once per approval, whoever gets there first.
    private func resolvePending(approve: Bool) {
        guard let waiting = pending else { return }
        pending = nil
        waiting.timer?.cancel()
        if var current = run, current.number == waiting.run, case .awaitingApproval = current.state, !current.closed {
            current.state = .running(approve ? "Approved once" : "Not approved")
            run = current
        }
        waiting.continuation.resume(returning: approve)
        onChange?()
    }

    // MARK: Helpers

    static func clip(_ text: String, _ limit: Int = 200) -> String {
        let flat = text.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count <= limit ? flat : String(flat.prefix(limit - 1)) + "…"
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
#endif
