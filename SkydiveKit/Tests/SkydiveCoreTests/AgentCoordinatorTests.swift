import Foundation
import Testing
@testable import SkydiveCore

/// A scriptable agent for switching tests.
@MainActor
final class FakeAgent: AgentAdapter {
    enum StopBehavior { case terminates, confirmsImmediately, neverEnds }

    var descriptor: AgentDescriptor
    var ready: AgentReadiness = .ready
    var activationError: AgentError?
    var submitError: AgentError?
    var stopBehavior: StopBehavior = .terminates
    var state: AgentTaskState = .running(nil)
    /// Display-only detail the agent reports (a preview, a text reply).
    var extras: AgentTaskExtras = .none
    /// When set, `submit` waits here until resumed (to test serialization).
    var submitGate: CheckedContinuation<Void, Never>?
    var holdSubmits = false
    /// What `readiness()` reports once the agent has been (re)started.
    var readyAfterActivation: AgentReadiness?

    private(set) var activations = 0
    private(set) var deactivations = 0
    private(set) var submitted: [String] = []
    private(set) var stops = 0
    private(set) var approvals: [(String, Bool)] = []

    init(_ id: AgentID, caps: AgentCapabilities = [.submitText, .status, .stop], kind: AgentKind = .adapter) {
        descriptor = AgentDescriptor(id: id, label: id.rawValue.capitalized, kind: kind, location: .thisMac, capabilities: caps)
    }

    func readiness() async -> AgentReadiness { ready }
    func activate() async throws {
        activations += 1
        if let activationError { throw activationError }
        if let readyAfterActivation { ready = readyAfterActivation }
    }
    func deactivate() async { deactivations += 1 }

    func submit(text: String, requestID: UUID) async throws -> String? {
        if holdSubmits { await withCheckedContinuation { submitGate = $0 } }
        if let submitError { throw submitError }
        submitted.append(text)
        state = .running(nil)
        return "task-\(submitted.count)"
    }

    func status(of task: AgentTask) async -> AgentTaskState { state }

    func stop(_ task: AgentTask) async -> StopOutcome {
        stops += 1
        switch stopBehavior {
        case .terminates:
            state = .stopped
            return .unconfirmed("sent")
        case .confirmsImmediately:
            state = .stopped
            return .confirmed
        case .neverEnds:
            return .unconfirmed("no terminal state")
        }
    }

    func respond(to approval: AgentApproval, of task: AgentTask, approve: Bool) async throws {
        approvals.append((approval.id, approve))
        state = approve ? .running("approved") : .stopped
    }

    func extras(of task: AgentTask) -> AgentTaskExtras { extras }

    func releaseSubmit() {
        submitGate?.resume()
        submitGate = nil
    }
}

@MainActor
private final class HookLog {
    var events: [String] = []
    var remembered: AgentID?
    var hooks: AgentCoordinator.Hooks {
        AgentCoordinator.Hooks(pauseInput: { self.events.append("pause") }, stopMicrophone: { self.events.append("mic") },
                               clearDrafts: { self.events.append("drafts") }, remember: { self.remembered = $0 })
    }
}

@MainActor
private func makeCoordinator(_ agents: [FakeAgent], initial: AgentID, log: HookLog = HookLog(), clock: @escaping () -> Date = Date.init) async -> AgentCoordinator {
    let registry = AgentRegistry([ManualDesktopAgent()] + agents)
    let c = AgentCoordinator(registry: registry, initial: initial, hooks: log.hooks, now: clock, sleep: { _ in })
    c.stopTimeout = .seconds(2)
    c.pollInterval = .milliseconds(500)
    await c.start()
    await c.refreshReadiness()
    return c
}

@Suite("Agent registry")
@MainActor
struct AgentRegistryTests {
    @Test func manualIsAlwaysPresentAndCannotBeRemoved() {
        let registry = AgentRegistry([])
        #expect(registry.order == [.manual])
        registry.unregister(.manual)
        #expect(registry.adapter(.manual) != nil)
    }

    @Test func duplicateAndMalformedIDsAreRefused() throws {
        let registry = AgentRegistry()
        try registry.register(FakeAgent("fixture.local"))
        #expect(throws: AgentError.self) { try registry.register(FakeAgent("fixture.local")) }
        #expect(throws: AgentError.self) { try registry.register(FakeAgent("Bad ID/../x")) }
        #expect(registry.order == [.manual, "fixture.local"])
    }

    @Test func freefallComesFirstOnlyWhenSkydiveIsUnavailable() {
        let registry = AgentRegistry([ManualDesktopAgent(), FakeAgent(.skydive, kind: .skydive), FakeAgent(.freefall, kind: .freefall)])
        let noApp: [AgentID: AgentReadiness] = [.skydive: .unavailable("ChatGPT isn't installed on this Mac")]
        #expect(registry.orderedChoices(readiness: [.skydive: .ready]) == [.skydive, .freefall, .manual])
        // Installed but not yet confirmed by the owner: Skydive still comes first.
        #expect(registry.orderedChoices(readiness: [.skydive: .needsSetup("x")]) == [.skydive, .freefall, .manual])
        #expect(registry.orderedChoices(readiness: noApp) == [.freefall, .skydive, .manual])
        #expect(registry.initialChoice(remembered: nil, readiness: noApp) == .freefall)
        #expect(registry.initialChoice(remembered: nil, readiness: [.skydive: .ready]) == .skydive)
        #expect(registry.initialChoice(remembered: nil, readiness: [.skydive: .needsSetup("Open Skydive and confirm its panel works"),
                                                                    .freefall: .needsSetup("Needs model")]) == .skydive)
        #expect(registry.initialChoice(remembered: "gone.agent", readiness: noApp) == .freefall)
        #expect(registry.initialChoice(remembered: .manual, readiness: [.skydive: .ready]) == .manual)
        #expect(registry.initialChoice(remembered: nil, readiness: noApp.merging([.freefall: .needsSetup("Needs model")]) { a, _ in a }) == .freefall)
        #expect(registry.initialChoice(remembered: nil, readiness: noApp.merging([.freefall: .unavailable("not in this build")]) { a, _ in a }) == .manual)

        // Without Skydive registered at all, Freefall leads.
        let noSkydive = AgentRegistry([ManualDesktopAgent(), FakeAgent(.freefall, kind: .freefall)])
        #expect(noSkydive.orderedChoices(readiness: [:]) == [.freefall, .manual])
        #expect(noSkydive.initialChoice(remembered: nil, readiness: [:]) == .freefall)
    }
}

@Suite("Agent switching")
@MainActor
struct AgentSwitchingTests {
    @Test func selectingAnotherAgentBumpsGenerationAndRunsHooks() async {
        let a = FakeAgent("agent.a"), b = FakeAgent("agent.b")
        let log = HookLog()
        let c = await makeCoordinator([a, b], initial: "agent.a", log: log)
        #expect(a.activations == 1)
        let g = c.generation
        let result = await c.select("agent.b", seenGeneration: g, requestID: UUID())
        #expect(result.isOK)
        #expect(c.selected == "agent.b")
        #expect(c.generation == g + 1)
        #expect(a.deactivations == 1)
        #expect(b.activations == 1)
        #expect(log.events == ["pause", "mic", "drafts"])
        #expect(log.remembered == "agent.b")
    }

    @Test func aSelectionFromAnOutOfDateListIsRefused() async {
        let a = FakeAgent("agent.a"), b = FakeAgent("agent.b")
        let c = await makeCoordinator([a, b], initial: "agent.a")
        let result = await c.select("agent.b", seenGeneration: c.generation - 1, requestID: UUID())
        #expect(!result.isOK)
        #expect(c.selected == "agent.a")
        #expect(await c.select("no.such.agent").isOK == false)
    }

    @Test func switchingStopsTheRunningTaskAndWaitsForATerminalState() async {
        let a = FakeAgent("agent.a"), b = FakeAgent("agent.b")
        let c = await makeCoordinator([a, b], initial: "agent.a")
        #expect(await c.submit(text: "type 1 to 20", requestID: UUID(), generation: c.generation, agent: "agent.a").isOK)
        #expect(c.task?.taskID == "task-1")
        let result = await c.select("agent.b")
        #expect(result.isOK)
        #expect(a.stops == 1)
        #expect(c.task == nil)
        #expect(c.selected == "agent.b")
    }

    @Test func anUnconfirmedStopBlocksTheNextAgentUntilTheOwnerConfirms() async {
        let a = FakeAgent("agent.a"), b = FakeAgent("agent.b")
        a.stopBehavior = .neverEnds
        let c = await makeCoordinator([a, b], initial: "agent.a")
        let g = c.generation
        #expect(await c.submit(text: "long task", requestID: UUID(), generation: g, agent: "agent.a").isOK)

        let result = await c.select("agent.b")
        #expect(!result.isOK)
        #expect(result.detail.contains("Stop unconfirmed"))
        #expect(c.selected == "agent.a")
        #expect(b.activations == 0)
        #expect(c.stateMessage(micRoute: .virtualMic).stopUnconfirmed)
        #expect(c.allowedActions.contains(.confirmStopped))
        #expect(!c.allowedActions.contains(.select))
        #expect(!c.allowedActions.contains(.submitText))
        // Nothing new starts meanwhile.
        #expect(await c.select("agent.b").isOK == false)
        #expect(await c.submit(text: "another", requestID: UUID(), generation: g, agent: "agent.a").isOK == false)

        let confirmed = await c.confirmStopped(seenGeneration: g, requestID: UUID())
        #expect(confirmed.isOK)
        #expect(c.selected == "agent.b")
        #expect(a.deactivations == 1)
        #expect(b.activations == 1)
        #expect(a.submitted == ["long task"])
    }

    @Test func lateAndDuplicateMessagesAreRejected() async {
        let a = FakeAgent("agent.a"), b = FakeAgent("agent.b")
        a.stopBehavior = .confirmsImmediately
        let c = await makeCoordinator([a, b], initial: "agent.a")
        let old = c.generation
        let request = UUID()
        #expect(await c.submit(text: "first", requestID: request, generation: old, agent: "agent.a").isOK)
        // Same request again (a reconnect replay): nothing is sent twice.
        #expect(await c.submit(text: "first", requestID: request, generation: old, agent: "agent.a").isOK == false)
        #expect(a.submitted == ["first"])

        #expect(await c.select("agent.b").isOK)
        // A late submit or stop for the old selection never reaches the new agent.
        #expect(await c.submit(text: "late", requestID: UUID(), generation: old, agent: "agent.a").isOK == false)
        #expect(await c.submit(text: "late", requestID: UUID(), generation: old, agent: "agent.b").isOK == false)
        #expect(await c.stop(generation: old, requestID: UUID()).isOK == false)
        #expect(b.submitted.isEmpty)
        #expect(a.submitted == ["first"])
    }

    @Test func aFailedSubmissionIsNeverRetriedOrForwarded() async {
        let a = FakeAgent("agent.a"), b = FakeAgent("agent.b")
        a.submitError = .transport("service went away")
        let c = await makeCoordinator([a, b], initial: "agent.a")
        let result = await c.submit(text: "do it", requestID: UUID(), generation: c.generation, agent: "agent.a")
        #expect(!result.isOK)
        #expect(c.task?.state == .failed("service went away"))
        #expect(b.submitted.isEmpty)
        #expect(c.selected == "agent.a")
        // A fallback is offered, but choosing it is a fresh selection that transfers nothing.
        #expect(c.fallbacks.contains("agent.b"))
        #expect(await c.select("agent.b").isOK)
        #expect(b.submitted.isEmpty)
        #expect(c.task == nil)
    }

    @Test func anAgentThatFailsToStartIsReportedWithFallbacks() async {
        let a = FakeAgent("agent.a"), b = FakeAgent("agent.b")
        b.activationError = .notReady("executor missing")
        let c = await makeCoordinator([a, b], initial: "agent.a")
        let result = await c.select("agent.b")
        #expect(!result.isOK)
        #expect(c.selected == "agent.b")
        #expect(c.phaseLabel.contains("executor missing"))
        #expect(c.fallbacks.contains("agent.a"))
        #expect(c.fallbacks.contains(.manual))
        #expect(c.allowedActions.contains(.select))
        #expect(!c.allowedActions.contains(.submitText))
    }

    @Test func submissionsAreSerializedSoOnlyOneTaskStarts() async {
        let a = FakeAgent("agent.a")
        a.holdSubmits = true
        let c = await makeCoordinator([a], initial: "agent.a")
        let g = c.generation
        let first = Task { await c.submit(text: "one", requestID: UUID(), generation: g, agent: "agent.a") }
        let second = Task { await c.submit(text: "two", requestID: UUID(), generation: g, agent: "agent.a") }
        while a.submitGate == nil { await Task.yield() }
        a.holdSubmits = false
        a.releaseSubmit()
        #expect(await first.value.isOK)
        let secondResult = await second.value
        #expect(!secondResult.isOK)
        #expect(secondResult.detail.contains("still running"))
        #expect(a.submitted == ["one"])
    }

    @Test func aSwitchRequestedDuringASubmissionWaitsForIt() async {
        let a = FakeAgent("agent.a"), b = FakeAgent("agent.b")
        a.holdSubmits = true
        let c = await makeCoordinator([a, b], initial: "agent.a")
        let g = c.generation
        let submit = Task { await c.submit(text: "one", requestID: UUID(), generation: g, agent: "agent.a") }
        while a.submitGate == nil { await Task.yield() }
        let switching = Task { await c.select("agent.b") }
        await Task.yield()
        #expect(c.selected == "agent.a")
        a.holdSubmits = false
        a.releaseSubmit()
        #expect(await submit.value.isOK)
        #expect(await switching.value.isOK)
        #expect(a.stops == 1)
        #expect(c.selected == "agent.b")
    }

    @Test func textIsReviewedBeforeItReachesAnAgent() async {
        let a = FakeAgent("agent.a")
        let c = await makeCoordinator([a], initial: "agent.a")
        let result = await c.submit(text: "line one\nline two", requestID: UUID(), generation: c.generation, agent: "agent.a")
        #expect(!result.isOK)
        #expect(a.submitted.isEmpty)
    }

    @Test func notReadyAndUnsupportedAgentsTakeNoTasks() async {
        let a = FakeAgent("agent.a")
        a.ready = .needsSetup("Needs model")
        let ui = FakeAgent("ui.only", caps: [.openApp], kind: .appProfile)
        let c = await makeCoordinator([a, ui], initial: "agent.a")
        let notReady = await c.submit(text: "x", requestID: UUID(), generation: c.generation, agent: "agent.a")
        #expect(notReady.detail == "Needs model")
        #expect(await c.select("ui.only").isOK)
        let unsupported = await c.submit(text: "x", requestID: UUID(), generation: c.generation, agent: "ui.only")
        #expect(!unsupported.isOK)
        #expect(c.allowedActions == [.select, .openApp, .refresh])
    }
}

@Suite("Agent approvals and suspension")
@MainActor
struct AgentApprovalTests {
    @Test func approvalsMustBeCurrentAndUnexpired() async {
        var now = Date(timeIntervalSince1970: 1_000)
        let a = FakeAgent("agent.a", caps: [.submitText, .status, .stop, .approvals])
        let c = await makeCoordinator([a], initial: "agent.a", clock: { now })
        let g = c.generation
        #expect(await c.submit(text: "delete the draft", requestID: UUID(), generation: g, agent: "agent.a").isOK)
        a.state = .awaitingApproval(AgentApproval(id: "ap-1", summary: "Move to Trash", expiresAt: now.addingTimeInterval(30)))
        await c.refreshStatus()
        #expect(c.allowedActions.contains(.approve))

        #expect(await c.respond(toApproval: "ap-0", approve: true, generation: g, requestID: UUID()).isOK == false)
        #expect(await c.respond(toApproval: "ap-1", approve: true, generation: g + 1, requestID: UUID()).isOK == false)
        now = now.addingTimeInterval(31)
        #expect(await c.respond(toApproval: "ap-1", approve: true, generation: g, requestID: UUID()).detail == "That approval expired")
        #expect(a.approvals.isEmpty)

        now = now.addingTimeInterval(-10)
        let reject = UUID()
        #expect(await c.respond(toApproval: "ap-1", approve: false, generation: g, requestID: reject).isOK)
        #expect(await c.respond(toApproval: "ap-1", approve: false, generation: g, requestID: reject).isOK == false)
        #expect(a.approvals.count == 1)
        #expect(c.task?.state == .stopped)
    }

    @Test func lockCancelsTheTaskMutesInputAndNothingResumesByItself() async {
        let a = FakeAgent("agent.a")
        let log = HookLog()
        let c = await makeCoordinator([a], initial: "agent.a", log: log)
        #expect(await c.submit(text: "task", requestID: UUID(), generation: c.generation, agent: "agent.a").isOK)
        await c.suspend("Mac locked")
        #expect(a.stops == 1)
        #expect(c.task?.state == .stopped)
        #expect(log.events.prefix(2) == ["mic", "pause"])
        #expect(await c.submit(text: "more", requestID: UUID(), generation: c.generation, agent: "agent.a").isOK == false)
        #expect(!c.allowedActions.contains(.voice))
        c.resume()
        #expect(a.submitted == ["task"])
        #expect(await c.submit(text: "more", requestID: UUID(), generation: c.generation, agent: "agent.a").isOK)
    }

    @Test func aPauseTakesEffectBeforeItsCancellationFinishes() async {
        let a = FakeAgent("agent.a")
        let c = await makeCoordinator([a], initial: "agent.a")
        #expect(await c.submit(text: "task", requestID: UUID(), generation: c.generation, agent: "agent.a").isOK)
        let cancelling = c.suspendNow("Mac locked")
        #expect(c.isSuspended)
        #expect(!c.allowedActions.contains(.submitText))
        c.resume()
        await cancelling.value
        #expect(!c.isSuspended)
        #expect(c.task?.state == .stopped, "a pause still cancels the task it interrupted")
    }

    @Test func whilePausedOnlyTheMacOwnerMaySwitch() async {
        let a = FakeAgent("agent.a")
        let c = await makeCoordinator([a], initial: "agent.a")
        await c.suspend("Phone disconnected")
        #expect(await c.select(.manual, seenGeneration: c.generation, requestID: UUID()).isOK == false)
        #expect(c.selected == "agent.a")
        #expect(await c.select(.manual).isOK)
        #expect(c.selected == .manual)
        #expect(a.deactivations == 1)
    }

    @Test func preselectLaunchesNothingUntilStart() async {
        let a = FakeAgent("agent.a")
        let c = AgentCoordinator(registry: AgentRegistry([ManualDesktopAgent(), a]), initial: .manual, sleep: { _ in })
        await c.preselect("agent.a")
        #expect(c.selected == "agent.a")
        #expect(a.activations == 0)
        await c.start()
        await c.start()
        #expect(a.activations == 1)
        await c.shutDown()
        #expect(a.deactivations == 1)
        #expect(!c.started)
    }

    @Test func aUIOnlyAgentReportsUnknownWhenItCannotStop() async {
        let skydive = FakeAgent(.skydive, caps: [.onScreenPanel, .shortcut, .voiceVirtualMic], kind: .skydive)
        let c = await makeCoordinator([skydive], initial: .skydive)
        #expect(await c.stop(requestID: UUID()).detail.contains("own Stop"))
        #expect(c.allowedActions == [.select, .voice, .shortcut, .panel, .refresh])
    }
}

@Suite("Microphone routing per agent")
struct MicRoutePolicyTests {
    let skydive = AgentDescriptor(id: .skydive, label: "Skydive", kind: .skydive, location: .macApp("ChatGPT"), capabilities: [.voiceVirtualMic, .onScreenPanel])
    let freefall = AgentDescriptor(id: .freefall, label: "Freefall", kind: .freefall, location: .thisMac, capabilities: [.submitText, .voiceText])
    let manual = AgentDescriptor(id: .manual, label: "Manual desktop", kind: .manual, location: .none, capabilities: [])

    @Test func anOlderPhoneOnlyEverFeedsTheVirtualMicrophone() {
        #expect(MicRoutePolicy.route(selected: skydive, peerKnowsAgents: false, suspended: false) == .virtualMic)
        #expect(MicRoutePolicy.route(selected: manual, peerKnowsAgents: false, suspended: false) == .virtualMic)
        if case .refused = MicRoutePolicy.route(selected: freefall, peerKnowsAgents: false, suspended: false) {} else {
            Issue.record("an older phone must not talk to Freefall")
        }
    }

    @Test func eachAgentGetsItsOwnVoicePath() {
        #expect(MicRoutePolicy.route(selected: skydive, peerKnowsAgents: true, suspended: false) == .virtualMic)
        #expect(MicRoutePolicy.route(selected: freefall, peerKnowsAgents: true, suspended: false) == .localTranscription)
        if case .refused = MicRoutePolicy.route(selected: manual, peerKnowsAgents: true, suspended: false) {} else {
            Issue.record("manual desktop takes no speech from an agent-aware phone")
        }
        if case .refused = MicRoutePolicy.route(selected: skydive, peerKnowsAgents: true, suspended: true) {} else {
            Issue.record("no speech while suspended")
        }
    }
}

@Suite("Agent wire messages")
@MainActor
struct AgentWireTests {
    @Test func stateAndCommandsRoundTrip() async throws {
        let a = FakeAgent("fixture.local")
        let c = await makeCoordinator([a], initial: "fixture.local")
        #expect(await c.submit(text: "pine47 ✓", requestID: UUID(), generation: c.generation, agent: "fixture.local").isOK)
        let state = c.stateMessage(micRoute: .localTranscription)
        // Dates travel as whole milliseconds; everything else must come back exactly.
        guard case .agentState(var back) = try SkydiveControl.decode(SkydiveControl.agentState(state).encoded()) else {
            Issue.record("wrong case")
            return
        }
        let sent = try #require(state.task?.submittedAt)
        #expect(abs(try #require(back.task?.submittedAt).timeIntervalSince(sent)) < 0.001)
        back.task?.submittedAt = sent
        #expect(back == state)
        #expect(state.selectedChoice?.descriptor.id == "fixture.local")
        #expect(state.allows(.stop))

        let commands: [AgentCommand] = [
            .select(agent: .freefall, seenGeneration: 3, requestID: UUID()),
            .submit(agent: .freefall, text: "pine47", generation: 3, requestID: UUID()),
            .stop(agent: .freefall, taskID: "t-1", generation: 3, requestID: UUID()),
            .confirmStopped(generation: 3, requestID: UUID()),
            .approval(approvalID: "ap", approve: false, generation: 3, requestID: UUID()),
            .refresh,
        ]
        for command in commands {
            #expect(try SkydiveControl.decode(SkydiveControl.agentCommand(command).encoded()) == .agentCommand(command))
        }
    }

    @Test func agentMessagesAreAnOptionalFeature() {
        let oldPhone = SkydiveHello(features: [.powerStatus, .availabilityControl, .micStream])
        #expect(!SkydiveFeatures.negotiate(local: .all, remote: oldPhone).contains(.agents))
        #expect(SkydiveFeatures.negotiate(local: .all, remote: SkydiveHello(features: .all)).contains(.agents))
    }
}

@Suite("Previews, text replies and the safety rules around them")
@MainActor
struct AgentPreviewAndSafetyTests {
    let preview = AgentPreview(proposal: "Click Send in Mail", model: "qwen3-vl:4b-instruct", lockedBecause: "Live stays off")
    let reply = AgentTextReply(text: "Paris.", model: "qwen3-vl:4b-instruct")

    @Test func aPreviewAndATextReplyReachThePhoneAsDisplayOnly() async throws {
        let a = FakeAgent(.freefall, kind: .freefall)
        let c = await makeCoordinator([a], initial: .freefall)
        #expect(await c.submit(text: "send the draft", requestID: UUID(), generation: c.generation, agent: .freefall).isOK)
        a.state = .completed("Click Send in Mail")
        a.extras = AgentTaskExtras(preview: preview)
        await c.refreshStatus()
        #expect(c.task?.preview == preview)
        #expect(c.task?.reply == nil)
        let message = c.stateMessage(micRoute: .localTranscription)
        #expect(message.version == 2)
        guard case .agentState(var back) = try SkydiveControl.decode(SkydiveControl.agentState(message).encoded()) else {
            Issue.record("wrong case")
            return
        }
        back.task?.submittedAt = try #require(message.task?.submittedAt)
        #expect(back.task?.preview == preview)
        // A preview offers nothing to run: no approve, no new action.
        #expect(!message.allows(.approve))
        #expect(a.submitted == ["send the draft"])

        // A text reply arrives the same way.
        #expect(await c.submit(text: "capital of France?", requestID: UUID(), generation: c.generation, agent: .freefall).isOK)
        a.state = .completed("Text reply ready")
        a.extras = AgentTaskExtras(reply: reply)
        await c.refreshStatus()
        #expect(c.task?.reply == reply)
        #expect(c.task?.preview == nil)
    }

    @Test func olderPeersReadTheNewMessageAndNewPhonesReadOldOnes() throws {
        struct V1Task: Decodable { var requestID: UUID; var taskID: String?; var state: AgentTaskState }
        struct V1State: Decodable { var generation: UInt64; var selected: AgentID; var phase: String; var task: V1Task? }
        let task = AgentTask(requestID: UUID(), taskID: "4", agentID: .freefall, generation: 2, state: .completed("Click Send"),
                             submittedAt: Date(timeIntervalSince1970: 1_800_000_000), preview: preview, reply: reply)
        let message = AgentStateMessage(generation: 2, selected: .freefall, choices: [], phase: "Ready", stopUnconfirmed: false,
                                        task: task, allowed: [.refresh], fallbacks: [], micRoute: "Transcribed on this Mac")
        let data = try JSONEncoder().encode(message)
        let old = try JSONDecoder().decode(V1State.self, from: data)
        #expect(old.task?.taskID == "4" && old.task?.state == .completed("Click Send"))

        // A message from a Mac that predates version 2 has none of the new keys.
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["version"] = nil
        var oldTask = try #require(object["task"] as? [String: Any])
        oldTask["preview"] = nil
        oldTask["reply"] = nil
        object["task"] = oldTask
        let fromOldMac = try JSONDecoder().decode(AgentStateMessage.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(fromOldMac.version == nil)
        #expect(fromOldMac.task?.preview == nil && fromOldMac.task?.reply == nil)
        #expect(fromOldMac.task?.taskID == "4")
    }

    @Test func aSwitchNeverCarriesTheRequestToTheNewAgent() async {
        let a = FakeAgent("agent.a")
        let b = FakeAgent("agent.b")
        let c = await makeCoordinator([a, b], initial: "agent.a")
        let seen = c.generation
        #expect(await c.submit(text: "book a table", requestID: UUID(), generation: seen, agent: "agent.a").isOK)
        #expect(await c.select("agent.b").isOK)
        #expect(a.stops == 1)
        #expect(c.task == nil)
        #expect(b.submitted.isEmpty, "nothing is handed to the new agent")
        // A phone that still shows the old selection is refused, not redirected.
        #expect(await c.submit(text: "book a table", requestID: UUID(), generation: seen, agent: "agent.a").isOK == false)
        #expect(await c.submit(text: "book a table", requestID: UUID(), generation: seen, agent: "agent.b").isOK == false)
        #expect(b.submitted.isEmpty && a.submitted == ["book a table"])
    }

    @Test func aFailureOffersOtherAgentsButSendsNothing() async {
        let a = FakeAgent("agent.a")
        let b = FakeAgent("agent.b")
        a.submitError = .transport("down")
        let c = await makeCoordinator([a, b], initial: "agent.a")
        #expect(await c.submit(text: "x", requestID: UUID(), generation: c.generation, agent: "agent.a").isOK == false)
        #expect(c.fallbacks.contains("agent.b"))
        #expect(await c.select("agent.b").isOK)
        #expect(b.submitted.isEmpty && a.submitted.isEmpty)
    }

    @Test func manualDesktopWorksWithNoModelAndNoChatGPT() async {
        let skydive = SkydiveAgent(appInstalled: { false }, ownerConfirmed: { false })
        let freefall = FakeAgent(.freefall, kind: .freefall)
        freefall.ready = .needsSetup("Needs model")
        let registry = AgentRegistry([ManualDesktopAgent(), skydive, freefall])
        let c = AgentCoordinator(registry: registry, initial: .skydive, sleep: { _ in })
        await c.start()
        await c.refreshReadiness()
        #expect(c.readiness[.skydive] == .unavailable("ChatGPT isn't installed on this Mac"))
        #expect(await c.select(.manual).isOK)
        #expect(c.selected == .manual && c.phase == .ready)
        #expect(c.readiness[.manual] == .ready)
        #expect(c.allowedActions == [.select, .refresh])
        // With no Skydive and no Freefall either, the Mac starts on Manual.
        #expect(AgentRegistry([ManualDesktopAgent(), SkydiveAgent(appInstalled: { false }, ownerConfirmed: { false })])
            .initialChoice(remembered: nil, readiness: [.skydive: .unavailable("no ChatGPT")]) == .manual)
    }

    @Test func skydivesStopIsNeverClaimedFromHere() async {
        let skydive = SkydiveAgent(appInstalled: { true }, ownerConfirmed: { true })
        let c = AgentCoordinator(registry: AgentRegistry([ManualDesktopAgent(), skydive]), initial: .skydive, sleep: { _ in })
        await c.start()
        await c.refreshReadiness()
        let outcome = await c.stop(requestID: UUID())
        #expect(!outcome.isOK)
        #expect(outcome.detail == "Use Skydive's own Stop on screen")
        let message = c.stateMessage(micRoute: .virtualMic)
        #expect(!message.allows(.stop))
        #expect(!message.phase.contains("Stopped"))
        // The tray's fallback stop says it was sent, not that it worked.
        var tray = SkydiveTrayState(settings: SkydiveTraySettings())
        _ = tray.handle(.setMode(.control), now: Date())
        _ = tray.handle(.controlAuthorized(true), now: Date())
        _ = tray.handle(.tapEscapeTwice, now: Date())
        #expect(tray.note?.contains("Check the picture to see whether Skydive stopped") == true)
        #expect(tray.note?.contains("Stopped") == false)
    }

    @Test func aPauseStopsAReplyBeingWrittenAndNothingResumes() async {
        let a = FakeAgent(.freefall, kind: .freefall)
        a.stopBehavior = .confirmsImmediately
        let log = HookLog()
        let c = await makeCoordinator([a], initial: .freefall, log: log)
        #expect(await c.submit(text: "q", requestID: UUID(), generation: c.generation, agent: .freefall).isOK)
        a.state = .running("writing a text-only reply")
        await c.refreshStatus()
        await c.suspend("Phone disconnected")
        #expect(a.stops == 1)
        #expect(c.task?.state == .stopped)
        #expect(log.events.prefix(2) == ["mic", "pause"])
        c.resume()
        await c.refreshStatus()
        #expect(c.task?.state == .stopped, "nothing picks up again on its own")
        #expect(a.submitted == ["q"])
    }
}
