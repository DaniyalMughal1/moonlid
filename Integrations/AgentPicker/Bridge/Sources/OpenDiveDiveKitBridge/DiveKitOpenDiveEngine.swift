// Moonlid · OpenDive bridge (GPL-3.0, see LICENSE at the repository root).
//
// The real engine behind OpenDiveAgent: DiveKit's Agent, started with
// reviewed text only. Not enabled by default (see OpenDiveVerification in
// Mac/OpenDiveMacSupport.swift). What it uses of DiveKit, and nothing else:
//
//   Agent.start(_:)          one reviewed task (never exec, steer, resume or startVoice)
//   Agent.stop(nil)          cancel, close the provider session, release held input
//   Agent.onPhase            mapped to OpenDivePhase; captions and command lines dropped
//   Agent.onConfirm          relayed to the adapter as a one-shot approval
//   Agent.transportFactory   always set: the key comes only from Moonlid's credential
//                            source, through GatedLiveTransport
//   Executor.pendingOutcome  an approved action may have happened

@preconcurrency import DiveKit
import AgentPickerMac
import AppKit
import Foundation
import SkydiveCore

@MainActor
public final class DiveKitOpenDiveEngine: OpenDiveEngine {
    public typealias MakeTransport = @MainActor (_ key: String, _ model: String, _ system: String) -> any LiveTransport

    public let model: String
    public var handlers = OpenDiveEngineHandlers()
    /// How long the executor must stay silent after a stop before it counts as ended.
    public var quietAfterStop: Duration = .milliseconds(750)
    /// Longest wait for that silence before the stop is reported as unverified.
    public var stopDeadline: Duration = .seconds(3)

    private let credentials: any OpenDiveCredentialSource
    private let scope: @MainActor () -> OpenDiveSettings.ShareScope
    private let checks: MacChecks
    private let makeTransport: MakeTransport
    private var agent: Agent?
    private var run: UInt64?
    private var target: OpenDiveTarget?
    /// Why the gate or the factory refused the current run, reported instead of DiveKit's generic text.
    private var refusal: String?
    private var lastActivity = ContinuousClock.now

    /// `makeTransport` defaults to Gemini Live; tests pass a recording fake.
    public init(model: String = "gemini-4-live", credentials: any OpenDiveCredentialSource,
                scope: @escaping @MainActor () -> OpenDiveSettings.ShareScope, checks: MacChecks? = nil,
                makeTransport: @escaping MakeTransport = { key, model, system in GeminiLive(apiKey: key, model: model, system: system) }) {
        self.model = model
        self.credentials = credentials
        self.scope = scope
        self.checks = checks ?? .live
        self.makeTransport = makeTransport
    }

    // MARK: OpenDiveEngine

    public func blockers() -> [String] {
        var list: [String] = []
        if checks.logLevel() == .debug {
            list.append("OpenDive's debug logging is on (it saves screenshots and full prompts). Turn it off on the Mac first")
        }
        if !checks.accessibilityGranted() { list.append("Allow Accessibility for Moonlid in System Settings") }
        if !checks.screenRecordingGranted() { list.append("Allow Screen Recording for Moonlid in System Settings") }
        return list
    }

    public func start(task: String, run: UInt64, target: OpenDiveTarget) throws {
        guard self.run == nil, agent?.running != true else { throw AgentError.rejected("OpenDive is still working on a task") }
        if let blocker = blockers().first { throw AgentError.notReady(blocker) }
        guard target.pid != ProcessInfo.processInfo.processIdentifier else {
            throw AgentError.rejected("OpenDive can't act on Moonlid itself")
        }
        if let why = TargetCheck.refusal(target, scope: scope(), stage: .beforeStart, checks: checks) {
            throw AgentError.rejected(why)
        }
        guard credentials.hasCredential else { throw AgentError.notReady("Add a Gemini API key on the Mac") }

        let agent = self.agent ?? Agent()
        self.agent = agent
        configure(agent, run: run)
        self.run = run
        self.target = target
        refusal = nil
        lastActivity = .now
        agent.start(task)
    }

    public func stop(run: UInt64) async -> OpenDiveEngineStop {
        guard self.run == run, let agent else { return .ended }
        let approvedMayHaveRun = agent.executor.pendingOutcome
        // Late callbacks from this run are dropped from here on.
        self.run = nil
        target = nil
        let stoppedAt = ContinuousClock.now
        agent.stop(nil)
        // DiveKit has no "the cancelled batch has returned" signal: wait for its
        // executor to go quiet, with nothing held, and say so when it doesn't.
        let deadline = stoppedAt + stopDeadline
        while ContinuousClock.now < deadline {
            let quietSince = max(lastActivity, stoppedAt)
            if !agent.running, !agent.executor.input.holdsAnything, ContinuousClock.now - quietSince >= quietAfterStop { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if approvedMayHaveRun || agent.executor.pendingOutcome {
            return .uncertain("An approved action may already have happened")
        }
        let quiet = ContinuousClock.now - max(lastActivity, stoppedAt) >= quietAfterStop
        guard !agent.running, !agent.executor.input.holdsAnything, quiet else {
            return .uncertain("OpenDive didn't confirm that it stopped")
        }
        return .ended
    }

    public func shutDown() {
        run = nil
        target = nil
        agent?.stop(nil)
    }

    // MARK: Wiring one run

    private func configure(_ agent: Agent, run: UInt64) {
        // Explicit, whatever the host's defaults say.
        agent.settings.model = model
        agent.settings.shareStartingDisplayOnly = true
        agent.settings.shareStartingAppOnly = scope() == .startingAppAndDisplay
        agent.settings.voiceReplies = false
        // Documented CGEvent posting only; the separate pointer uses an undocumented API.
        agent.executor.input.separatePointer = false

        agent.onPhase = { [weak self] phase in MainActor.assumeIsolated { self?.agentReported(phase, run: run) } }
        agent.onConfirm = { [weak self] summary, _, milliseconds in
            guard let self else { return false }
            return await self.confirm(summary, milliseconds: milliseconds, run: run)
        }
        agent.executor.input.onPointer = { [weak self] _ in MainActor.assumeIsolated { self?.lastActivity = .now } }
        agent.executor.input.onPress = { [weak self] _ in MainActor.assumeIsolated { self?.lastActivity = .now } }
        agent.transportFactory = { [weak self] model, system in
            try MainActor.assumeIsolated {
                guard let self else { throw AgentError.rejected("OpenDive was shut down") }
                return try self.transport(model: model, system: system, run: run)
            }
        }
        // Never used by this route.
        agent.onInk = nil
        agent.onHeard = nil
        agent.onLevel = nil
    }

    /// The only place the key is read: after Send, for this run's provider session.
    private func transport(model: String, system: String, run: UInt64) throws -> any LiveTransport {
        guard self.run == run, let target else { throw AgentError.rejected("That task is no longer current") }
        guard model == self.model else {
            refusal = "OpenDive asked for a different model than the one you agreed to"
            throw AgentError.rejected(refusal!)
        }
        guard let credential = credentials.credential() else {
            refusal = "Add a Gemini API key on the Mac"
            throw AgentError.notReady(refusal!)
        }
        let inner = credential.withSecret { makeTransport($0, model, system) }
        let scope = self.scope
        return GatedLiveTransport(inner: inner, gate: { [weak self] in
            guard let self, self.run == run, let agent = self.agent else { return "That task is no longer current" }
            let why = TargetCheck.refusal(target, scope: scope(), stage: .beforeConnect(sharedAppName: agent.sharedAppName),
                                          checks: self.checks)
            if let why { self.refusal = why }
            return why
        }, opened: { [weak self] in
            guard let self, self.run == run else { return }
            self.handlers.phase(run, .connecting)
        })
    }

    private func confirm(_ summary: String, milliseconds: Int, run: UInt64) async -> Bool {
        guard self.run == run else { return false }
        lastActivity = .now
        let answer = await handlers.approval(run, OpenDiveApprovalRequest(summary: summary, timeout: .milliseconds(max(0, milliseconds))))
        return answer && self.run == run
    }

    private func agentReported(_ phase: Agent.Phase, run: UInt64) {
        // Executor status arrives as .acting even after a stop: it's activity, never a result.
        if case .acting = phase { lastActivity = .now }
        guard self.run == run else { return }
        switch phase {
        case .idle, .listening, .said, .connecting:
            // Captions and voice states aren't part of this route. `.connecting` is
            // reported by the gate, once the app and display check passed.
            return
        case .thinking:
            handlers.phase(run, .thinking)
        case .acting:
            // The command line itself stays here.
            handlers.phase(run, .acting)
        case .finished(let summary):
            self.run = nil
            target = nil
            handlers.phase(run, .finished(summary))
        case .failed(let why):
            let unknown = agent?.executor.pendingOutcome ?? false
            let reason = refusal ?? why
            self.run = nil
            target = nil
            handlers.phase(run, .failed(reason, outcomeUnknown: unknown))
        }
    }
}
