import SkydiveCore
import SwiftUI

/// The Skydive tray: a thumb-reachable panel under the live picture.
public struct SkydiveTrayView: View {
    @ObservedObject var model: SkydiveTrayModel
    @State private var draft = ""
    @State private var confirmEnd = false
    @State private var confirmEscape = false
    @State private var showSettings = false
    /// Resets on lift and on a cancelled touch alike (a call, a system gesture), so every touch-down ends.
    @GestureState private var holding = false
    @State private var confirmHandsFree = false
    @State private var confirmMacMicRestore = false

    /// Hands-free is a deliberate choice: shown each time it's turned on.
    static let restoreMacMicWarning = "Skydive on the Mac may still be listening. With the Mac's own microphone back, it could hear the room and keep using your ChatGPT allowance until it's muted. Your iPhone stays muted either way."
    static let handsFreeWarning = "Hands-free sends your voice until you tap Mute. Moonlid doesn't press any shortcut for it, so if Skydive or another app is listening on the Mac, it keeps listening and may keep using your ChatGPT allowance the whole time. Hold to Talk listens only while you hold."

    public init(model: SkydiveTrayModel) {
        self.model = model
    }

    private var tray: SkydiveTrayState { model.tray }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            statusHeader
            if model.features.contains(.agents), model.agents.state != nil { agentSection }
            modeRow
            composeRow
            actionRow
            if model.features.contains(.micStream) { micSection }
            availabilitySection
            if let note = tray.note ?? model.requestNote {
                Text(note).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("skydive.note")
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .sheet(isPresented: $showSettings) { SkydiveTraySettingsView(model: model) }
        .confirmationDialog("Turn off availability?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("Turn Off Availability", role: .destructive) { model.endAvailability() }
        } message: {
            Text("The Mac's keep-awake hold ends and restoration starts. The connection may drop when normal sleep resumes. Anything that needs approval on the Mac is shown there.")
        }
        .confirmationDialog("Send Esc twice?", isPresented: $confirmEscape, titleVisibility: .visible) {
            Button("Send Esc Twice", role: .destructive) { model.handle(.tapEscapeTwice) }
        } message: {
            Text("OpenAI documents this as a fallback stop. It can also clear a draft. Prefer tapping Skydive's own Stop button in the zoomed view.")
        }
        .onChange(of: draft) { newValue in model.handle(.draftEdited(newValue)) }
        .onChange(of: model.draftResets) { _ in draft = "" }
        .onChange(of: model.incomingDraft) { text in
            guard let text else { return }
            draft = text
            model.incomingDraft = nil
        }
    }

    // MARK: Sections

    private var statusHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Circle().fill(tray.connectionLive ? (tray.canSendInput ? Color.green : Color.blue) : Color.red).frame(width: 8, height: 8)
                Text(tray.statusLine).font(.subheadline.weight(.semibold))
                Spacer()
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Skydive tray settings")
            }
            if let power = model.power {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    // After a disconnect this is only the last report: say so.
                    Text((tray.connectionLive ? "" : "Last known · ")
                         + power.headline(now: context.date, time: { $0.formatted(date: .omitted, time: .shortened) }))
                        .font(.footnote.monospacedDigit())
                }
                Text("\(power.sleep.summary) · \(power.power.sourceLabel)\(power.power.batteryPercent.map { " \($0)%" } ?? "") · Screen: \(power.panel)")
                    .font(.caption).foregroundStyle(.secondary)
                if let readiness = power.readiness, tray.connectionLive {
                    Label(readiness, systemImage: readiness.hasPrefix("Ready") ? "moon.fill" : "moon")
                        .font(.caption)
                        .foregroundStyle(readiness.hasPrefix("Ready") ? Color.green : Color.secondary)
                        .accessibilityIdentifier("skydive.closedLidReadiness")
                }
                ForEach(power.mode == .restorationPending ? Array(power.pending.dropFirst()) : power.pending, id: \.self) { item in
                    Label(item, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
                if power.mode == .off || power.mode == .restorationPending, let lastEnd = power.lastEnd {
                    Text("Ended: \(lastEnd)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var modeRow: some View {
        HStack {
            Picker("Mode", selection: Binding(get: { tray.mode }, set: { model.handle(.setMode($0)) })) {
                Text("Observe").tag(TrayMode.observe)
                Text("Control").tag(TrayMode.control)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 220)
            Spacer()
            if model.agents.showsShortcut {
                Button(tray.settings.shortcut.label) { model.handle(.tapShortcut) }
                    .buttonStyle(.bordered)
                    .disabled(!tray.canSendInput)
                    .accessibilityHint("Sends Skydive's shortcut once. Pressing it again may minimize Skydive.")
            } else if model.agents.state?.choices.contains(where: { $0.descriptor.id == .skydive }) == true {
                // Moonlid starts on Manual Desktop: say where the shortcut went.
                Text("Choose Skydive above for its shortcut")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing).lineLimit(2)
            }
        }
    }

    private var composeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Type or dictate a request", text: $draft)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("skydive.compose")
            if model.agents.sendsToAgent {
                HStack {
                    Button("Send to \(agentLabel)") {
                        if model.sendToAgent(draft) { draft = "" }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.agents.allows(.submitText) || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !tray.canSendInput)
                    Spacer()
                    Button("Clear") { draft = "" }.disabled(draft.isEmpty)
                }
                if !tray.canSendInput {
                    Text("Switch to Control (the Mac must allow it) to send requests.").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    Button("Insert") { model.handle(.tapInsert) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!tray.insertEnabled)
                    Button("Submit") { model.handle(.tapSubmit) }
                        .buttonStyle(.bordered)
                        .disabled(!tray.submitEnabled)
                    Spacer()
                    Button("Clear") { draft = "" }.disabled(draft.isEmpty)
                }
                if let why = tray.submitEnabled ? nil : (tray.insertEnabled ? tray.submitDisabledReason : tray.insertDisabledReason), !draft.isEmpty || tray.mode == .control {
                    Text(why).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var actionRow: some View {
        HStack {
            Menu {
                ForEach(SkydivePanelRegion.allCases, id: \.self) { region in
                    Button(region.label) { model.showZoom(region) }
                }
                Button("Whole desktop") { model.showZoom(nil) }
            } label: {
                Label(model.zoomed == nil ? "Zoom to Skydive" : "Zoomed: \(model.zoomed!.label)", systemImage: "plus.magnifyingglass")
            }
            Spacer()
            Button("Esc ×2") { confirmEscape = true }
                .buttonStyle(.bordered)
                .disabled(!tray.canSendInput)
        }
    }

    private var agentLabel: String { model.agents.selected?.descriptor.label ?? "Agent" }

    private var agentSection: some View {
        let agents = model.agents
        let state = agents.state!
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Menu {
                    ForEach(state.choices, id: \.descriptor.id) { choice in
                        Button {
                            model.chooseAgent(choice.descriptor.id)
                        } label: {
                            Text("\(choice.descriptor.label) · \(choice.readiness.label)")
                        }
                        // The selected agent can be chosen again only to restart it.
                        .disabled(choice.descriptor.id == state.selected && choice.readiness.isReady)
                    }
                } label: {
                    Label(agentLabel, systemImage: "person.crop.circle.badge.checkmark")
                        .font(.subheadline.weight(.semibold))
                }
                .disabled(!agents.allows(.select))
                .accessibilityIdentifier("skydive.agentPicker")
                Spacer()
                if agents.allows(.stop) {
                    Button("Stop", role: .destructive) { model.stopAgentTask() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("skydive.agentStop")
                }
                if agents.allows(.openApp) {
                    Button("Open") { model.openAgentApp() }.buttonStyle(.bordered)
                }
                if agents.stopsOnScreen {
                    Button("Stop on Screen") { model.showOnScreenStop() }
                        .buttonStyle(.bordered)
                        .accessibilityHint("Zooms to Skydive's panel so you can tap its own Stop. The phone can't confirm it stopped.")
                        .accessibilityIdentifier("skydive.onScreenStop")
                }
            }
            Text([agents.selected?.descriptor.location.label, agents.selected?.descriptor.mode, "Mic: \(state.micRoute)"]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            Text((agents.stale ? "Last known · " : "") + state.phase)
                .font(.caption).foregroundStyle(state.stopUnconfirmed ? Color.orange : Color.secondary)
            if let task = state.task {
                Text("Task \(task.taskID ?? "") · \(agents.taskLine ?? task.state.label)").font(.caption)
                if let preview = task.preview { previewBlock(preview) }
                if let reply = task.reply { replyBlock(reply) }
                if case .awaitingApproval(let approval) = task.state, agents.allows(.approve) {
                    HStack {
                        Text(approval.summary).font(.caption)
                        Spacer()
                        Button("Reject") { model.respondToApproval(false) }.buttonStyle(.bordered)
                        Button("Approve") { model.respondToApproval(true) }.buttonStyle(.borderedProminent)
                    }
                }
            }
            if state.stopUnconfirmed {
                HStack {
                    Text("\(agents.stopLine ?? "Stop sent.") Confirm only once the task has stopped.").font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("It Stopped") { model.confirmAgentStopped() }
                        .buttonStyle(.bordered)
                        .disabled(!agents.allows(.confirmStopped))
                }
            }
            if !state.fallbacks.isEmpty {
                HStack {
                    Text("Try another agent:").font(.caption)
                    ForEach(state.fallbacks, id: \.self) { id in
                        Button(state.choices.first { $0.descriptor.id == id }?.descriptor.label ?? id.rawValue) { model.chooseAgent(id) }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                }
                Text("Your request isn't passed along. Choose, then send it again.").font(.caption2).foregroundStyle(.secondary)
            }
            if let note = model.agentNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    /// What a dry run proposed: labelled, never runnable from here.
    private func previewBlock(_ preview: AgentPreview) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(AgentPreview.heading, systemImage: "eye").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            Text(preview.proposal).font(.caption).textSelection(.enabled)
            Text([preview.sourceLabel, preview.lockedBecause].compactMap { $0 }.joined(separator: " · "))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(6)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [4])))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("skydive.agentPreview")
    }

    /// A text-only answer from the local model: no action, nothing done on the Mac.
    private func replyBlock(_ reply: AgentTextReply) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(reply.heading, systemImage: "text.bubble").font(.caption.weight(.semibold))
            Text(reply.text).font(.caption).textSelection(.enabled)
            Text(AgentTextReply.note).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(6)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("skydive.agentTextReply")
    }

    private var micSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: model.mic.state.isLive ? "mic.fill" : "mic.slash")
                    .foregroundStyle(model.mic.state.isLive ? Color.red : Color.secondary)
                Text(micStatus).font(.footnote.weight(model.mic.state.isLive ? .semibold : .regular))
                Spacer()
                ProgressView(value: Double(min(1, model.mic.level * 2))).frame(width: 70).accessibilityLabel("Phone mic level")
            }
            HStack {
                Text(holding ? "Talking…" : "Hold to Talk")
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(holding ? Color.red.opacity(0.85) : Color.accentColor.opacity(0.15), in: Capsule())
                    .gesture(DragGesture(minimumDistance: 0)
                        .updating($holding) { _, state, _ in state = true })
                    .onChange(of: holding) { down in down ? model.micStart(.holdToTalk) : model.micRelease() }
                    .onDisappear { model.micRelease() }
                    .accessibilityAddTraits(.isButton)
                if !model.agents.talksAsText {
                    Toggle("Hands-free", isOn: Binding(
                        get: { if case .live(.handsFree, _) = model.mic.state { true } else { false } },
                        set: { on in
                            if on { confirmHandsFree = true } else { model.micStop() }
                        }))
                        .fixedSize()
                        .accessibilityIdentifier("skydive.handsFree")
                        .confirmationDialog("Start hands-free?", isPresented: $confirmHandsFree, titleVisibility: .visible) {
                            Button("Start Hands-free") { model.micStart(.handsFree) }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text(Self.handsFreeWarning)
                        }
                }
                if model.mic.state.isLive {
                    Button("Mute") { model.micStop() }.buttonStyle(.bordered)
                }
            }
            if let line = model.talkLine {
                Text(line).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("skydive.talkLine")
            }
            if let path = model.pathLine {
                Text(path).font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("skydive.pathLine")
            }
            if model.offersListenerRecovery {
                HStack {
                    Button("Retry Mute") { model.retryMacMute() }
                        .accessibilityIdentifier("skydive.retryMute")
                    Button("Restore Mac Mic…") { confirmMacMicRestore = true }
                        .accessibilityIdentifier("skydive.restoreMacMic")
                }
                .font(.footnote)
                .confirmationDialog("Restore the Mac microphone?", isPresented: $confirmMacMicRestore, titleVisibility: .visible) {
                    Button("Restore Mac Mic", role: .destructive) { model.restoreMacMic() }
                    Button("Keep It Muted", role: .cancel) {}
                } message: {
                    Text(Self.restoreMacMicWarning)
                }
            } else if model.offersListenerCheck {
                Button("Check Skydive Mic") { model.checkMacListener() }
                    .font(.footnote)
                    .accessibilityIdentifier("skydive.checkMic")
            }
            if model.features.dictates {
                Picker("Voice", selection: $model.dictateText) {
                    Text("Dictate").tag(true)
                    Text("Live Voice").tag(false)
                }
                .pickerStyle(.segmented)
                .font(.footnote)
                .accessibilityIdentifier("skydive.voiceMode")
                Text(model.dictateText
                     ? "Dictate: a held press becomes text on the Mac (on-device), comes back here to review, then Insert types it into the app for you to send on the Mac. The Mac's microphone and input are never changed, and BlackHole isn't needed."
                     : "Live Voice: your voice goes into the Mac's virtual microphone for the agent or app to hear, as before.")
                    .font(.caption2).foregroundStyle(.secondary)
            } else if model.features.contains(.focusedTalk) {
                Toggle("Dictate text", isOn: $model.dictateText)
                    .font(.footnote)
                    .accessibilityIdentifier("skydive.dictateText")
                Text(model.dictateText
                     ? "Talk comes back here as text, recognized on the Mac, for you to check and insert. Nothing is typed until you do."
                     : "Talk goes into the app in front on the Mac. The Mac decides what to press, from its own settings.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if !model.mic.routeSummary.isEmpty {
                Text(model.mic.routeSummary).font(.caption).foregroundStyle(.secondary)
            }
            if let mac = model.mic.mac {
                Text("Mac: \(mac.detail)").font(.caption).foregroundStyle(mac.ready ? Color.secondary : Color.orange)
            }
            if let problem = model.mic.problem {
                Text(problem).font(.caption).foregroundStyle(.orange)
            }
            if model.mic.silent, !holding {
                Button("Try Again") { model.micRetry() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityIdentifier("skydive.micRetry")
            }
            if model.agents.talksAsText {
                Text("Hold to talk. When you let go, the Mac turns it into text on the Mac and puts it above for you to review. Nothing is sent until you tap Send.")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("Muting here doesn't mute Skydive's own microphone; it may keep listening to silence and use your allowance.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var micStatus: String {
        switch model.mic.state {
        case .live(.handsFree, _): "LIVE · hands-free"
        case .live(.holdToTalk, _): "LIVE · hold to talk"
        case .muted(let reason?): reason.message
        case .muted(nil): "Muted"
        }
    }

    private var availabilitySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("Restore Mac Screen") { model.restorePanel() }
                    .buttonStyle(.bordered)
                    .disabled(!model.features.contains(.availabilityControl))
                Button("Disconnect") { model.disconnect() }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Turn Off Availability", role: .destructive) { confirmEnd = true }
                    .buttonStyle(.bordered)
                    .disabled(!model.features.contains(.availabilityControl) || !(model.power.map { $0.mode == .untilStopped || $0.mode == .timed } ?? false))
            }
            Text("Disconnecting ends video, input and the microphone here. The Mac stays available and Skydive may still be working.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// Shortcut and submit-gesture settings.
struct SkydiveTraySettingsView: View {
    @ObservedObject var model: SkydiveTrayModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Skydive shortcut") {
                    Picker("Shortcut", selection: Binding(get: { model.tray.settings.shortcut }, set: { update(shortcut: $0) })) {
                        ForEach(Self.shortcuts, id: \.self) { Text($0.label).tag($0) }
                    }
                    Text("Use the shortcut configured in Skydive on the Mac.").font(.caption)
                }
                Section("Submit") {
                    Picker("Gesture proven in the setup test", selection: Binding(get: { model.tray.settings.submitGesture }, set: { update(gesture: $0) })) {
                        Text("Not recorded yet").tag(SubmitGesture?.none)
                        Text("Return").tag(SubmitGesture?.some(.returnKey))
                    }
                    Text("Submit stays off until you record the gesture that submitted in the interaction test. Return can also accept a usage prompt.")
                        .font(.caption)
                }
                if model.features.contains(.micStream), !model.mic.inputs.isEmpty {
                    Section("Microphone") {
                        Picker("Input", selection: Binding(get: { model.mic.selectedInputUID ?? "" }, set: { model.micSelect($0) })) {
                            ForEach(model.mic.inputs.sorted(by: { $0.value < $1.value }), id: \.key) { Text($0.value).tag($0.key) }
                        }
                        Text("Only this microphone is used. If it isn't active, the mic stays off.").font(.caption)
                    }
                }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    static let shortcuts: [KeyCombo] = [
        .controlSpace,
        KeyCombo(keyCode: 0x31, modifiers: [.option], keyLabel: "Space"),
        KeyCombo(keyCode: 0x31, modifiers: [.command, .shift], keyLabel: "Space"),
        KeyCombo(keyCode: 0x31, modifiers: [.control, .option], keyLabel: "Space"),
    ]

    private func update(shortcut: KeyCombo) {
        var settings = model.tray.settings
        settings.shortcut = shortcut
        model.updateSettings(settings)
    }

    private func update(gesture: SubmitGesture?) {
        var settings = model.tray.settings
        settings.submitGesture = gesture
        model.updateSettings(settings)
    }
}
