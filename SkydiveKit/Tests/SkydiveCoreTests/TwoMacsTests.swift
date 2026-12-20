import Foundation
import Testing
@testable import SkydiveCore

/// One phone, two Macs that chose differently. Each Mac keeps its own choice,
/// the phone offers only what the Mac it's on offers, and nothing built for
/// one Mac does anything on the other.
@Suite("Two Macs with different agents")
@MainActor
struct TwoMacsTests {
    func mac(_ agents: [any AgentAdapter], selecting id: AgentID) async -> AgentCoordinator {
        let c = AgentCoordinator(registry: AgentRegistry([ManualDesktopAgent()] + agents), initial: .manual,
                                 now: { Date(timeIntervalSince1970: 10_000) }, sleep: { _ in })
        await c.start()
        await c.refreshReadiness()
        _ = await c.select(id)
        return c
    }

    @Test func thePhoneFollowsTheMacItIsOnAndNothingCarriesOver() async throws {
        let home = await mac([FakeAgent(.freefall, caps: [.submitText, .status, .stop], kind: .freefall)], selecting: .freefall)
        let work = await mac([], selecting: .manual)
        #expect(home.selected == .freefall)
        #expect(work.selected == .manual)

        var phone = PhoneAgentState()
        _ = phone.receive(home.stateMessage(micRoute: .localTranscription))
        #expect(phone.selected?.descriptor.id == .freefall)
        let builtForHome = try #require(phone.submit("rename the draft"))

        // Wi-Fi drops: nothing is sent from what the phone saw before.
        phone.connectionLost()
        #expect(phone.submit("rename the draft") == nil)
        #expect(phone.select(.manual) == nil)

        // It joins the other Mac: that Mac's choice, and only its agents.
        #expect(phone.receive(work.stateMessage(micRoute: .focusedApp)) == .agentChanged)
        #expect(phone.selected?.descriptor.id == .manual)
        #expect(phone.state?.choices.contains { $0.descriptor.id == .freefall } == false)

        // A late command meant for the first Mac starts nothing on the second.
        guard case .submit(let agent, let text, let generation, let request) = builtForHome else {
            Issue.record("expected a submit")
            return
        }
        #expect(!(await work.submit(text: text, requestID: request, generation: generation, agent: agent)).isOK)
        #expect(work.task == nil)
        // And the first Mac kept its own choice; no work started there either.
        #expect(home.selected == .freefall)
        #expect(home.task == nil)
    }
}
