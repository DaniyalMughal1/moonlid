import SkydiveAudioCodec
import SkydiveCore
import SwiftUI
import UniformTypeIdentifiers

/// The bell next to the mic: opens agent alert settings. Shown in every agent
/// mode, Manual included, and also reachable from Settings outside the stream.
struct AgentAlertBell: View {
    @ObservedObject var center: AgentAlertCenter = .shared

    var body: some View {
        Button { center.settingsShown = true } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Agent alerts"))
        .accessibilityValue(Text(summary))
    }

    private var symbol: String {
        if center.preferences.level == .off { return "bell.slash" }
        return center.isMuted ? "bell.and.waves.left.and.right.fill" : "bell.fill"
    }

    private var summary: String {
        center.isMuted ? String(localized: "Muted") : center.preferences.level.title
    }
}

/// A row for Settings (outside the stream).
struct AgentAlertSettingsRow: View {
    @ObservedObject var center: AgentAlertCenter = .shared

    var body: some View {
        NavigationLink {
            AgentAlertSettingsForm()
        } label: {
            LabeledContent {
                Text(center.preferences.level.title).foregroundStyle(.secondary)
            } label: {
                Label("Agent Alerts", systemImage: "bell")
            }
        }
    }
}

/// The bell's sheet.
struct AgentAlertSettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AgentAlertSettingsForm()
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

struct AgentAlertSettingsForm: View {
    @ObservedObject var center: AgentAlertCenter = .shared
    @State private var importing: AlertCue?

    var body: some View {
        Form {
            notifySection
            if center.preferences.level != .off {
                soundSection
                remindersSection
                testSection
            }
            macSection
        }
        .navigationTitle("Agent Alerts")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } }),
                      allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result, let cue = importing { center.importSound(from: url, for: cue) }
            importing = nil
        }
        .onAppear { center.refreshAuthorization() }
    }

    private var notifySection: some View {
        Section {
            Picker("Notify me", selection: Binding(get: { center.preferences.level }, set: { level in center.update { $0.level = level } })) {
                ForEach(NotifyLevel.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if center.preferences.level != .off {
                if center.isMuted, let until = center.preferences.mutedUntil {
                    Button("Unmute (muted until \(until.formatted(date: .omitted, time: .shortened)))") { center.mute(forSeconds: nil) }
                } else {
                    Button("Mute for 1 Hour") { center.mute(forSeconds: 3600) }
                }
                if center.authorization == .denied {
                    Label("Notifications are off for Moonlid. Alerts show only while the app is open.", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            }
        } footer: {
            Text("When Claude Code or Codex on your Mac asks for a decision, or finishes if you choose. They don't need Skydive, the stream or Talk. Nothing is ever answered for you.")
        }
    }

    private var soundSection: some View {
        Section("Sound") {
            Picker("Sound", selection: Binding(get: { center.preferences.sound }, set: { sound in center.update { $0.sound = sound } })) {
                ForEach(AlertSoundMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("Headphones only", isOn: Binding(get: { center.preferences.headphonesOnly },
                                                     set: { on in center.update { $0.headphonesOnly = on } }))
            if center.preferences.headphonesOnly {
                Text("Plays only when Moonlid can tell headphones are connected. Otherwise the banner is silent.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if center.preferences.sound == .voice {
                Button("Preview Voice") { center.previewVoice() }
            }
            ForEach([AlertCue.needsYou, .ready], id: \.self) { cue in cueRow(cue) }
        }
    }

    private func cueRow(_ cue: AlertCue) -> some View {
        let custom = center.preferences.usesCustom(cue)
        return HStack {
            VStack(alignment: .leading) {
                Text(cue == .needsYou ? "Needs you" : "Ready")
                Text(custom ? "Your sound" : "Moonlid").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { center.preview(cue) } label: {
                Image(systemName: "play.circle").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Preview"))
            Menu {
                Button("Import from Files…") { importing = cue }
                if custom { Button("Reset to Moonlid's Sound", role: .destructive) { center.resetSound(cue) } }
            } label: {
                Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Change sound"))
        }
        .buttonStyle(.borderless)
    }

    private var remindersSection: some View {
        Section {
            Picker("Reminders", selection: Binding(get: { center.preferences.reminders },
                                                   set: { plan in center.update { $0.reminders = plan } })) {
                ForEach(ReminderPlan.choices, id: \.self) { Text($0.title).tag($0) }
            }
            if center.preferences.level == .needsMeAndFinished {
                Toggle("Remind once if a finished task is unseen", isOn: Binding(
                    get: { center.preferences.unseenReadyReminder }, set: { on in center.update { $0.unseenReadyReminder = on } }))
                Toggle("Banner when work fails", isOn: Binding(
                    get: { center.preferences.failureBanner }, set: { on in center.update { $0.failureBanner = on } }))
            }
        } header: {
            Text("Reminders")
        } footer: {
            Text("Reminders stop as soon as you answer on any device, open the alert, or new work starts.")
        }
    }

    private var testSection: some View {
        Section {
            Button("Test on This iPhone (in 5 s)") { center.localTest(.needsYou) }
            Button("Test from the Mac (connected)") { center.requestTest(.direct, cue: .needsYou) }
                .disabled(center.linkedMacs.isEmpty)
            Button("Test Push from the Mac") { center.requestTest(.push, cue: .ready) }
                .disabled(center.linkedMacs.isEmpty || center.push != .registered)
            if let note = center.note { Text(note).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("Test")
        } footer: {
            Text("Delivery: \(center.push.title).")
        }
    }

    private var macSection: some View {
        Section("Mac") {
            if center.linkedMacs.isEmpty {
                Text("Not connected to a Mac with agent alerts. Turn them on in Moonlid on the Mac: Settings › System › Agent Alerts.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(center.macStatus.keys.sorted(), id: \.self) { macID in
                if let status = center.macStatus[macID] {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(AgentAlertCenter.macName(macID.isEmpty ? nil : macID)).font(.headline)
                        Text(status.monitoring ? (status.enrolled ? "Watching · \(status.delivery)" : "Watching · this iPhone isn't on")
                                               : "Agent alerts are off on this Mac")
                            .font(.footnote).foregroundStyle(.secondary)
                        ForEach(status.sources, id: \.source) { source in
                            HStack(alignment: .firstTextBaseline) {
                                Text(source.source.setupName)
                                Spacer()
                                Text(source.support.title).foregroundStyle(.secondary)
                            }
                            .font(.footnote)
                            .accessibilityHint(Text(source.detail))
                        }
                    }
                }
            }
        }
    }
}

/// The in-app banner (notifications denied while the app is open) and the
/// card after a tap: which Mac and session to look at. Nothing is answered.
struct AgentAlertOverlay: View {
    @ObservedObject var center: AgentAlertCenter = .shared
    @ObservedObject private var appLock = AppLockController.shared

    var body: some View {
        VStack(spacing: 8) {
            // App lock: nothing about the Mac's work shows until it's unlocked.
            if !appLock.isLocked, let alert = center.inApp {
                card(title: alert.title, detail: alert.detail) {
                    Button("Got It") { center.dismissInApp(acknowledge: true) }
                }
            }
            if !appLock.isLocked, let request = center.openRequest {
                card(title: request.title,
                     detail: request.stale ? String(localized: "Already handled on \(request.macName).")
                                           : [request.macName, request.label].compactMap { $0 }.joined(separator: " · ")) {
                    if request.needsConnect, !request.stale {
                        Button("Connect") { center.connect(to: request) }
                    }
                    Button("Close") { center.openRequest = nil }
                }
                .task(id: request.id) {
                    try? await Task.sleep(for: .seconds(8))
                    if center.openRequest?.id == request.id, !request.needsConnect { center.openRequest = nil }
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .animation(.default, value: center.inApp)
        .animation(.default, value: center.openRequest)
        .sheet(isPresented: $center.settingsShown) { AgentAlertSettingsView() }
    }

    private func card<Actions: View>(title: String, detail: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "bell.fill").foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            actions().buttonStyle(.bordered).controlSize(.small)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}
