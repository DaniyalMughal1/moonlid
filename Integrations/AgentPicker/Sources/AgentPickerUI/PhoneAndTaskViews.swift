// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// The phone's compact current-agent picker, and a task panel for agents that
// take text (approval, stop, unconfirmed stop). Both render only what the
// Mac's last state message allows.

import AgentPickerCore
import SkydiveCore
import SwiftUI

/// The current agent, and a menu of the agents approved on the selected Mac.
public struct CompactAgentPicker: View {
    let model: PhonePickerModel
    let onChoose: (AgentID) -> Void
    let onConfirmStopped: () -> Void

    public init(model: PhonePickerModel, onChoose: @escaping (AgentID) -> Void, onConfirmStopped: @escaping () -> Void = {}) {
        self.model = model
        self.onChoose = onChoose
        self.onConfirmStopped = onConfirmStopped
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let banner = model.banner {
                Text(banner).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Menu {
                ForEach(model.rows) { row in
                    Button {
                        onChoose(row.id)
                    } label: {
                        if row.isCurrent {
                            Label("\(row.title) · \(row.status.label)", systemImage: "checkmark")
                        } else {
                            Text("\(row.title) · \(row.status.label)")
                        }
                    }
                    .disabled(!row.canChoose)
                    .accessibilityLabel(row.accessibilityLabel)
                }
            } label: {
                current
            }
            .disabled(model.rows.isEmpty || model.isStale)
            .accessibilityLabel(model.current.map { "Agent: \($0.accessibilityLabel)" } ?? "Agent: none")
            .accessibilityHint("Choose another agent approved on this Mac")
            if model.canConfirmStopped {
                Button(ChoiceAction.confirmStopped.label, action: onConfirmStopped)
                    .font(.caption)
            }
        }
    }

    private var current: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.current?.title ?? "No agent").font(.subheadline.weight(.semibold))
                Text(model.current.map { "\($0.location) · \($0.status.label)" } ?? "Not connected")
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.secondary.opacity(0.12)))
    }
}

/// The task of an agent that takes text: its state, one approval at a time, Stop.
public struct AgentTaskPanel: View {
    let state: AgentStateMessage
    let now: Date
    let onApprove: (Bool) -> Void
    let onStop: () -> Void
    let onConfirmStopped: () -> Void
    let showsStopNotice: Bool

    /// `showsStopNotice`: false when a CompactAgentPicker on the same screen
    /// already shows the unconfirmed stop and its confirm button.
    public init(state: AgentStateMessage, now: Date = Date(), showsStopNotice: Bool = true,
                onApprove: @escaping (Bool) -> Void, onStop: @escaping () -> Void, onConfirmStopped: @escaping () -> Void) {
        self.state = state
        self.now = now
        self.showsStopNotice = showsStopNotice
        self.onApprove = onApprove
        self.onStop = onStop
        self.onConfirmStopped = onConfirmStopped
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let task = state.task {
                Label(task.state.label, systemImage: symbol(task.state))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Task: \(task.state.label)")
                if case .awaitingApproval(let approval) = task.state, state.allows(.approve) {
                    approvalCard(approval)
                }
            } else {
                Text("No task yet.").font(.callout).foregroundStyle(.secondary)
            }
            if state.stopUnconfirmed, showsStopNotice {
                Text("Stop sent. Check the Mac screen before doing anything else.")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if state.allows(.stop) {
                    Button("Stop", role: .destructive, action: onStop)
                }
                if state.allows(.confirmStopped), showsStopNotice {
                    Button(ChoiceAction.confirmStopped.label, action: onConfirmStopped)
                }
            }
        }
    }

    private func approvalCard(_ approval: AgentApproval) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(state.selectedChoice?.descriptor.label ?? "The agent") asks before:")
                .font(.caption).foregroundStyle(.secondary)
            Text(approval.summary).font(.callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            if let expires = approval.expiresAt {
                Text("No answer in \(max(0, Int(expires.timeIntervalSince(now).rounded(.up)))) s counts as Reject.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Reject", role: .cancel) { onApprove(false) }
                Button("Approve Once") { onApprove(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
        .accessibilityElement(children: .contain)
    }

    private func symbol(_ state: AgentTaskState) -> String {
        switch state {
        case .submitted, .running: "hourglass"
        case .awaitingApproval: "hand.raised"
        case .completed: "checkmark.circle"
        case .failed: "xmark.circle"
        case .stopped: "stop.circle"
        case .unknown: "questionmark.circle"
        }
    }
}
