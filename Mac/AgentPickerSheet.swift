// Moonlid (GPL-3.0): the agent picker as a Mac sheet, from Getting Started or
// Settings. It only shows what the agent host reports and runs the action the
// owner clicks. Opening it starts no agent, listener, model or connection.

import AgentPickerCore
import AgentPickerDemoKit
import AgentPickerMac
import AgentPickerUI
import SkydiveCore
import SwiftUI

struct AgentPickerSheet: View {
    @StateObject private var picker: AgentPickerHost
    private let onClose: () -> Void
    private let onOpenSystem: () -> Void

    init(host: SkydiveHost, mode: PickerFlow.Mode, onClose: @escaping () -> Void, onOpenSystem: @escaping () -> Void) {
        _picker = StateObject(wrappedValue: AgentPickerHost(host: host, mode: mode))
        self.onClose = onClose
        self.onOpenSystem = onOpenSystem
    }

    var body: some View {
        VStack(spacing: 0) {
            AgentPickerView(controller: picker.controller) {
                OpenDiveDemoPanel()
            }
            if let note = picker.note {
                Divider()
                Text(note)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .accessibilityIdentifier("agentPicker.note")
            }
            Divider()
            HStack {
                if picker.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { onClose() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 560, idealHeight: 680)
        .onAppear {
            picker.close = onClose
            picker.navigate = { _ in
                onClose()
                onOpenSystem()
            }
            picker.appeared()
        }
        .onDisappear { picker.disappeared() }
        .sheet(item: $picker.sheet) { sheet in
            switch sheet {
            case .openDiveSharing:
                OpenDiveSharingSheet(agents: picker.agents) { picker.sheet = nil }
            case .openDiveKey:
                OpenDiveKeySheet(agents: picker.agents) { picker.sheet = nil }
            case .pairedTest(let profile):
                PairedShortcutTest(profile: profile, onFinish: { passed, windowKind in
                    picker.host.setTalkPairTested(passed, id: profile.id, windowKind: windowKind)
                    picker.sheet = nil
                    picker.refresh()
                }, micState: { picker.host.testMicState(profile) }, leftOpenNote: { picker.host.testLeftOpenNote(profile) })
            }
        }
        .confirmationDialog("Remove the Gemini key from this Mac?", isPresented: $picker.confirmRemoveKey) {
            Button("Remove Key", role: .destructive) { picker.removeKey() }
        } message: {
            Text("OpenDive is turned off first. To use it again you'll add a key again.")
        }
    }
}

/// What OpenDive sends and does, agreed at this Mac before a key or real action.
struct OpenDiveSharingSheet: View {
    @ObservedObject var agents: SkydiveAgentHost
    let onDone: () -> Void
    @State private var scope = OpenDiveSettings.ShareScope.startingAppAndDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("What OpenDive shares").font(.title3.bold())
            VStack(alignment: .leading, spacing: 6) {
                ForEach(OpenDiveDisclosure.lines(model: OpenDiveBuild.model), id: \.self) { line in
                    Label(line, systemImage: "circle.fill").labelStyle(BulletLabel())
                }
                Label("Its clicks and typing happen on this Mac's real desktop, after you approve each risky step.",
                      systemImage: "circle.fill").labelStyle(BulletLabel())
                Label("Google may charge your API account for each task.", systemImage: "circle.fill").labelStyle(BulletLabel())
                Label("Freefall's on-this-Mac promise doesn't apply to OpenDive.", systemImage: "circle.fill").labelStyle(BulletLabel())
            }
            .font(.callout)
            Picker("Share", selection: $scope) {
                Text("Only the app and display you send from").tag(OpenDiveSettings.ShareScope.startingAppAndDisplay)
                Text("Everything on that display").tag(OpenDiveSettings.ShareScope.startingDisplay)
            }
            .pickerStyle(.radioGroup)
            if case .awaitingVerification(let why) = agents.openDiveAvailability {
                Text(why).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onDone() }
                Button("I Understand") {
                    agents.acceptOpenDiveSharing(scope: scope)
                    onDone()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { scope = agents.openDive.shareScope }
    }
}

/// The Gemini key goes straight into this Mac's Keychain; the field is cleared and nothing is logged.
struct OpenDiveKeySheet: View {
    @ObservedObject var agents: SkydiveAgentHost
    let onDone: () -> Void
    @State private var key = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Gemini API key").font(.title3.bold())
            Text("Paste a key from Google AI Studio. It's kept in this Mac's Keychain for Moonlid's OpenDive only, never synced, never sent to your phone and never written to logs.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField("API key", text: $key)
                .textContentType(.password)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    key = ""
                    onDone()
                }
                Button("Save in Keychain") {
                    agents.saveOpenDiveKey(key)
                    key = ""
                    onDone()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onDisappear { key = "" }
    }
}

private struct BulletLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.font(.system(size: 4)).foregroundStyle(.secondary)
            configuration.title.fixedSize(horizontal: false, vertical: true)
        }
    }
}
