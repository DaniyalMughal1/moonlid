import AgentPickerCore
import AgentPickerUI
import SkydiveCore
import Testing

private typealias D = PickerScenario.Descriptors

/// Inputs with everything set up, adjusted per test.
private func inputs(_ edit: (inout PickerInputs) -> Void = { _ in }) -> PickerInputs {
    var value = PickerScenario.ready.inputs()
    edit(&value)
    return value
}

@Suite("The question and its two choices")
struct CatalogTests {
    @Test func asksOneQuestionWithTwoPlainChoicesInOrder() {
        #expect(AgentChoiceCatalog.question == "Which agent do you want to use?")
        let cards = AgentChoicePresenter.cards(PickerScenario.newInstall.inputs())
        #expect(cards.map(\.id) == [.skydive, .manual])
        #expect(cards.map(\.title) == ["Skydive", "Just my Mac"])
        #expect(cards.map(\.sentence) == [
            "Use Skydive in ChatGPT on this Mac. Hold to talk.",
            "View and control the desktop without an AI agent.",
        ])
        // Every card has a status and exactly one next action.
        for card in cards {
            #expect(!card.status.label.isEmpty)
            #expect(card.nextAction != nil)
            #expect(card.accessibilityLabel.hasPrefix("\(card.title). \(card.sentence)"))
        }
    }

    @Test func justMyMacAlwaysOffersSkipForNow() {
        // Except while a stop is unconfirmed: then nothing switches agents (tested below).
        for scenario in PickerScenario.allCases where scenario != .unconfirmedStop {
            let card = AgentChoicePresenter.card(for: .manual, scenario.inputs())
            #expect(card?.nextAction == .skipForNow, "\(scenario)")
            #expect(card?.status == .ready, "\(scenario)")
        }
    }

    @Test func selectionMarkComesFromInputsAndCanBeHidden() {
        let value = inputs { $0.selected = .manual }
        #expect(AgentChoicePresenter.cards(value).filter(\.isSelected).map(\.id) == [.manual])
        #expect(AgentChoicePresenter.cards(value, showSelection: false).allSatisfy { !$0.isSelected })
    }

    @Test func presenterIsPureAndHasNoSideEffects() {
        let value = PickerScenario.newInstall.inputs()
        #expect(AgentChoicePresenter.cards(value) == AgentChoicePresenter.cards(value))
        #expect(AgentChoicePresenter.checklist(for: .skydive, value) == AgentChoicePresenter.checklist(for: .skydive, value))
        #expect(AgentChoicePresenter.checklist(for: "freefall", value) == nil, "agents this build no longer has aren't offered")
    }
}

@Suite("Skydive setup")
struct SkydiveSetupTests {
    @Test func notYetCheckedOffersOpenSkydiveAndTestTalkAndCollectsNothing() throws {
        let list = try #require(AgentChoicePresenter.checklist(for: .skydive, PickerScenario.newInstall.inputs()))
        #expect(list.remaining.map(\.id) == ["skydive.confirm"])
        #expect(list.remaining.first?.action == .openSkydive)
        #expect(list.actions == [.openSkydive, .testTalk])
        #expect(list.notes.contains("Listening uses your ChatGPT allowance."))
        #expect(list.notes.contains { $0.contains("doesn't ask for your ChatGPT sign-in or any key") })
        #expect(list.notes.contains { $0.contains("doesn't start listening") })
        // Selecting is offered, but it's a selection only.
        #expect(list.primary == .select(.skydive))
        #expect(ChoiceAction.testTalk.hint?.contains("only while you hold") == true)
    }

    @Test func withoutChatGPTItIsBlockedAndNotSelectable() throws {
        let list = try #require(AgentChoicePresenter.checklist(for: .skydive, PickerScenario.setupBlocked.inputs()))
        #expect(list.status.tone == .blocked)
        #expect(list.steps.map(\.state) == [.blocked])
        #expect(list.primary == nil)
        #expect(list.actions == [.refresh])
    }

    @Test func phoneControlsAreSkydivesOwn() throws {
        let list = try #require(AgentChoicePresenter.checklist(for: .skydive, inputs()))
        #expect(list.controls == [.talk, .shortcut, .panel])
        #expect(!list.controls.contains(.send) && !list.controls.contains(.stop) && !list.controls.contains(.approve))
    }
}

@Suite("Just my Mac")
struct ManualSetupTests {
    @Test func needsNothingAndSkips() throws {
        let list = try #require(AgentChoicePresenter.checklist(for: .manual, PickerScenario.newInstall.inputs()))
        #expect(list.steps.isEmpty)
        #expect(list.controls.isEmpty)
        #expect(list.actions == [.skipForNow])
        #expect(list.primary == .select(.manual))
        #expect(list.notes.contains { $0.contains("No model, key or virtual audio device") })
    }
}

@Suite("Only supported controls")
struct SupportedControlTests {
    @Test func controlsComeOnlyFromDeclaredCapabilities() {
        #expect(SupportedControl.list([]) == [])
        #expect(SupportedControl.list([.openApp]) == [.open])
        #expect(SupportedControl.list([.openApp, .shortcut]) == [.shortcut, .open])
        #expect(SupportedControl.list([.submitText]) == [.send])
        #expect(SupportedControl.list([.voiceVirtualMic]) == [.talk])
        #expect(SupportedControl.list(D.skydive.capabilities) == [.talk, .shortcut, .panel])
    }
}

@Suite("While a stop is unconfirmed")
struct StopUnconfirmedPickerTests {
    @Test func nothingOffersToSwitchAgents() {
        let value = PickerScenario.unconfirmedStop.inputs()
        for card in AgentChoicePresenter.cards(value) {
            if let next = card.nextAction { #expect(!AgentChoicePresenter.selects(next), "\(card.id): \(next)") }
        }
        for id in AgentChoiceCatalog.builtIns {
            guard let list = AgentChoicePresenter.checklist(for: id, value) else { continue }
            #expect(list.primary == nil, "\(id)")
            #expect(!list.actions.contains(where: AgentChoicePresenter.selects), "\(id)")
            #expect(!list.steps.contains { $0.action.map(AgentChoicePresenter.selects) == true }, "\(id)")
        }
        // Host callbacks that select nothing stay available.
        #expect(AgentChoicePresenter.checklist(for: .skydive, value)?.actions == [.openSkydive, .testTalk])
    }

    @Test func confirmingRestoresTheChoices() {
        var value = PickerScenario.unconfirmedStop.inputs()
        value.stopUnconfirmed = nil
        #expect(AgentChoicePresenter.card(for: .manual, value)?.nextAction == .skipForNow)
        #expect(AgentChoicePresenter.checklist(for: .skydive, value)?.primary == .select(.skydive))
    }
}
