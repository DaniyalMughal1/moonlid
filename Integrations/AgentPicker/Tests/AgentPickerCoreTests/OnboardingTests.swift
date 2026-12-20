import AgentPickerCore
import AgentPickerUI
import Foundation
import SkydiveCore
import Testing

@MainActor
private func eventually(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<200 where !condition() { await Task.yield() }
}

@Suite("When the question appears (selection and migration fixtures)")
@MainActor
struct MigrationTests {
    private let selection = PickerOnboarding.hostSelectionKey
    private let answered = PickerOnboarding.answeredKey

    @Test func aNewInstallAsksAndWritesNothing() {
        let store = InMemoryPickerStore()
        #expect(PickerOnboarding.evaluate(store, priorUse: false) == .newInstall)
        #expect(PickerOnboarding.evaluate(store, priorUse: false).showsQuestion)
        #expect(store.writes.isEmpty)
    }

    @Test func anUpgradeKeepsTheExistingSelectionUntouched() {
        for existing in ["freefall", "skydive", "manual", "app.notes", "opendive"] {
            let store = InMemoryPickerStore([selection: existing])
            #expect(PickerOnboarding.evaluate(store, priorUse: false) == .upgraded(kept: AgentID(rawValue: existing)))
            #expect(store.values[selection] == existing)
            #expect(store.writes == [answered], "only the picker's own record is written")
            // Next launch: a returning user, still with the same choice.
            #expect(PickerOnboarding.evaluate(store, priorUse: false) == .returning(selected: AgentID(rawValue: existing)))
            #expect(store.values[selection] == existing)
        }
    }

    @Test func priorUseWithoutAChoiceIsAnUpgradeToo() {
        let store = InMemoryPickerStore()
        #expect(PickerOnboarding.evaluate(store, priorUse: true) == .upgraded(kept: nil))
        #expect(store.values[selection] == nil)
        #expect(!PickerOnboarding.evaluate(store, priorUse: true).showsQuestion)
    }

    @Test func answeringRecordsOnlyThatItWasAnswered() {
        let store = InMemoryPickerStore()
        PickerOnboarding.markAnswered(store, how: "skipped")
        #expect(store.writes == [answered])
        #expect(store.values[selection] == nil)
        #expect(PickerOnboarding.evaluate(store, priorUse: false) == .returning(selected: nil))
    }

    @Test func noPathEverWritesTheHostSelectionKey() {
        for initial in [[:], [selection: "freefall"], [answered: "answered"], [selection: "skydive", answered: "upgrade"]] {
            for priorUse in [false, true] {
                let store = InMemoryPickerStore(initial)
                _ = PickerOnboarding.evaluate(store, priorUse: priorUse)
                PickerOnboarding.markAnswered(store, how: "answered")
                #expect(!store.writes.contains(selection))
            }
        }
    }

    @Test func userDefaultsStoreRoundTripsInAPrivateSuite() throws {
        let suite = "moonlid.agentPicker.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsPickerStore(defaults)
        defaults.set("freefall", forKey: selection)
        #expect(PickerOnboarding.evaluate(store, priorUse: false) == .upgraded(kept: .freefall))
        #expect(defaults.string(forKey: selection) == "freefall")
        store.set(nil, forKey: answered)
        #expect(defaults.string(forKey: answered) == nil)
    }
}

@Suite("Picker navigation")
struct FlowTests {
    @Test func backReturnsWhereTheUserWas() {
        var flow = PickerFlow(mode: .onboarding)
        #expect(!flow.canGoBack)
        var moved = flow.back()
        #expect(!moved)
        flow.pick(.openDive)
        flow.open(.openDiveDemo)
        flow.open(.openDiveDemo)
        #expect(flow.screen == .openDiveDemo)
        moved = flow.back()
        #expect(moved)
        #expect(flow.screen == .setup(.openDive))
        moved = flow.back()
        #expect(moved)
        #expect(flow.screen == .choose)
        moved = flow.back()
        #expect(!moved)
    }

    @Test func onboardingShowsNoCheckmarkUntilTheUserPicks() {
        var flow = PickerFlow(mode: .onboarding)
        // The coordinator always has some selection (Skydive by default); that isn't the user's answer.
        #expect(!flow.showsSelection(selected: .skydive))
        flow.pick(.freefall)
        #expect(!flow.showsSelection(selected: .skydive))
        #expect(flow.showsSelection(selected: .freefall))
        #expect(PickerFlow(mode: .settings).showsSelection(selected: .skydive))
    }
}

@Suite("Picker controller")
@MainActor
struct ControllerTests {
    final class Host {
        var selects: [AgentID] = []
        var performed: [ChoiceAction] = []
        var finished = 0
        var left = 0
        var answer: AgentCoordinator.Outcome = .ok("selected")
    }

    private func controller(_ scenario: PickerScenario, mode: PickerFlow.Mode? = nil, store: InMemoryPickerStore? = nil,
                            host: Host) -> AgentPickerController {
        AgentPickerController(
            mode: mode ?? scenario.mode, inputs: scenario.inputs(), store: store,
            actions: .init(select: { id in host.selects.append(id); return host.answer },
                           perform: { host.performed.append($0) },
                           finish: { host.finished += 1 },
                           leave: { host.left += 1 }))
    }

    @Test func choosingASelectableAgentSelectsItThroughTheHostOnce() async {
        let host = Host()
        let picker = controller(.ready, host: host)
        picker.choose(.freefall)
        await eventually { host.selects.count == 1 && picker.selecting == nil }
        #expect(host.selects == [.freefall])
        #expect(picker.flow.screen == .setup(.freefall))
        #expect(host.performed.isEmpty, "choosing grants nothing and submits nothing")
    }

    @Test func choosingOpenDiveBeforeItIsOnSelectsNothing() async {
        let host = Host()
        let picker = controller(.newInstall, host: host)
        picker.choose(.openDive)
        for _ in 0..<20 { await Task.yield() }
        #expect(host.selects.isEmpty)
        #expect(picker.message == "OpenDive becomes your agent only after you turn it on at this Mac.")
        #expect(picker.flow.screen == .setup(.openDive))
    }

    @Test func aRefusedSelectionIsShownNotHidden() async {
        let host = Host()
        host.answer = .rejected("Stop unconfirmed. Check the screen and confirm the previous task stopped first.")
        let picker = controller(.ready, host: host)
        picker.perform(.select(.skydive))
        await eventually { picker.message != nil }
        #expect(picker.message == host.answer.detail)
    }

    @Test func skipForNowSelectsJustMyMacAndFinishes() async {
        let host = Host()
        let store = InMemoryPickerStore()
        let picker = controller(.newInstall, store: store, host: host)
        picker.perform(.skipForNow)
        await eventually { host.finished == 1 }
        #expect(host.selects == [.manual])
        #expect(store.values[PickerOnboarding.answeredKey] == "skipped")
        #expect(store.values[PickerOnboarding.hostSelectionKey] == nil, "the coordinator's own hook remembers the choice")
    }

    @Test func hostCallbacksArePassedThroughUnchanged() {
        let host = Host()
        let picker = controller(.ready, host: host)
        for action: ChoiceAction in [.openSkydive, .testTalk, .openFreefallSettings, .tryOpenDiveDemo, .reviewOpenDiveSharing,
                                     .addOpenDiveKey, .openPrivacySettings(.accessibility), .enableOpenDive, .openApp("app.notes"),
                                     .addApp, .addAgentProfile] {
            picker.perform(action)
        }
        #expect(host.performed.count == 11)
        #expect(host.selects.isEmpty)
    }

    @Test func onboardingHidesTheCoordinatorsDefaultUntilPicked() async {
        let host = Host()
        let picker = controller(.newInstall, host: host)
        #expect(picker.cards.allSatisfy { !$0.isSelected })
        let settings = controller(.ready, mode: .settings, host: host)
        #expect(settings.cards.filter(\.isSelected).map(\.id) == [.skydive])
    }

    @Test func backLeavesFromTheFirstScreenOnly() {
        let host = Host()
        let picker = controller(.newInstall, host: host)
        picker.show(.setup(.skydive))
        picker.back()
        #expect(picker.flow.screen == .choose)
        #expect(host.left == 0)
        picker.back()
        #expect(host.left == 1)
    }
}
