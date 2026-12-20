import SkydiveCore
import SwiftUI

/// Settings › System › Agent Alerts: on/off, what's followed, hooks for each
/// agent, and where each enrolled phone's alerts can go right now.
struct AgentAlertSettingsSection: View {
    @ObservedObject var service: AgentAlertService
    @State private var preview: PendingPreview?

    struct PendingPreview: Identifiable {
        let source: AlertSource
        let removing: Bool
        let preview: AgentHookSetup.Preview
        var id: String { "\(source.rawValue).\(removing)" }
    }

    var body: some View {
        Section {
            Toggle("Alert my iPhone when an agent needs me", isOn: Binding(
                get: { service.settings.monitoring }, set: { service.setMonitoring($0) }))
            Text("Watches Claude Code and Codex sessions you run anywhere on this Mac, with or without Skydive, the stream or Talk. Choose what reaches you on the iPhone (the bell next to the mic).")
                .font(.caption)
                .foregroundStyle(.secondary)
            if service.settings.monitoring {
                if let problem = service.socketProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
                ForEach([AlertSource.claudeCode, .codex], id: \.self) { source in
                    sourceRow(source)
                }
                ForEach(service.sourceStatuses.filter { ![.claudeCode, .codex].contains($0.source) }, id: \.source) { status in
                    LabeledContent(status.source.setupName) {
                        Text(status.support.title).foregroundStyle(.secondary)
                    }
                    .help(status.detail)
                }
                Toggle("“Looks idle” note for sessions without hooks", isOn: Binding(
                    get: { service.settings.looksIdle }, set: { service.setLooksIdle($0) }))
                    .help("Without hooks Moonlid can't tell a finished turn from a pause. This sends a quiet note when a busy session goes idle.")
                sessionPicker
                phoneRows
            }
        } header: {
            Text("Agent Alerts")
        }
        .onAppear { service.refreshHooks() }
        .sheet(item: $preview) { pending in previewSheet(pending) }
    }

    @ViewBuilder private func sourceRow(_ source: AlertSource) -> some View {
        let status = service.sourceStatuses.first { $0.source == source }
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { service.isEnabled(source) }, set: { service.setSource(source, enabled: $0) })) {
                HStack {
                    Text(source.setupName)
                    if let status { Text(status.support.title).font(.caption).foregroundStyle(color(status.support)) }
                }
            }
            if let status {
                Text(status.detail).font(.caption).foregroundStyle(.secondary)
            }
            if service.isEnabled(source) {
                HStack(spacing: 8) {
                    switch service.hookState[source] ?? .unknown {
                    case .enabled, .changed:
                        Button("Test") { service.testHooks(source) }.disabled(service.hookBusy)
                        Button("Remove Hooks…") { show(source, removing: true) }
                        if service.hookState[source] == .changed {
                            Button("Update Hooks…") { show(source, removing: false) }
                        }
                    case .notInstalled, .unknown:
                        Button("Preview and Enable Hooks…") { show(source, removing: false) }
                    case .blocked, .notFound:
                        EmptyView()
                    }
                }
                .controlSize(.small)
                if let note = service.hookNote[source] {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var sessionPicker: some View {
        Picker("Sessions", selection: Binding(get: { service.settings.followAll }, set: { service.setFollowAll($0) })) {
            Text("All sessions").tag(true)
            Text("Only selected").tag(false)
        }
        if service.sessions.isEmpty {
            if !service.settings.followAll {
                Text("Sessions appear here once they're seen.").font(.caption).foregroundStyle(.secondary)
            }
        }
        ForEach(service.sessions) { session in
            HStack {
                let title = "\(session.key.source.setupName) · \(session.name ?? String(session.key.id.prefix(8)))"
                if service.settings.followAll {
                    Text(title)
                } else {
                    Toggle(title, isOn: Binding(get: { service.isFollowed(session.key) },
                                                set: { service.setFollowed(session.key, $0) }))
                }
                Spacer()
                TextField("Short label", text: Binding(get: { service.label(for: session.key) ?? "" },
                                                       set: { service.setLabel(session.key, $0) }))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                    .help("Shown with this session's alerts on the iPhone, never on the lock screen.")
            }
        }
    }

    @ViewBuilder private var phoneRows: some View {
        if service.phones.isEmpty {
            Text("No iPhone has turned alerts on yet. On the iPhone, tap the bell and choose Needs me.")
                .font(.caption).foregroundStyle(.secondary)
        }
        ForEach(service.phones) { phone in
            LabeledContent(phone.name) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(phone.delivery).font(.caption)
                        .foregroundStyle(phone.delivery.hasPrefix("Delivery unavailable") ? .orange : .secondary)
                    Button("Stop Alerts") { service.revoke(deviceID: phone.deviceID) }.controlSize(.small)
                }
            }
        }
    }

    private func show(_ source: AlertSource, removing: Bool) {
        guard let result = service.previewHooks(source, removing: removing) else { return }
        preview = PendingPreview(source: source, removing: removing, preview: result)
    }

    @ViewBuilder private func previewSheet(_ pending: PendingPreview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(pending.removing ? "Remove Moonlid's hooks?" : "Add Moonlid's hooks?").font(.headline)
            Text(pending.removing
                 ? "Only Moonlid's entries are removed from \(pending.preview.file). Everything else stays."
                 : "Moonlid adds these entries to \(pending.preview.file). Your other settings and hooks stay as they are, and a backup is kept. The hook only tells Moonlid an event happened: it never answers, approves or blocks anything.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(pending.preview.lines.isEmpty ? "No changes needed." : pending.preview.lines.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 260)
            if pending.preview.needsTrust {
                Text("Codex runs a new hook only after you trust it: run /hooks in Codex afterwards.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { preview = nil }.keyboardShortcut(.cancelAction)
                Button(pending.removing ? "Remove" : "Enable") {
                    if pending.removing { service.removeHooks(pending.source) } else { service.enableHooks(pending.source) }
                    preview = nil
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func color(_ support: SourceSupport) -> Color {
        switch support {
        case .live: .green
        case .limited: .orange
        case .off, .unavailable: .secondary
        }
    }
}
