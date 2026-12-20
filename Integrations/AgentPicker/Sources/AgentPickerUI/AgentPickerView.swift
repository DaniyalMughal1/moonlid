// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// "Which agent do you want to use?" on the Mac: four native choices, each
// with one plain sentence, a readiness status and one next action, then the
// chosen agent's setup checklist. The same view serves first run and
// Settings. Arrow keys move between choices, Return chooses, Escape goes back.

import AgentPickerCore
import SkydiveCore
import SwiftUI

public struct AgentPickerView<DemoContent: View>: View {
    @ObservedObject private var controller: AgentPickerController
    private let demoContent: DemoContent
    @FocusState private var focused: AgentID?

    public init(controller: AgentPickerController, @ViewBuilder openDiveDemo: () -> DemoContent) {
        self.controller = controller
        self.demoContent = openDiveDemo()
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                content
                    .padding(16)
                    .frame(maxWidth: 640, alignment: .leading)
                    .frame(maxWidth: .infinity)
            }
            if controller.flow.mode == .onboarding {
                Divider()
                footer
            }
        }
        .frame(minWidth: 280, minHeight: 320)
    }

    // MARK: Header and footer

    private var header: some View {
        HStack(spacing: 8) {
            if controller.canGoBack {
                Button(action: controller.back) {
                    Label("Back", systemImage: "chevron.backward")
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityHint("Returns to the previous screen")
            }
            Spacer(minLength: 0)
            if let selecting = controller.selecting {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Selecting \(AgentChoiceCatalog.title(for: selecting))")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 40)
    }

    private var footer: some View {
        HStack {
            Text("You can change this later in Settings.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if controller.flow.picked != nil {
                Button("Continue to Desktop") { controller.finish() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(ChoiceAction.skipForNow.label) { controller.perform(.skipForNow) }
                    .accessibilityHint(ChoiceAction.skipForNow.hint ?? "")
            }
        }
        .padding(12)
    }

    // MARK: Screens

    @ViewBuilder
    private var content: some View {
        switch controller.flow.screen {
        case .choose: chooseScreen
        case .setup(let id):
            if let checklist = controller.checklist(for: id) {
                SetupChecklistView(checklist: checklist, selecting: controller.selecting == id,
                                   isSelected: controller.inputs.selected == id && controller.flow.showsSelection(selected: id),
                                   message: controller.message, onAction: controller.perform)
            } else {
                Text("This agent is no longer offered on this Mac.").foregroundStyle(.secondary)
            }
        case .openDiveDemo:
            demoContent
        }
    }

    private var chooseScreen: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(controller.flow.mode == .onboarding ? AgentChoiceCatalog.question : "Agent")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Choosing an agent doesn't start anything or ask for permissions. You can always use the desktop without one.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reason = controller.inputs.stopUnconfirmed {
                StopUnconfirmedBanner(reason: reason) { controller.perform(.confirmStopped) }
            }
            if let message = controller.message {
                Text(message).font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 10) {
                ForEach(controller.cards) { card in
                    AgentChoiceRow(card: card, focused: $focused, selecting: controller.selecting == card.id,
                                   onChoose: { controller.choose(card.id) }, onAction: controller.perform)
                }
            }
            .modifier(ArrowKeyNavigation(ids: controller.cards.map(\.id), focused: $focused, activate: controller.choose))
            advanced
        }
    }

    private var advanced: some View {
        DisclosureGroup("Advanced", isExpanded: $controller.showAdvanced) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Add another agent").font(.headline).accessibilityAddTraits(.isHeader)
                Text("Apps and local agents you approve on this Mac. The phone shows only what each one supports.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(controller.advancedCards) { card in
                    AgentChoiceRow(card: card, focused: $focused, selecting: controller.selecting == card.id,
                                   onChoose: { controller.choose(card.id) }, onAction: controller.perform)
                }
                HStack {
                    Button(ChoiceAction.addApp.label) { controller.perform(.addApp) }
                    Button(ChoiceAction.addAgentProfile.label) { controller.perform(.addAgentProfile) }
                }
            }
            .padding(.top, 8)
        }
    }
}

extension AgentPickerView where DemoContent == EmptyView {
    public init(controller: AgentPickerController) {
        self.init(controller: controller) { EmptyView() }
    }
}

// MARK: Row

struct AgentChoiceRow: View {
    let card: AgentChoiceCard
    var focused: FocusState<AgentID?>.Binding
    let selecting: Bool
    let onChoose: () -> Void
    let onAction: (ChoiceAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onChoose) {
                VStack(alignment: .leading, spacing: 6) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            title
                            badges
                            Spacer(minLength: 8)
                            StatusPill(status: card.status)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            title
                            badges
                            StatusPill(status: card.status)
                        }
                    }
                    Text(card.sentence)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused(focused, equals: card.id)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(card.accessibilityLabel)
            .accessibilityHint("Shows setup. Choosing an agent doesn't start a task or ask for permissions.")
            .accessibilityAddTraits(card.isSelected ? [.isButton, .isSelected] : .isButton)

            if let next = card.nextAction {
                HStack {
                    Button(next.label) { onAction(next) }
                        .controlSize(.small)
                        .accessibilityHint(next.hint ?? "")
                    if selecting { ProgressView().controlSize(.small) }
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.secondary.opacity(card.isSelected ? 0.16 : 0.07)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(card.isSelected ? Color.accentColor : Color.clear, lineWidth: 2))
    }

    private var title: some View {
        HStack(spacing: 6) {
            if card.isSelected {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
            }
            Text(card.title).font(.headline)
        }
    }

    private var badges: some View {
        HStack(spacing: 4) {
            Badge(text: card.badge)
            if let tag = card.previewTag { Badge(text: tag, prominent: true) }
        }
    }
}

// MARK: Small pieces

struct Badge: View {
    let text: String
    var prominent = false

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(prominent ? Color.purple : Color.secondary)
            .background(Capsule().fill((prominent ? Color.purple : Color.secondary).opacity(0.14)))
    }
}

struct StatusPill: View {
    let status: ChoiceStatus

    var body: some View {
        Label {
            Text(status.label).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.caption)
        .foregroundStyle(color)
        .accessibilityLabel("Status: \(status.label)")
    }

    private var symbol: String {
        switch status.tone {
        case .ready: "checkmark.circle"
        case .attention: "exclamationmark.circle"
        case .blocked: "xmark.octagon"
        case .neutral: "clock"
        }
    }

    private var color: Color {
        switch status.tone {
        case .ready: .green
        case .attention: .orange
        case .blocked: .red
        case .neutral: .secondary
        }
    }
}

struct StopUnconfirmedBanner: View {
    let reason: String
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Stop sent, not confirmed", systemImage: "exclamationmark.triangle")
                .font(.headline).foregroundStyle(.orange)
            Text("\(reason). Look at the Mac. Switching agents waits until you confirm the task stopped.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Button(ChoiceAction.confirmStopped.label, action: confirm)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
        .accessibilityElement(children: .contain)
    }
}

/// Up and Down move between choices; Return chooses the focused one.
struct ArrowKeyNavigation: ViewModifier {
    let ids: [AgentID]
    var focused: FocusState<AgentID?>.Binding
    let activate: (AgentID) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.return) {
                    guard let id = focused.wrappedValue, ids.contains(id) else { return .ignored }
                    activate(id)
                    return .handled
                }
        } else {
            content
        }
    }

    @available(iOS 17.0, macOS 14.0, *)
    private func move(_ delta: Int) -> KeyPress.Result {
        guard !ids.isEmpty else { return .ignored }
        let index = focused.wrappedValue.flatMap { ids.firstIndex(of: $0) } ?? (delta > 0 ? -1 : ids.count)
        focused.wrappedValue = ids[min(max(index + delta, 0), ids.count - 1)]
        return .handled
    }
}
