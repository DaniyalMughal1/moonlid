// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// One agent's setup: what's left, what it shares, the callbacks the host
// offers, and selecting it. Selecting is the only primary action; nothing
// here grants a permission or sends a task.

import AgentPickerCore
import SkydiveCore
import SwiftUI

public struct SetupChecklistView: View {
    let checklist: SetupChecklist
    let selecting: Bool
    let isSelected: Bool
    let message: String?
    let onAction: (ChoiceAction) -> Void

    public init(checklist: SetupChecklist, selecting: Bool = false, isSelected: Bool = false, message: String? = nil,
                onAction: @escaping (ChoiceAction) -> Void) {
        self.checklist = checklist
        self.selecting = selecting
        self.isSelected = isSelected
        self.message = message
        self.onAction = onAction
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading
            if let notice = checklist.previewNotice {
                Label {
                    Text(notice).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "eye")
                }
                .font(.callout)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.purple.opacity(0.12)))
                .accessibilityLabel("Preview only. \(notice)")
            }
            if let message {
                Text(message).font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !checklist.steps.isEmpty { steps }
            if !checklist.notes.isEmpty { notes }
            if !checklist.controls.isEmpty {
                Text("On the phone: \(checklist.controls.map(\.rawValue).joined(separator: " · "))")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(checklist.title).font(.title2.bold())
                    Badge(text: checklist.badge)
                    if checklist.previewNotice != nil { Badge(text: "Preview", prominent: true) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(checklist.title).font(.title2.bold())
                    HStack(spacing: 4) {
                        Badge(text: checklist.badge)
                        if checklist.previewNotice != nil { Badge(text: "Preview", prominent: true) }
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Text(checklist.sentence).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                StatusPill(status: checklist.status)
                if isSelected {
                    Label("Selected", systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(checklist.agent == .openDive ? "Steps" : "What's left")
                .font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(checklist.steps) { step in
                StepRow(step: step, onAction: onAction)
            }
        }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(checklist.notes, id: \.self) { note in
                Label {
                    Text(note).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "info.circle")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { actionButtons }
            VStack(alignment: .leading, spacing: 8) { actionButtons }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        // An action a step already offers isn't repeated here.
        ForEach(checklist.actions.filter { action in !checklist.steps.contains { $0.action == action } }, id: \.self) { action in
            Button(action.label) { onAction(action) }
                .accessibilityHint(action.hint ?? "")
        }
        if let primary = checklist.primary, !isSelected {
            Button(primary.label) { onAction(primary) }
                .buttonStyle(.borderedProminent)
                .disabled(selecting)
                .accessibilityHint(primary.hint ?? "")
        }
    }
}

struct StepRow: View {
    let step: AgentSetupStep
    let onAction: (ChoiceAction) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(step.title).font(.body)
                    .strikethrough(step.state == .done, color: .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = step.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let action = step.action, step.state != .done {
                    Button(action.label) { onAction(action) }
                        .controlSize(.small)
                        .accessibilityHint(action.hint ?? "")
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(stateWord): \(step.title)")
    }

    private var stateWord: String {
        switch step.state {
        case .todo: "To do"
        case .done: "Done"
        case .blocked: "Not available"
        case .optional: "Optional"
        }
    }

    private var symbol: String {
        switch step.state {
        case .todo: "circle"
        case .done: "checkmark.circle.fill"
        case .blocked: "xmark.octagon"
        case .optional: "sparkles"
        }
    }

    private var color: Color {
        switch step.state {
        case .todo: .orange
        case .done: .green
        case .blocked: .red
        case .optional: .purple
        }
    }
}
