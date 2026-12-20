// Skydive Remote (personal fork of MeowDisplay v2.2.0, GPL-3.0): Mac settings
// for the agent that gets work: Skydive in ChatGPT, or just the Mac.

import AppKit
import SkydiveCore
import SkydiveMac
import SwiftUI

struct SkydiveAgentSection: View {
    @ObservedObject var agents: SkydiveAgentHost
    let host: SkydiveHost
    var onOpenSystem: () -> Void = {}
    @State private var choosing = false

    var body: some View {
        Section {
            Picker("Agent", selection: Binding(get: { agents.snapshot.selected },
                                               set: { id in Task { await agents.select(id) } })) {
                ForEach(agents.snapshot.choices, id: \.descriptor.id) { choice in
                    Text("\(choice.descriptor.label) · \(choice.readiness.label)").tag(choice.descriptor.id)
                }
            }
            row("Now", agents.snapshot.phase)
            row("Runs", agents.selectedDescriptor.location.label)
            if let mode = agents.selectedDescriptor.mode { row("Mode", mode) }
            if let task = agents.snapshot.task {
                row("Task", "\(task.taskID ?? "—") · \(task.state.label)")
                if case .awaitingApproval(let approval) = task.state {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(agents.selectedDescriptor.label) asks before: \(approval.summary)")
                        if let expires = approval.expiresAt {
                            Text("No answer by \(expires.formatted(date: .omitted, time: .standard)) counts as Reject.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("Reject", role: .cancel) { Task { await agents.respond(toApproval: approval.id, approve: false) } }
                            Button("Approve") { Task { await agents.respond(toApproval: approval.id, approve: true) } }
                        }
                    }
                }
            }
            HStack {
                if agents.snapshot.stopUnconfirmed {
                    Button("I Checked: It Stopped") { Task { await agents.confirmStopped() } }
                }
                if agents.coordinator.task.map({ !$0.state.isTerminal }) == true {
                    Button("Stop Task", role: .destructive) { Task { await agents.stopTask() } }
                }
                Spacer()
                Button("Choose Agent…") { choosing = true }
                    .accessibilityIdentifier("agents.choose")
                Button("Refresh") { Task { await agents.refresh() } }
            }
            if agents.selectedDescriptor.id == .skydive || !agents.skydiveConfirmed {
                Toggle("Skydive is set up in ChatGPT on this Mac", isOn: $agents.skydiveConfirmed)
                Text("Skydive stays in ChatGPT. This app only shows its panel, sends its shortcut and feeds the virtual microphone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let problem = agents.problem {
                Text(problem).font(.caption).foregroundStyle(.orange)
            }
        } header: {
            Text("Agent")
        } footer: {
            Text("The iPhone shows the agents listed here and can only pick among them. One agent works at a time; switching stops the current task first.")
                .font(.caption)
        }
        .sheet(isPresented: $choosing) {
            AgentPickerSheet(host: host, mode: .settings, onClose: { choosing = false }, onOpenSystem: onOpenSystem)
        }
    }

    // MARK: Helpers

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.caption)
    }
}
