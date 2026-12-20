// Skydive Remote (personal fork of MeowDisplay v2.2.0, GPL-3.0): Mac settings
// for agents — which one gets work, Freefall's local model, and agents the
// owner adds. Everything that names a program, path or model is chosen here.

import AppKit
import SkydiveAgents
import SkydiveCore
import SkydiveMac
import SwiftUI

struct SkydiveAgentSection: View {
    @ObservedObject var agents: SkydiveAgentHost
    let host: SkydiveHost
    var onOpenSystem: () -> Void = {}
    @State private var choosing = false
    @State private var confirmDownload: String?
    @State private var confirmRemove: String?
    @State private var adapterArguments = ""
    @State private var confirmLive = false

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

        freefallSection
        addedAgentsSection
    }

    // MARK: Freefall

    private var freefallSection: some View {
        Section {
            if let installation = agents.freefallInstallation {
                row("Freefall", "\(FreefallPin.version) · \(installation.origin)")
            } else {
                Text("Freefall isn't included in this build. For development, choose a reviewed checkout at \(String(FreefallPin.commit.prefix(7))).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(agents.checkoutPath == nil ? "Use a Freefall Checkout…" : "Change Checkout…") { agents.chooseCheckout() }
                if agents.checkoutPath != nil { Button("Forget Checkout") { agents.clearCheckout() } }
            }

            Picker("Model server", selection: $agents.freefall.server) {
                Text("Ollama already on this Mac").tag(FreefallSettings.ModelServer.existing)
                Text("Private server started by this app").tag(FreefallSettings.ModelServer.managed)
            }
            if agents.freefall.server == .managed {
                HStack {
                    Text(agents.managedRunning ? "Private server running on 127.0.0.1:11435" : "Private server stopped")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if agents.managedRunning {
                        Button("Stop") { agents.stopManagedServer() }
                    } else {
                        Button("Start") { Task { await agents.startManagedServer() } }
                    }
                }
                Text("Runs with no cloud models and its own model folder. Your existing Ollama and its settings are untouched.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Uses your Ollama at 127.0.0.1:11434 as it is configured. This app doesn't change its settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            row("Server", agents.serverVersion.map { "Ollama \($0)" } ?? "Not found")
            row("Model", modelLine)

            if !agents.usableModels.isEmpty {
                Picker("Use model", selection: Binding(get: { chosenModel ?? "" },
                                                       set: { agents.chooseModel($0.isEmpty ? nil : $0) })) {
                    Text("Choose…").tag("")
                    ForEach(agents.usableModels) { model in
                        Text("\(model.name) · \(Self.bytes(model.size))").tag(model.name)
                    }
                }
            }

            if let download = agents.download {
                VStack(alignment: .leading) {
                    ProgressView(value: download.fraction ?? 0) { Text("Downloading \(download.model) · \(download.status)") }
                    Button("Cancel Download") { agents.cancelDownload() }
                }
            } else if agents.serverVersion != nil, !agents.installedModels.contains(where: { $0.name == LocalModelPolicy.recommended }) {
                Button("Download \(LocalModelPolicy.recommended)…") { confirmDownload = LocalModelPolicy.recommended }
            }
            if let chosen = chosenModel {
                let profile = FreefallModelProfile.profile(for: chosen)
                row("Clicks", "Read as \(profile.coordinateSpace.label)")
                if let note = profile.note {
                    Text(note).font(.caption).foregroundStyle(profile.thinkingOnly ? .orange : .secondary)
                }
                Button("Remove \(chosen)…", role: .destructive) { confirmRemove = chosen }
            }

            HStack {
                Button("Use Demo Instead") { agents.chooseDemo() }
                Text("Demo plays a scripted dry run: no model, nothing sent to your apps.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Picker("Mode", selection: Binding(get: { agents.freefall.mode },
                                              set: { mode in mode == .live ? (confirmLive = true) : agents.setFreefallMode(mode) })) {
                Text("Dry run").tag(FreefallSettings.Mode.dryRun)
                Text("Live").tag(FreefallSettings.Mode.live)
            }
            .disabled(agents.liveRefusal != nil && agents.freefall.mode == .dryRun)
            if let why = agents.liveRefusal {
                Text("\(why). Freefall stays in Dry run until this model passes the reliability check.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("A dry run on a harmless test app behaved as expected", isOn: $agents.freefall.liveConfirmedOnFixture)
                .disabled(agents.freefall.planner == .demo || agents.freefall.planner == nil)
            Text("Freefall starts in Dry run: it shows what it would do and sends nothing to your apps. Live needs the check above, and Freefall still asks before sensitive actions.")
                .font(.caption).foregroundStyle(.secondary)
            Text("In Dry run the phone shows Freefall's plan as a preview that isn't run. If it plans nothing usable, the same model answers in text only, on this Mac, with no tools.")
                .font(.caption).foregroundStyle(.secondary)

            row("Speech", agents.transcriberStatus.message)
            if agents.transcriberStatus == .needsPermission {
                Button("Allow Speech Recognition…") { Task { await agents.allowSpeechRecognition() } }
            }
        } header: {
            Text("Freefall")
        } footer: {
            Text("Freefall (MIT, © 2026 Freefall contributors) runs on this Mac against a local model. No account, key or cloud service is used.")
                .font(.caption)
        }
        .confirmationDialog(downloadTitle, isPresented: Binding(get: { confirmDownload != nil }, set: { if !$0 { confirmDownload = nil } }),
                            titleVisibility: .visible) {
            Button("Download") {
                if let model = confirmDownload { agents.download(model, expectedBytes: LocalModelPolicy.recommendedDownloadBytes) }
                confirmDownload = nil
            }
            Button("Cancel", role: .cancel) { confirmDownload = nil }
        } message: {
            Text(downloadMessage)
        }
        .confirmationDialog("Remove \(confirmRemove ?? "")?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let model = confirmRemove { Task { await agents.remove(model) } }
                confirmRemove = nil
            }
        } message: {
            Text("Deletes the model from the server it's on. You can download it again later.")
        }
        .confirmationDialog("Switch Freefall to Live?", isPresented: $confirmLive, titleVisibility: .visible) {
            Button("Use Live") { agents.setFreefallMode(.live) }
        } message: {
            Text("In Live, Freefall clicks and types on this Mac for tasks you send. It still stops for sensitive actions, and locking the Mac or losing control cancels the task.")
        }
    }

    private var chosenModel: String? {
        if case .local(let model) = agents.freefall.planner { model } else { nil }
    }

    private var modelLine: String {
        switch agents.freefall.planner {
        case .demo?: "Demo (scripted dry run)"
        case .cloud?: "Cloud (not offered in this build)"
        case .local(let model)?: "\(model) · \(agents.modelStatus.readiness.label)"
        case nil: agents.modelStatus.readiness.label
        }
    }

    private var downloadTitle: String { "Download \(confirmDownload ?? "")?" }

    private var downloadMessage: String {
        let free = agents.freeSpace.map(Self.bytes) ?? "unknown"
        let needed = Self.bytes(LocalModelPolicy.recommendedDownloadBytes + LocalModelPolicy.freeSpaceMargin)
        let where_ = agents.freefall.server == .managed ? "this app's private model folder" : "your Ollama's model folder"
        return "About \(Self.bytes(LocalModelPolicy.recommendedDownloadBytes)) from Ollama's library into \(where_). Needs \(needed) free; \(free) is free now. If Xcode or another large install is running, wait until it finishes. You can cancel at any time."
    }

    // MARK: Added agents

    private var addedAgentsSection: some View {
        Section {
            ForEach(agents.registrations.adapters, id: \.profile.id) { entry in
                HStack {
                    VStack(alignment: .leading) {
                        Text(entry.profile.label)
                        Text("\(entry.profile.id.rawValue) · \(entry.service.executablePath)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove") { Task { await agents.removeAgent(entry.profile.id) } }
                }
            }
            ForEach(agents.registrations.apps, id: \.id) { app in
                HStack {
                    VStack(alignment: .leading) {
                        Text(app.label)
                        Text("App · \(app.bundleIdentifier)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove") { Task { await agents.removeAgent(app.id) } }
                }
            }
            TextField("Arguments for the agent's program (optional)", text: $adapterArguments)
            HStack {
                Button("Add Agent…") { agents.addAdapter(arguments: adapterArguments) }
                Button("Add App…") { agents.addApp() }
            }
            Text("An agent is a local program that speaks MCP over stdio, with a profile that maps only start, status and stop. The program is pinned by its hash: if it changes, it's disabled until you add it again. An app can only be brought forward for you to use.")
                .font(.caption).foregroundStyle(.secondary)
        } header: {
            Text("Other Agents")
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

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
