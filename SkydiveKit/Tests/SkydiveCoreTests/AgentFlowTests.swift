import Foundation
import Testing
@testable import SkydiveCore

/// The whole round trip as the phone and the Mac see it, with a stand-in
/// agent: speech becomes an editable draft, only an explicit Send submits
/// it, a proposed action waits for the owner, the observed result comes
/// back, and Stop ends it. Every message crosses the wire encoding.
@Suite("Agent flow: voice to stop")
@MainActor
struct AgentFlowTests {
    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 10_000) }

    let clock = Clock()
    let agent = FakeAgent(.freefall, caps: [.submitText, .status, .stop, .voiceText, .approvals], kind: .freefall)

    func coordinator() async -> AgentCoordinator {
        let clock = clock
        let c = AgentCoordinator(registry: AgentRegistry([ManualDesktopAgent(), agent]), initial: .freefall,
                                 now: { clock.now }, sleep: { _ in })
        c.stopTimeout = .seconds(2)
        c.pollInterval = .milliseconds(500)
        await c.start()
        await c.refreshReadiness()
        return c
    }

    /// What the phone sees: the Mac's state, through the wire.
    func show(_ c: AgentCoordinator, to phone: inout PhoneAgentState) throws {
        guard case .agentState(let state) = try SkydiveControl.decode(SkydiveControl.agentState(c.stateMessage(micRoute: .localTranscription)).encoded()) else {
            Issue.record("not an agent state")
            return
        }
        _ = phone.receive(state)
    }

    /// The Mac's side of one phone command (SkydiveAgentHost.handle, control allowed), through the wire.
    func send(_ command: AgentCommand?, to c: AgentCoordinator) async throws -> AgentCoordinator.Outcome {
        let command = try #require(command, "the phone offered no such command")
        guard case .agentCommand(let received) = try SkydiveControl.decode(SkydiveControl.agentCommand(command).encoded()) else {
            Issue.record("not an agent command")
            return .rejected("wire")
        }
        switch received {
        case .select(let agent, let seen, let request): return await c.select(agent, seenGeneration: seen, requestID: request)
        case .submit(let agent, let text, let generation, let request):
            return await c.submit(text: text, requestID: request, generation: generation, agent: agent)
        case .stop(_, let taskID, let generation, let request): return await c.stop(generation: generation, taskID: taskID, requestID: request)
        case .confirmStopped(let generation, let request): return await c.confirmStopped(seenGeneration: generation, requestID: request)
        case .approval(let id, let approve, let generation, let request):
            return await c.respond(toApproval: id, approve: approve, generation: generation, requestID: request)
        case .openApp, .refresh: return .rejected("not used here")
        }
    }

    @Test func speechBecomesADraftAndOnlySendSubmitsIt() async throws {
        let c = await coordinator()
        var phone = PhoneAgentState()
        try show(c, to: &phone)
        #expect(phone.talksAsText && phone.allows(.voice) && phone.sendsToAgent)

        // The Mac transcribed what was said; the phone holds it for review. Nothing is sent yet.
        let heard = phone.receiveTranscript(generation: c.generation, text: "  save the documnet ")
        #expect(heard)
        let taken = phone.takeTranscript()
        var draft = try #require(taken)
        #expect(agent.submitted.isEmpty)
        draft = draft.replacingOccurrences(of: "documnet", with: "document") // the owner edits it
        let tap = phone.submit(draft)
        #expect(try await send(tap, to: c).isOK)
        #expect(agent.submitted == ["save the document"])
        // The same Send arriving twice sends nothing again.
        #expect(try await send(tap, to: c).isOK == false)
        #expect(agent.submitted.count == 1)

        // The agent proposes an action; the owner approves it on the phone.
        agent.state = .awaitingApproval(AgentApproval(id: "c-1", summary: #"click 755 453 (button "Save")"#,
                                                      expiresAt: clock.now.addingTimeInterval(58)))
        await c.refreshStatus()
        try show(c, to: &phone)
        #expect(phone.taskLine == #"Needs approval · click 755 453 (button "Save")"#)
        #expect(phone.submit("something else") == nil, "one task at a time")
        #expect(try await send(phone.respond(approve: true), to: c).isOK)
        #expect(agent.approvals.map { $0.0 } == ["c-1"] && agent.approvals.map { $0.1 } == [true])

        // The result the Mac observed reaches the phone; nothing is left to stop.
        agent.state = .completed("Saved the document")
        await c.refreshStatus()
        try show(c, to: &phone)
        #expect(phone.taskLine == "Done · Saved the document")
        #expect(!phone.allows(.stop) && !phone.allows(.approve))
    }

    @Test func aRejectedActionEndsTheTaskAndStopEndsTheNext() async throws {
        let c = await coordinator()
        var phone = PhoneAgentState()
        try show(c, to: &phone)
        #expect(try await send(phone.submit("empty the trash"), to: c).isOK)
        agent.state = .awaitingApproval(AgentApproval(id: "c-9", summary: "press cmd+shift+delete",
                                                      expiresAt: clock.now.addingTimeInterval(58)))
        await c.refreshStatus()
        try show(c, to: &phone)
        #expect(try await send(phone.respond(approve: false), to: c).isOK)
        #expect(agent.approvals.map { $0.1 } == [false])
        try show(c, to: &phone)
        #expect(phone.taskLine == "Stopped")

        // A new task, stopped from the phone: "Stopped" only once the Mac saw it end.
        #expect(try await send(phone.submit("slow task"), to: c).isOK)
        try show(c, to: &phone)
        #expect(phone.allows(.stop))
        #expect(try await send(phone.stop(), to: c).isOK)
        #expect(agent.stops == 1)
        try show(c, to: &phone)
        #expect(phone.taskLine == "Stopped" && phone.stopLine == nil)
    }

    @Test func staleAndExpiredApprovalsAreRefused() async throws {
        let c = await coordinator()
        var phone = PhoneAgentState()
        try show(c, to: &phone)
        #expect(try await send(phone.submit("save it"), to: c).isOK)
        agent.state = .awaitingApproval(AgentApproval(id: "c-1", summary: "click Save", expiresAt: clock.now.addingTimeInterval(58)))
        await c.refreshStatus()
        try show(c, to: &phone)
        let approveOld = phone.respond(approve: true)

        // The plan moved on (a new proposed action): the answer to the old one is refused.
        agent.state = .awaitingApproval(AgentApproval(id: "c-2", summary: "click Replace", expiresAt: clock.now.addingTimeInterval(58)))
        await c.refreshStatus()
        #expect(try await send(approveOld, to: c).detail == "That approval is no longer current")
        try show(c, to: &phone)

        // Past its deadline the current one is refused too, and nothing reached the agent.
        clock.now = clock.now.addingTimeInterval(59)
        #expect(try await send(phone.respond(approve: true), to: c).detail == "That approval expired")
        #expect(agent.approvals.isEmpty)

        // An answer from before a new selection is refused.
        let earlier = phone.respond(approve: true)
        #expect(await c.select(.manual).isOK)
        #expect(await c.select(.freefall).isOK)
        #expect(try await send(earlier, to: c).detail == "That approval belongs to an earlier selection")
        #expect(agent.approvals.isEmpty)
    }

    @Test func lostControlRefusesApprovalCancelsTheTaskAndNothingResumes() async throws {
        let c = await coordinator()
        var phone = PhoneAgentState()
        try show(c, to: &phone)
        let heard = phone.receiveTranscript(generation: c.generation, text: "draft in progress")
        #expect(heard)
        #expect(try await send(phone.submit("rename the file"), to: c).isOK)
        agent.state = .awaitingApproval(AgentApproval(id: "c-1", summary: "click Rename", expiresAt: clock.now.addingTimeInterval(58)))
        await c.refreshStatus()
        try show(c, to: &phone)
        let approve = phone.respond(approve: true)

        let cancelling = c.suspendNow("Control of this Mac was lost")
        #expect(try await send(approve, to: c).detail == "Paused: Control of this Mac was lost")
        await cancelling.value
        #expect(c.task?.state == .stopped)
        #expect(agent.approvals.isEmpty)

        // The phone's connection drops: its view is stale, it offers nothing, and the draft is gone.
        phone.connectionLost()
        #expect(phone.respond(approve: true) == nil && phone.submit("again") == nil && phone.transcript == nil)

        c.resume()
        try show(c, to: &phone)
        #expect(agent.submitted == ["rename the file"], "nothing was sent again")
        #expect(phone.taskLine == "Stopped")
    }

    @Test func anAgentThatNeedsARestartIsRestartedBySelectingItAgain() async throws {
        let c = await coordinator()
        var phone = PhoneAgentState()
        try show(c, to: &phone)
        #expect(try await send(phone.submit("first task"), to: c).isOK)
        let before = c.generation
        try show(c, to: &phone)
        let staleStop = phone.stop()

        // The owner chose another model on the Mac mid-task: the running task
        // goes on as it started, and the agent asks to be selected again.
        agent.ready = .needsFix("Select Freefall again to use qwen3-vl:4b")
        await c.refreshReadiness()
        await c.refreshStatus()
        #expect(c.task?.state == .running(nil))
        try show(c, to: &phone)
        #expect(!phone.allows(.submitText))
        #expect(phone.select(.freefall) != nil, "selecting it again is offered while it isn't ready")

        // Selecting it again stops the task, restarts the agent and starts a new selection.
        agent.readyAfterActivation = .ready
        #expect(try await send(phone.select(.freefall), to: c).isOK)
        #expect(agent.stops == 1 && agent.deactivations == 1 && agent.activations == 2)
        #expect(c.generation > before && c.task == nil)
        #expect(try await send(staleStop, to: c).isOK == false)
        try show(c, to: &phone)
        #expect(phone.allows(.submitText))
        #expect(phone.select(.freefall) == nil, "a ready agent isn't restarted")
        #expect(await c.select(.freefall).detail == "Freefall is already selected")
        #expect(agent.activations == 2)
    }
}
