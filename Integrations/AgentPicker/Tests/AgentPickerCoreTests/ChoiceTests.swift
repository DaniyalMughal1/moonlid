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

@Suite("The question and its four choices")
struct CatalogTests {
    @Test func asksOneQuestionWithFourPlainChoicesInOrder() {
        #expect(AgentChoiceCatalog.question == "Which agent do you want to use?")
        let cards = AgentChoicePresenter.cards(PickerScenario.newInstall.inputs())
        #expect(cards.map(\.id) == [.skydive, .freefall, .openDive, .manual])
        #expect(cards.map(\.title) == ["Skydive", "Freefall", "OpenDive", "Just my Mac"])
        #expect(cards.map(\.sentence) == [
            "Use Skydive in ChatGPT on this Mac. Hold to talk.",
            "Preview actions on this Mac with a local model.",
            "Use Gemini to control your Mac. Requires your own Gemini API key.",
            "View and control the desktop without an AI agent.",
        ])
        // Every card has a status and exactly one next action.
        for card in cards {
            #expect(!card.status.label.isEmpty)
            #expect(card.nextAction != nil)
            #expect(card.accessibilityLabel.hasPrefix("\(card.title). \(card.sentence)"))
        }
    }

    @Test func openDiveShowsCloudGoogleBeforeAnySetup() {
        let fresh = PickerScenario.newInstall.inputs()
        #expect(!fresh.isRegistered(.openDive))
        let card = AgentChoicePresenter.card(for: .openDive, fresh)
        #expect(card?.badge == "Cloud · Google")
        // The offline demo comes first, before keys or permissions.
        #expect(card?.nextAction == .tryOpenDiveDemo)
        #expect(card?.isSelected == false)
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
        let value = inputs { $0.selected = .freefall }
        #expect(AgentChoicePresenter.cards(value).filter(\.isSelected).map(\.id) == [.freefall])
        #expect(AgentChoicePresenter.cards(value, showSelection: false).allSatisfy { !$0.isSelected })
    }

    @Test func presenterIsPureAndHasNoSideEffects() {
        let value = PickerScenario.missingModelAndKey.inputs()
        #expect(AgentChoicePresenter.cards(value) == AgentChoicePresenter.cards(value))
        #expect(AgentChoicePresenter.checklist(for: .openDive, value) == AgentChoicePresenter.checklist(for: .openDive, value))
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

@Suite("Freefall setup")
struct FreefallSetupTests {
    private func freefall(_ report: FreefallSetupReport, registered: Bool = true) -> SetupChecklist {
        let value = inputs {
            $0.freefall = report
            if !registered { $0.registered.removeAll { $0.id == .freefall } }
        }
        return AgentChoicePresenter.checklist(for: .freefall, value)!
    }

    @Test func listsOnlyWhatIsMissing() {
        let nothing = freefall(FreefallSetupReport(runtime: .builtIn, server: .notFound, model: .none,
                                                   readiness: .needsSetup("Needs model"), liveRefusal: "Choose a model first"))
        #expect(nothing.steps.map(\.id) == ["freefall.ollama", "freefall.model"])
        #expect(nothing.status.label == "2 steps left")

        let download = freefall(FreefallSetupReport(runtime: .builtIn, server: .running(version: "0.40"),
                                                    model: .chosen(name: "qwen3-vl:4b-instruct", installed: false, vision: true),
                                                    readiness: .needsSetup("Needs model"), liveRefusal: nil))
        #expect(download.steps.map(\.id) == ["freefall.download"])
        #expect(download.steps.first?.title == "Download qwen3-vl:4b-instruct")

        let blind = freefall(FreefallSetupReport(runtime: .builtIn, server: .running(version: "0.40"),
                                                 model: .chosen(name: "text-only", installed: true, vision: false),
                                                 readiness: .needsSetup("Needs model"), liveRefusal: nil))
        #expect(blind.steps.map(\.id) == ["freefall.vision"])

        let managed = freefall(FreefallSetupReport(runtime: .builtIn, server: .managedStopped,
                                                   model: .chosen(name: "m", installed: true, vision: true),
                                                   readiness: .needsFix("Start it"), liveRefusal: nil))
        #expect(managed.steps.map(\.id) == ["freefall.server"])

        // Everything there: nothing to list.
        let ready = freefall(FreefallSetupReport(runtime: .builtIn, server: .running(version: "0.40"),
                                                 model: .chosen(name: "m", installed: true, vision: true),
                                                 readiness: .ready, liveRefusal: "Not measured"))
        #expect(ready.steps.isEmpty)
        #expect(ready.status == ChoiceStatus("Ready to preview", .ready))
    }

    @Test func aFixOnlyTheAgentKnowsIsShownWhenNothingElseExplainsIt() {
        let list = freefall(FreefallSetupReport(runtime: .builtIn, server: .running(version: "0.40"),
                                                model: .chosen(name: "m", installed: true, vision: true),
                                                readiness: .needsFix("Grant Accessibility to the Freefall executor"), liveRefusal: nil))
        #expect(list.steps.map(\.title) == ["Grant Accessibility to the Freefall executor"])
        #expect(list.steps.first?.action == .select(.freefall))
    }

    @Test func missingRuntimeIsBlockedAndNotSelectable() {
        let list = freefall(PickerScenario.setupBlocked.inputs().freefall)
        #expect(list.status.tone == .blocked)
        #expect(list.primary == nil)
        #expect(list.steps.first?.state == .blocked)
    }

    @Test func previewIsClearAndNeverImpliesAnythingRan() {
        let refused = freefall(FreefallSetupReport(runtime: .builtIn, server: .running(version: "0.40"),
                                                   model: .chosen(name: "m", installed: true, vision: true),
                                                   readiness: .ready, liveRefusal: "Live stays off", mode: .live))
        #expect(refused.previewNotice == "Preview only: Freefall shows what it would do. Nothing runs on your Mac. Live stays off.")
        #expect(AgentChoicePresenter.card(for: .freefall, inputs { $0.freefall = PickerScenario.ready.inputs().freefall })?.previewTag == "Preview")

        let demo = freefall(FreefallSetupReport(runtime: .builtIn, server: .notFound, model: .demo, readiness: .ready, liveRefusal: nil))
        #expect(demo.previewNotice?.hasPrefix("Demo only") == true)

        // Live allowed by the verdict and chosen by the owner: no preview label.
        let live = freefall(FreefallSetupReport(runtime: .builtIn, server: .running(version: "0.40"),
                                                model: .chosen(name: "m", installed: true, vision: true),
                                                readiness: .ready, liveRefusal: nil, mode: .live))
        #expect(live.previewNotice == nil)
        #expect(live.status == .ready)
    }

    @Test func notRegisteredMeansNotSelectable() {
        let list = freefall(PickerScenario.ready.inputs().freefall, registered: false)
        #expect(list.primary == nil)
    }
}

@Suite("OpenDive setup")
struct OpenDiveSetupTests {
    @Test func freshInstallShowsDemoSharingKeyPermissionsThenEnable() throws {
        let list = try #require(AgentChoicePresenter.checklist(for: .openDive, PickerScenario.newInstall.inputs()))
        #expect(list.badge == "Cloud · Google")
        #expect(list.steps.map(\.id) == ["opendive.demo", "opendive.sharing", "opendive.key", "opendive.accessibility",
                                         "opendive.screenRecording", "opendive.enable"])
        #expect(list.steps.first?.state == .optional)
        // Turning it on waits for the steps above, and nothing is selectable before that.
        #expect(list.steps.last?.action == nil)
        #expect(list.primary == nil)
        #expect(list.status.label == "5 steps left")
        // Permissions are opened in System Settings, never changed here.
        #expect(list.steps.contains { $0.action == .openPrivacySettings(.accessibility) })
        #expect(ChoiceAction.openPrivacySettings(.screenRecording).hint?.contains("doesn't change permissions") == true)
    }

    @Test func disclosesSharingChargesAndSupervisionBeforeSetup() {
        let lines = OpenDiveDisclosure.lines(model: "gemini-4-live")
        #expect(lines.contains { $0.contains("Google receives your task and screenshots") })
        #expect(lines.contains { $0.contains("charge") && $0.contains("gemini-4-live") })
        #expect(lines.contains { $0.contains("asks first only for some actions") && $0.contains("watch the Mac") })
        #expect(lines.contains { $0.contains("nothing is sent before Send") })
        #expect(AgentChoicePresenter.checklist(for: .openDive, PickerScenario.newInstall.inputs())?.notes == lines)
    }

    @Test func enableAppearsOnlyAfterSharingKeyAndPermissions() throws {
        var value = PickerScenario.newInstall.inputs()
        value.openDive = OpenDiveSetupReport(availability: .available, sharingAccepted: true, hasKey: true,
                                             missingPermissions: [], demoTried: true)
        let list = try #require(AgentChoicePresenter.checklist(for: .openDive, value))
        #expect(list.steps.last?.action == .enableOpenDive)
        #expect(list.primary == nil, "still not registered: turning it on registers it")
        #expect(list.status.label == "1 step left")
    }

    @Test func selectableOnlyWhenTurnedOnAndRegistered() throws {
        let ready = try #require(AgentChoicePresenter.checklist(for: .openDive, PickerScenario.ready.inputs()))
        #expect(ready.primary == .select(.openDive))
        #expect(ready.status == .ready)
        #expect(ready.controls == [.send, .status, .stop, .approve])

        var notOn = PickerScenario.ready.inputs()
        notOn.openDive.enabledOnMac = false
        #expect(AgentChoicePresenter.checklist(for: .openDive, notOn)?.primary == nil)
    }

    @Test func missingKeyIsAStepAndTheKeyNeverAppears() throws {
        let list = try #require(AgentChoicePresenter.checklist(for: .openDive, PickerScenario.missingModelAndKey.inputs()))
        #expect(list.remaining.map(\.id) == ["opendive.key", "opendive.screenRecording", "opendive.enable"])
        #expect(list.steps.first { $0.id == "opendive.key" }?.detail == "It stays in this Mac's Keychain. The phone never sees it.")
    }

    @Test func offlineAndDemoOnlyAreSaidPlainly() throws {
        let offline = try #require(AgentChoicePresenter.checklist(for: .openDive, PickerScenario.offline.inputs()))
        #expect(offline.status == ChoiceStatus("Offline · needs internet to reach Google", .attention))

        let demoOnly = try #require(AgentChoicePresenter.checklist(for: .openDive, PickerScenario.setupBlocked.inputs()))
        #expect(demoOnly.status.tone == .blocked)
        #expect(demoOnly.steps.map(\.id) == ["opendive.demo", "opendive.build"])
        #expect(demoOnly.primary == nil)
        #expect(demoOnly.actions == [.tryOpenDiveDemo], "the fake demo stays available")
    }

    @Test func unconfirmedStopShowsTheAdaptersFix() throws {
        let list = try #require(AgentChoicePresenter.checklist(for: .openDive, PickerScenario.unconfirmedStop.inputs()))
        #expect(list.status.tone == .attention)
        #expect(list.status.label.hasPrefix("Check the Mac"))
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
        #expect(SupportedControl.list(D.openDive.capabilities) == [.send, .status, .stop, .approve])
    }

    @Test func anOrdinaryAppAddedUnderAdvancedOnlyOpens() throws {
        let value = PickerScenario.ready.inputs()
        let added = AgentChoicePresenter.advancedCards(value)
        #expect(added.map(\.id) == ["app.notes"])
        let notes = try #require(added.first)
        #expect(notes.controls == [.open])
        #expect(notes.sentence == "Open Notes on this Mac. You use it yourself.")
        #expect(notes.badge == "Through Notes")

        let list = try #require(AgentChoicePresenter.checklist(for: "app.notes", value))
        #expect(list.actions == [.openApp("app.notes")])
        #expect(list.controls == [.open])
        #expect(!list.controls.contains(.send) && !list.controls.contains(.stop) && !list.controls.contains(.approve)
                && !list.controls.contains(.talk) && !list.controls.contains(.status))
    }

    @Test func anAddedLocalAgentKeepsItsOwnCapabilities() throws {
        let mcp = AgentDescriptor(id: "mcp.helper", label: "Helper", kind: .adapter, location: .thisMac,
                                  capabilities: [.submitText, .status])
        var value = PickerScenario.ready.inputs()
        value.registered.append(mcp)
        value.readiness["mcp.helper"] = .needsFix("Approve the helper on the Mac")
        let card = try #require(AgentChoicePresenter.advancedCards(value).first { $0.id == "mcp.helper" })
        #expect(card.controls == [.send, .status], "no Stop or Approve it didn't declare")
        #expect(card.nextAction == .refresh)
        #expect(card.sentence == "A local agent you added on this Mac.")
    }

    @Test func builtInsNeverAppearUnderAdvanced() {
        for scenario in PickerScenario.allCases {
            let ids = AgentChoicePresenter.advancedCards(scenario.inputs()).map(\.id)
            #expect(!ids.contains { AgentChoiceCatalog.builtIns.contains($0) })
        }
    }
}

@Suite("While a stop is unconfirmed")
struct StopUnconfirmedPickerTests {
    @Test func nothingOffersToSwitchAgents() {
        let value = PickerScenario.unconfirmedStop.inputs()
        for card in AgentChoicePresenter.cards(value) + AgentChoicePresenter.advancedCards(value) {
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
