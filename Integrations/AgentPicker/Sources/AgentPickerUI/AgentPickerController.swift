// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// Drives the picker screens. It holds no selected agent of its own: the
// coordinator's choice arrives in `inputs.selected`, and choosing calls the
// injected `select`, which in the app is AgentCoordinator.select.

import AgentPickerCore
import Foundation
import SkydiveCore
import SwiftUI

@MainActor
public final class AgentPickerController: ObservableObject {
    public struct Actions {
        /// Selection through the coordinator. Selecting starts no task and asks for no permission.
        public var select: @MainActor (AgentID) async -> AgentCoordinator.Outcome
        /// Every other action (Open Skydive, Test Talk, settings, the OpenDive demo…). The host performs it.
        public var perform: @MainActor (ChoiceAction) -> Void
        /// Onboarding finished (answered or skipped): show the desktop.
        public var finish: @MainActor () -> Void
        /// Back from the first screen, to the previous onboarding page. nil hides it there.
        public var leave: (@MainActor () -> Void)?

        public init(select: @escaping @MainActor (AgentID) async -> AgentCoordinator.Outcome,
                    perform: @escaping @MainActor (ChoiceAction) -> Void,
                    finish: @escaping @MainActor () -> Void = {},
                    leave: (@MainActor () -> Void)? = nil) {
            self.select = select
            self.perform = perform
            self.finish = finish
            self.leave = leave
        }
    }

    @Published public private(set) var inputs: PickerInputs
    @Published public private(set) var flow: PickerFlow
    /// A short line after a refused selection or another problem.
    @Published public private(set) var message: String?
    /// The agent whose selection is in progress.
    @Published public private(set) var selecting: AgentID?

    private let actions: Actions
    private let store: (any PickerStore)?

    public init(mode: PickerFlow.Mode, inputs: PickerInputs, store: (any PickerStore)? = nil, actions: Actions) {
        self.flow = PickerFlow(mode: mode)
        self.inputs = inputs
        self.store = store
        self.actions = actions
    }

    public func update(_ inputs: PickerInputs) { self.inputs = inputs }

    public var showAdvanced: Bool {
        get { flow.showAdvanced }
        set { flow.showAdvanced = newValue }
    }

    public var cards: [AgentChoiceCard] {
        AgentChoicePresenter.cards(inputs, showSelection: flow.showsSelection(selected: inputs.selected))
    }

    public var advancedCards: [AgentChoiceCard] {
        AgentChoicePresenter.advancedCards(inputs, showSelection: flow.showsSelection(selected: inputs.selected))
    }

    public func checklist(for id: AgentID) -> SetupChecklist? { AgentChoicePresenter.checklist(for: id, inputs) }

    /// Back: to the previous screen, or out of the picker from the first one.
    public var canGoBack: Bool { flow.canGoBack || actions.leave != nil }

    // MARK: Actions

    /// The user chose a card: show its setup and, when it can be selected now, select it.
    public func choose(_ id: AgentID) {
        message = nil
        flow.pick(id)
        guard let checklist = checklist(for: id), case .select(let target)? = checklist.primary else {
            if id == .openDive, !inputs.isRegistered(.openDive) {
                message = "OpenDive becomes your agent only after you turn it on at this Mac."
            }
            return
        }
        Task { await select(target) }
    }

    public func perform(_ action: ChoiceAction) {
        message = nil
        switch action {
        case .select(let id):
            flow.pick(id)
            Task { await select(id) }
        case .showSetup(let id):
            flow.open(.setup(id))
        case .skipForNow:
            Task {
                await select(.manual)
                finish(how: "skipped")
            }
        default:
            actions.perform(action)
        }
    }

    /// Continue to the desktop with whatever is selected now.
    public func finish(how: String = "answered") {
        if let store { PickerOnboarding.markAnswered(store, how: how) }
        actions.finish()
    }

    public func back() {
        message = nil
        if !flow.back() { actions.leave?() }
    }

    public func show(_ screen: PickerFlow.Screen) { flow.open(screen) }

    private func select(_ id: AgentID) async {
        selecting = id
        let outcome = await actions.select(id)
        selecting = nil
        if !outcome.isOK { message = outcome.detail }
    }
}
