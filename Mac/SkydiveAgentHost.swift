// Skydive Remote (personal fork of MeowDisplay v2.2.0, GPL-3.0).
//
// The Mac side of agent selection: Skydive (in ChatGPT on this Mac) or just
// the Mac, and the on-device speech Dictate uses. The phone only ever sends
// agent ids and reviewed text; everything else is decided here, on the Mac.

import AppKit
import Combine
import Foundation
import SkydiveCore
import SkydiveMac

@MainActor
final class SkydiveAgentHost: ObservableObject {
    static let selectedKey = "skydive.agents.selected"
    static let skydiveConfirmedKey = "skydive.agents.skydiveConfirmed"
    /// ChatGPT's Mac app, which hosts Skydive (identity only; nothing else is read).
    static let chatGPTBundleIDs = ["com.openai.chat", "com.openai.codex"]

    // MARK: Published state

    @Published private(set) var snapshot: AgentStateMessage
    @Published var skydiveConfirmed: Bool {
        didSet { defaults.set(skydiveConfirmed, forKey: Self.skydiveConfirmedKey); Task { await refresh() } }
    }
    @Published private(set) var transcriberStatus: OnDeviceTranscriber.Availability
    @Published var problem: String?

    // MARK: Collaborators

    let registry: AgentRegistry
    let coordinator: AgentCoordinator
    let transcriber = OnDeviceTranscriber()
    private(set) var assembler = UtteranceAssembler()
    private let defaults: UserDefaults
    private var statusTimer: Timer?
    /// Loads readiness and the remembered choice; the first start waits for it.
    private var setup: Task<Void, Never>?
    /// Set by SkydiveHost: broadcast the new state to agent-aware phones.
    var onStateChange: (() -> Void)?

    init(defaults: UserDefaults = .standard, hooks: AgentCoordinator.Hooks) {
        self.defaults = defaults
        skydiveConfirmed = defaults.bool(forKey: Self.skydiveConfirmedKey)
        transcriberStatus = transcriber.availability()

        registry = AgentRegistry([ManualDesktopAgent()])
        var hooks = hooks
        let remember = hooks.remember
        hooks.remember = { id in
            defaults.set(id.rawValue, forKey: Self.selectedKey)
            remember(id)
        }
        let remembered = defaults.string(forKey: Self.selectedKey).map(AgentID.init(rawValue:))
        coordinator = AgentCoordinator(registry: registry, initial: .manual, hooks: hooks)
        snapshot = coordinator.stateMessage(micRoute: .refused("—"))

        try? registry.register(SkydiveAgent(
            appInstalled: { Self.chatGPTBundleIDs.contains { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil } },
            ownerConfirmed: { [weak self] in self?.skydiveConfirmed ?? false }))
        coordinator.onChange = { [weak self] in self?.changed() }

        // Choose the starting agent without launching anything. A remembered agent
        // this build no longer has (Freefall, OpenDive, one the owner added) falls back.
        setup = Task { [weak self] in
            guard let self else { return }
            await self.coordinator.refreshReadiness()
            let initial = self.registry.initialChoice(remembered: remembered, readiness: self.coordinator.readiness)
            await self.coordinator.preselect(initial)
            self.changed()
        }
    }

    // MARK: Selection and commands

    var selectedDescriptor: AgentDescriptor { coordinator.selectedDescriptor }

    /// Launch on selection: called once nothing pauses agents (a phone is
    /// here and the Mac is unlocked). Pausing and resuming stay with the caller.
    func startIfNeeded() async {
        await setup?.value
        await coordinator.start()
    }

    func select(_ id: AgentID) async {
        let outcome = await coordinator.select(id)
        if !outcome.isOK { problem = outcome.detail }
    }

    func stopTask() async {
        let outcome = await coordinator.stop()
        if !outcome.isOK { problem = outcome.detail }
    }

    func confirmStopped() async {
        let outcome = await coordinator.confirmStopped()
        if !outcome.isOK { problem = outcome.detail }
    }

    /// The owner's answer from the Mac, to the request shown now.
    func respond(toApproval id: String, approve: Bool) async {
        let outcome = await coordinator.respond(toApproval: id, approve: approve, generation: coordinator.generation, requestID: UUID())
        if !outcome.isOK { problem = outcome.detail }
    }

    /// One phone command. Stopping never needs control; everything that acts does.
    func handle(_ command: AgentCommand, mayControl: Bool) async -> AgentCoordinator.Outcome? {
        let needsControl = "Allow control of this Mac for this phone first"
        switch command {
        case .select(let agent, let seen, let request):
            guard mayControl else { return .rejected(needsControl) }
            return await coordinator.select(agent, seenGeneration: seen, requestID: request)
        case .submit(let agent, let text, let generation, let request):
            guard mayControl else { return .rejected(needsControl) }
            return await coordinator.submit(text: text, requestID: request, generation: generation, agent: agent)
        case .stop(_, let taskID, let generation, let request):
            return await coordinator.stop(generation: generation, taskID: taskID, requestID: request)
        case .confirmStopped(let generation, let request):
            guard mayControl else { return .rejected(needsControl) }
            return await coordinator.confirmStopped(seenGeneration: generation, requestID: request)
        case .approval(let id, let approve, let generation, let request):
            guard mayControl || !approve else { return .rejected(needsControl) }
            return await coordinator.respond(toApproval: id, approve: approve, generation: generation, requestID: request)
        case .openApp:
            return .rejected("That app is no longer offered on this Mac")
        case .refresh:
            await refresh()
            return nil
        }
    }

    func refresh() async {
        transcriberStatus = transcriber.availability()
        await coordinator.refreshReadiness()
        changed()
    }

    /// Lock, lost control or disconnect: cancel the task, stop new actions, mute.
    func suspend(_ reason: String) {
        _ = assembler.abandon(reason)
        coordinator.suspendNow(reason)
    }

    func resume() { coordinator.resume() }

    func hostWillQuit() {
        statusTimer?.invalidate()
        let coordinator = coordinator
        Task { await coordinator.shutDown() }
    }

    func stateMessage(peerKnowsAgents: Bool, focusedTalk: Bool = false) -> AgentStateMessage {
        coordinator.stateMessage(micRoute: micRoute(peerKnowsAgents: peerKnowsAgents, focusedTalk: focusedTalk))
    }

    func micRoute(peerKnowsAgents: Bool, focusedTalk: Bool = false) -> MicRoute {
        MicRoutePolicy.route(selected: coordinator.selectedDescriptor, peerKnowsAgents: peerKnowsAgents,
                             suspended: coordinator.isSuspended, focusedTalk: focusedTalk)
    }

    private func changed() {
        snapshot = coordinator.stateMessage(micRoute: micRoute(peerKnowsAgents: true))
        // Poll the task while it runs.
        let running = coordinator.task.map { !$0.state.isTerminal } ?? false
        if running, statusTimer == nil {
            statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.coordinator.refreshStatus() }
                }
            }
        } else if !running {
            statusTimer?.invalidate()
            statusTimer = nil
        }
        onStateChange?()
    }

    // MARK: Voice for agents that take text

    func beginUtterance(generation: UInt32, mode: TalkMode) -> UtteranceAssembler.Outcome {
        assembler.begin(generation: generation, mode: mode)
    }

    func addUtterance(_ packet: MicPacket) -> Bool { assembler.add(packet) }

    var collectingGeneration: UInt32? { assembler.generation }

    func abandonUtterance(_ why: String) { _ = assembler.abandon(why) }

    /// Finishes a press; a released press is transcribed on this Mac.
    func finishUtterance(generation: UInt32, reason: PhoneMicStop) async -> Result<String, AgentError>? {
        switch assembler.finish(generation: generation, reason: reason) {
        case .nothing: return nil
        case .discarded(let why): return .failure(.rejected(why))
        case .utterance(_, let frames):
            do {
                return .success(try await transcriber.transcribe(frames: frames))
            } catch let error as AgentError {
                return .failure(error)
            } catch {
                return .failure(.rejected(error.localizedDescription))
            }
        }
    }

    /// Dictate: ends the press now (synchronously, so a quick next press can't
    /// take its audio) and hands back what was heard, for transcription.
    func takeUtterance(generation: UInt32, reason: PhoneMicStop) -> UtteranceAssembler.Outcome {
        assembler.finish(generation: generation, reason: reason)
    }

    func allowSpeechRecognition() async {
        _ = await transcriber.requestPermission()
        transcriberStatus = transcriber.availability()
        changed()
    }
}
