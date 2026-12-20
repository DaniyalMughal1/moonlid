import AgentPickerCore
import AgentPickerUI
import Foundation
import SkydiveCore
import Testing

@Suite("Phone picker")
struct PhonePickerTests {
    @Test func listsOnlyTheMacsApprovedChoices() {
        let model = PhonePickerModel(PickerScenario.ready.phoneState())
        #expect(model.rows.map(\.id) == PickerScenario.ready.inputs().registered.map(\.id))
        #expect(model.current?.id == .skydive)
        #expect(model.banner == nil)
        // OpenDive isn't offered by a Mac that hasn't turned it on.
        #expect(!PhonePickerModel(PickerScenario.newInstall.phoneState()).rows.contains { $0.id == .openDive })
    }

    @Test func showsTheCloudLabelAndOnlyDeclaredControls() throws {
        let model = PhonePickerModel(PickerScenario.ready.phoneState())
        let openDive = try #require(model.rows.first { $0.id == .openDive })
        #expect(openDive.location == "Cloud · Google · gemini-4-live")
        #expect(openDive.controls == [.send, .status, .stop, .approve])
        #expect(model.rows.first { $0.id == "app.notes" }?.controls == [.open])
    }

    @Test func setupDetailsStayOnTheMac() {
        let model = PhonePickerModel(PickerScenario.newInstall.phoneState())
        let statuses = model.rows.map(\.status.label)
        #expect(statuses.contains("Finish setup on the Mac"))
        #expect(!statuses.contains { $0.contains("Open Skydive") || $0.contains("model") })
        for readiness: AgentReadiness in [.needsSetup("Add a Gemini API key at /Users/x/.env"), .needsFix("Grant Accessibility to /opt/ff")] {
            #expect(PhonePickerModel.phoneStatus(readiness).label == "Finish setup on the Mac")
        }
        #expect(PhonePickerModel.phoneStatus(.unavailable("/Applications/X.app missing")).label == "Not available on this Mac")
    }

    @Test func offlineMeansPausedChoices() {
        let model = PhonePickerModel(PickerScenario.offline.phoneState())
        #expect(model.isStale)
        #expect(model.banner == "Reconnecting to the Mac… Choices are paused.")
        #expect(model.rows.allSatisfy { !$0.canChoose })
        #expect(!model.canConfirmStopped)

        let none = PhonePickerModel(PhoneAgentState())
        #expect(none.rows.isEmpty)
        #expect(none.banner == "Not connected to a Mac")
    }

    @Test func unconfirmedStopBlocksSwitchingUntilConfirmed() {
        let model = PhonePickerModel(PickerScenario.unconfirmedStop.phoneState())
        #expect(model.banner?.hasPrefix("Stop sent. Check the Mac screen.") == true)
        #expect(model.canConfirmStopped)
        #expect(model.rows.allSatisfy { !$0.canChoose })
    }

    @Test func rowsCanBeChosenOnlyWhenTheMacAllowsIt() {
        let model = PhonePickerModel(PickerScenario.ready.phoneState())
        // Another agent: yes. The current one, ready: there's nothing to restart.
        #expect(model.rows.first { $0.id == .freefall }?.canChoose == true)
        #expect(model.rows.first { $0.id == .skydive }?.canChoose == false)
        #expect(model.current?.accessibilityLabel.hasSuffix("Current agent") == true)
    }
}

@Suite("Reviewed Send")
struct ReviewedSendTests {
    /// A phone that last saw OpenDive selected and allowed to take text.
    private func phone(generation: UInt64 = 7, allowed: [AgentAction] = [.refresh, .select, .submitText]) -> PhoneAgentState {
        let choice = AgentChoice(descriptor: PickerScenario.Descriptors.openDive, readiness: .ready)
        var phone = PhoneAgentState()
        _ = phone.receive(AgentStateMessage(generation: generation, selected: .openDive, choices: [choice], phase: "Ready",
                                            stopUnconfirmed: false, task: nil, allowed: allowed, fallbacks: [],
                                            micRoute: "Transcribed on this Mac"))
        return phone
    }

    @Test func sendsOnceAndOnlyOnExplicitSend() throws {
        var draft = ReviewedSendDraft()
        #expect(!draft.canSend)
        draft.type("Rename draft.txt", generation: 7)
        #expect(draft.stage == .reviewing)
        let id = UUID()
        let sent = draft.send(with: phone(), requestID: id)
        let command = try #require(sent)
        #expect(command == .submit(agent: .openDive, text: "Rename draft.txt", generation: 7, requestID: id))
        #expect(draft.stage == .sent(requestID: id))
        // Double Send: nothing.
        let again = draft.send(with: phone())
        #expect(again == nil)
        draft.discard("late")
        #expect(draft.stage == .sent(requestID: id), "a sent draft can't be rewritten")
    }

    @Test func releasingTheButtonNeverSendsOrStops() {
        var draft = ReviewedSendDraft()
        draft.pressBegan(3, generation: 7)
        #expect(draft.isHolding)
        draft.type("ignored while holding", generation: 7)
        #expect(draft.text.isEmpty)
        let untracked = draft.pressReleased(4)
        #expect(!untracked, "a press this draft isn't tracking")
        let released = draft.pressReleased(3)
        #expect(released)
        #expect(draft.stage == .transcribing(press: 3))
        #expect(!draft.canSend)
        let oldPress = draft.transcribed("old press", press: 2, generation: 7)
        let otherAgent = draft.transcribed("other agent", press: 3, generation: 8)
        let accepted = draft.transcribed("  Open the report  ", press: 3, generation: 7)
        #expect(!oldPress && !otherAgent && accepted)
        #expect(draft.text == "Open the report")
        #expect(draft.source == .spoken)
        draft.edit("Open the Q3 report")
        #expect(draft.canSend)
    }

    @Test func silenceIsDiscardedNotSent() {
        var draft = ReviewedSendDraft()
        draft.pressBegan(1, generation: 7)
        draft.pressReleased(1)
        let silence = draft.transcribed("   ", press: 1, generation: 7)
        #expect(!silence)
        #expect(draft.stage == .discarded("Nothing was heard"))
        let sent = draft.send(with: phone())
        #expect(sent == nil)
    }

    @Test func aDraftCannotFollowAnotherSelection() {
        var draft = ReviewedSendDraft()
        draft.type("Do it", generation: 7)
        let other = draft.send(with: phone(generation: 8))
        #expect(other == nil, "made for selection 7")
        draft.selectionChanged(to: 8)
        #expect(draft.stage == .discarded("The agent changed. Nothing was sent."))
        #expect(draft.text.isEmpty)
    }

    @Test func aStaleOrUnwillingMacGetsNothing() {
        var draft = ReviewedSendDraft()
        draft.type("Do it", generation: 7)
        var stale = phone()
        stale.connectionLost()
        let toStale = draft.send(with: stale)
        #expect(toStale == nil)
        let toUnwilling = draft.send(with: phone(allowed: [.refresh, .select]))
        #expect(toUnwilling == nil)
        #expect(draft.stage == .reviewing, "still there to send once the Mac allows it")
        let toReady = draft.send(with: phone())
        #expect(toReady != nil)
    }
}
