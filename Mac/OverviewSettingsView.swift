import SwiftUI
import SkydiveCore

/// Overview is primarily STATUS — the first thing the user should see, read
/// entirely from `SenderController.activeDisplayEntries`, the same canonical
/// projection Devices → Active Display and the menu bar use.
struct OverviewSettingsView: View {
    @ObservedObject var controller: SenderController
    @ObservedObject var permissions: PermissionMonitor
    let onOpenDisplays: () -> Void
    let onOpenDevices: () -> Void
    let onOpenSystem: () -> Void
    let onOpenDisplayRole: () -> Void

    var body: some View {
        Form {
            GettingStartedSection(controller: controller, host: controller.skydive, permissions: permissions,
                                  onOpenDevices: onOpenDevices, onOpenSystem: onOpenSystem)
            if controller.activeDisplayEntries.isEmpty {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "display")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("No active display")
                                .font(.headline)
                            Text("Ready to connect")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                disconnectedSuggestions
            } else {
                if controller.activeDisplayEntries.count > 1 {
                    Section {
                        Button("Disconnect All") { controller.disconnectAll() }
                    }
                }
                ForEach(controller.activeDisplayEntries) { entry in
                    Section(entry.name) {
                        Text(headline(for: entry))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        LabeledContent("Video", value: entry.videoActive ? String(localized: "Streaming") : String(localized: "Off"))
                        LabeledContent("Audio", value: entry.audioActive ? String(localized: "Streaming") : String(localized: "Off"))
                        LabeledContent("Input", value: entry.allowInput ? String(localized: "Enabled") : String(localized: "Disabled"))

                        if entry.videoWidth > 0, entry.videoHeight > 0 {
                            LabeledContent("Resolution", value: "\(entry.videoWidth) × \(entry.videoHeight)")
                        }
                        LabeledContent("Video Bitrate", value: "\(entry.bitrateBps / 1_000_000) Mbps")

                        LabeledContent("Active Connection", value: entry.routeLabel ?? ActiveConnectionStatus.unknown.label)
                        LabeledContent("Status", value: String(localized: "Authenticated"))

                        HStack {
                            if let session = controller.session(for: entry.id) {
                                if session.canPauseOrResume {
                                    Button(session.isPaused ? "Resume" : "Pause") {
                                        if session.isPaused {
                                            session.sender.resumeDisplay()
                                        } else {
                                            session.sender.pauseDisplay()
                                        }
                                    }
                                    .controlSize(.small)
                                }
                                Button("Reconnect") {
                                    if session.failed {
                                        controller.retry(session)
                                    } else {
                                        session.sender.forceReconnect()
                                    }
                                }
                                .controlSize(.small)
                                Button("Disconnect") { controller.disconnect(session) }
                                    .controlSize(.small)
                            }
                            Button("Open Displays…") { onOpenDisplays() }
                                .controlSize(.small)
                            Spacer()
                        }
                    }
                }
            }
            DisplayRoleSection(controller: controller, onOpenSettings: onOpenDisplayRole)
        }
        .formStyle(.grouped)
    }

    /// Disconnected-state "what can I do now?" — priority: reconnectable
    /// known devices, then unrecognized nearby ones, then (nothing shown)
    /// the true empty state already covered above. Deliberately concise —
    /// this is not a second copy of the Devices page, just enough to act
    /// without leaving Overview; Devices remains where full management
    /// (Forget, all known/nearby rows) lives.
    @ViewBuilder
    private var disconnectedSuggestions: some View {
        let reconnectableKnown = controller.knownDeviceEntries.filter { $0.resolvedTarget != nil }
        // Unpaired devices on the cable only: network devices this Mac
        // isn't paired with are never listed (they pair via Pair New Device).
        let unknownNearby = controller.deviceEntries.filter {
            controller.pairedPeerID(for: $0) == nil && $0.usbTarget != nil
        }

        if !reconnectableKnown.isEmpty {
            Section("Known Devices") {
                ForEach(reconnectableKnown) { entry in
                    HStack {
                        Text(entry.name)
                        Spacer()
                        if let target = entry.resolvedTarget {
                            Button("Connect") { controller.explicitConnect(to: target) }
                                .controlSize(.small)
                        }
                    }
                }
            }
        }

        if !unknownNearby.isEmpty {
            Section("Plugged In") {
                ForEach(unknownNearby) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                            Text(entry.transportLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let target = entry.preferredTarget {
                            if case .wifi(let result) = target, !controller.isPaired(result) {
                                Button("Pair") { controller.pair(result) }
                                    .controlSize(.small)
                            } else {
                                Button("Connect") { controller.explicitConnect(to: target) }
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }
        }

        if !reconnectableKnown.isEmpty || !unknownNearby.isEmpty {
            Section {
                Button("Open Devices…") { onOpenDevices() }
                    .controlSize(.small)
            }
        }
    }

    private func headline(for entry: SenderController.ActiveDisplayEntry) -> String {
        var text = CanonicalRuntimeStatus.entryStatusText(mode: entry.mode, routeLabel: entry.routeLabel, phase: entry.phase)
        if entry.videoWidth > 0, entry.videoHeight > 0 {
            text += "\n\(entry.videoWidth) × \(entry.videoHeight)"
        }
        return text
    }
}

/// "Getting Started": only the setup steps that still apply (SetupGuide), each
/// with one button that opens the right place. Nothing changes until the owner clicks.
struct GettingStartedSection: View {
    @ObservedObject var controller: SenderController
    @ObservedObject var host: SkydiveHost
    @ObservedObject var permissions: PermissionMonitor
    @ObservedObject private var agents: SkydiveAgentHost
    /// The same key the agent host writes when an agent is chosen.
    @AppStorage(SkydiveAgentHost.selectedKey) private var chosenAgent: String?
    let onOpenDevices: () -> Void
    let onOpenSystem: () -> Void

    init(controller: SenderController, host: SkydiveHost, permissions: PermissionMonitor,
         onOpenDevices: @escaping () -> Void, onOpenSystem: @escaping () -> Void) {
        self.controller = controller
        self.host = host
        self.permissions = permissions
        self.agents = host.agents
        self.onOpenDevices = onOpenDevices
        self.onOpenSystem = onOpenSystem
    }

    private var facts: SetupFacts {
        let admitted = controller.sessions.filter { $0.applicationAuthenticated }
        return SetupFacts(
            screenRecording: permissions.screenRecording,
            accessibility: permissions.accessibility,
            phoneSeen: !controller.discovered.isEmpty || !controller.usbDevices.isEmpty || !controller.sessions.isEmpty,
            pairedPhones: TrustStore.shared.allPinnedPeerSPKIs().count,
            phoneConnected: !admitted.isEmpty,
            controlAllowed: admitted.contains {
                EffectiveInputAuthorization.allowed(masterEnabled: controller.allowInput, sessionGranted: $0.sender.hasSessionInputGrant)
            },
            agentChosen: chosenAgent != nil,
            agent: agents.snapshot.selected,
            voice: .init(loopbackInstalled: host.loopbackDevice != nil, proofPassed: host.proofIsCurrent,
                         phoneAllowed: host.peers.contains { host.consent(for: $0) }))
    }

    var body: some View {
        let steps = SetupGuide.steps(facts)
        if !steps.isEmpty {
            Section("Getting Started") {
                ForEach(steps) { step in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: step.optional ? "circle.dashed" : "circle")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(step.title).font(.headline)
                            Text(step.detail).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        button(for: step)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("gettingStarted.\(step.id)")
                }
            }
        }
    }

    @ViewBuilder private func button(for step: SetupStep) -> some View {
        switch step.action {
        case .openScreenRecording?: Button("Open Settings") { permissions.requestScreenRecording() }.controlSize(.small)
        case .openAccessibility?: Button("Open Settings") { permissions.requestAccessibility() }.controlSize(.small)
        case .openLocalNetwork?:
            Button("Local Network…") { PermissionMonitor.openPrivacyPane("Privacy_LocalNetwork") }
                .controlSize(.small)
        case .openDevices?: Button("Devices", action: onOpenDevices).controlSize(.small)
        case .pairNewDevice?:
            Button("Pair New Device") {
                controller.openLocalPairing()
                onOpenDevices()
            }
            .controlSize(.small)
        case .chooseAgent?:
            Menu("Choose") {
                Button("Manual Desktop") {
                    // Already the current agent: selecting it again changes nothing, so just remember the choice.
                    if agents.snapshot.selected == .manual { chosenAgent = AgentID.manual.rawValue }
                    else { Task { await agents.select(.manual) } }
                }
                Button("Skydive (voice)") { Task { await agents.select(.skydive) } }
                Button("Freefall (preview)…", action: onOpenSystem)
            }
            .controlSize(.small).fixedSize()
        case .getBlackHole?: Button("Get BlackHole…") { Self.open("https://existential.audio/blackhole/") }.controlSize(.small)
        case .openVoice?: Button("Voice Settings", action: onOpenSystem).controlSize(.small)
        case nil: EmptyView()
        }
    }

    private static func open(_ string: String) {
        if let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }
}
