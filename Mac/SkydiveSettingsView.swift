// Skydive Remote (personal fork of MeowDisplay v2.2.0, GPL-3.0): Mac settings
// for availability, the closed-lid screen blackout and live speech from the iPhone.

import AppKit
import SkydiveCore
import SkydiveMac
import SwiftUI

// MARK: Availability (replaces upstream's Keep Mac Available toggle)

struct SkydiveAvailabilityRows: View {
    @ObservedObject var controller: SenderController
    @ObservedObject var host: SkydiveHost
    @State private var customMinutes = 90
    @State private var editingCustom = false

    private enum DurationOption: Hashable { case preset(DurationChoice), custom }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(host.availability.isActive ? Color.green
                          : pendingItems.isEmpty ? Color.secondary.opacity(0.5) : Color.orange)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(host.headline).font(.headline)
                }
                Spacer()
                if host.availability.isActive {
                    Button("Turn Off") { host.stopAvailability() }
                } else {
                    Button("Keep Available") { host.startAvailability() }
                        .keyboardShortcut(.defaultAction)
                }
            }

            Picker("Duration", selection: durationBinding) {
                ForEach(DurationChoice.presets, id: \.self) { choice in
                    Text(choice.label).tag(DurationOption.preset(choice))
                }
                Text("Custom…").tag(DurationOption.custom)
            }
            if editingCustom || !host.preferences.lastChoice.isPreset {
                HStack {
                    Stepper(value: $customMinutes, in: DurationChoice.customRange, step: 5) {
                        Text("\(customMinutes) min")
                    }
                    Button("Use") { host.choose(.minutes(customMinutes)) }
                        .controlSize(.small)
                }
            }
            if host.availability.isActive {
                Text("Changing the duration keeps the Mac available; a timed choice counts from now.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if host.resumedAfterRestart {
                Text("Resumed after the app restarted.").font(.caption).foregroundStyle(.secondary)
            }
            if let end = host.lastEnd, !host.availability.isActive {
                Text("Last ended: \(end.message)").font(.caption).foregroundStyle(.secondary)
            }

            SkydiveSleepStateRows(host: host)

            ForEach(pendingItems, id: \.self) { item in
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(item.message).font(.caption)
                    Spacer()
                    restorationButton(item)
                }
            }

            powerRows

            if let note = host.safetyNote {
                Text(note).font(.caption).foregroundStyle(.orange)
            }
            if let problem = host.problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
            Text("Keeps this Mac from idle sleep while the app runs, for as long as you choose. Closing a MacBook's lid without a display still sleeps it unless Stay Awake with Lid Closed (below) is on; that setting asks for your administrator password and stays until you turn it back off.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear {
            if case .minutes(let m) = host.preferences.lastChoice { customMinutes = m }
        }
    }

    private var pendingItems: [PendingRestoration] {
        if case .restorationPending(let items) = host.availability { return items }
        return []
    }

    private var durationBinding: Binding<DurationOption> {
        Binding(
            get: { editingCustom || !host.preferences.lastChoice.isPreset ? .custom : .preset(host.preferences.lastChoice) },
            set: { option in
                switch option {
                case .preset(let choice):
                    editingCustom = false
                    host.choose(choice)
                case .custom:
                    editingCustom = true
                }
            })
    }

    @ViewBuilder
    private func restorationButton(_ item: PendingRestoration) -> some View {
        switch item {
        case .sleepStillDisabled:
            Button("Turn Sleep Back On…") { controller.setClosedLidAvailability(false) }.controlSize(.small)
        case .brightnessAwaitingLidOpen, .brightnessRestoreFailed:
            Button("Restore Brightness") { host.restorePanel(reason: "requested on the Mac") }.controlSize(.small)
        case .defaultInputNotRestored:
            Button("Restore Mac Microphone Now") { host.restoreMacMicrophoneNow() }.controlSize(.small)
        case .recoveryError:
            Button("Dismiss") { host.dismissRecoveryErrors() }.controlSize(.small)
        case .holdNotReleased:
            Button("Check Again") { host.refreshRestorations() }.controlSize(.small)
        }
    }

    @ViewBuilder
    private var powerRows: some View {
        let policy = host.preferences.power
        HStack {
            Text("Power").foregroundStyle(.secondary)
            Spacer()
            Text(powerText)
        }
        .font(.caption)
        Toggle("Allow on battery", isOn: Binding(
            get: { policy.allowBattery },
            set: { host.setPowerPolicy(PowerPolicy(allowBattery: $0, batteryReserve: policy.batteryReserve)) }))
        if policy.allowBattery {
            Stepper(value: Binding(
                get: { policy.batteryReserve },
                set: { host.setPowerPolicy(PowerPolicy(allowBattery: true, batteryReserve: $0)) }),
                    in: PowerPolicy.reserveRange, step: 5) {
                Text("Stop at \(policy.batteryReserve)% battery")
            }
        } else {
            Text("Power adapter only. Unplugging ends availability.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var powerText: String {
        let p = host.power
        let battery = p.batteryPercent.map { " · \($0)%" } ?? ""
        return "\(p.sourceLabel)\(battery) · heat \(String(describing: p.thermal))"
    }
}

/// The exact sleep situation, never inferred from "the stream is up".
struct SkydiveSleepStateRows: View {
    @ObservedObject var host: SkydiveHost

    var body: some View {
        let sleep = host.sleepReport
        VStack(alignment: .leading, spacing: 2) {
            row("Sleep", sleep.summary)
            row("Idle-sleep hold", sleep.idleHoldActive ? "On (this app)" : "Off")
            row("Lid", lidText)
        }
        .font(.caption)
    }

    private var lidText: String {
        switch host.lid {
        case .open: "Open"
        case .closed: "Closed, no display attached"
        case .closedAtDesk: "Closed, external display attached"
        case .unavailable: "Unknown"
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
    }
}

// MARK: Closed-lid screen

struct SkydiveBlackoutSection: View {
    @ObservedObject var host: SkydiveHost

    var body: some View {
        Section {
            Toggle("Turn the built-in screen dark when the lid closes", isOn: $host.darkenOnLidClose)
            Text("Only while the Mac is kept available. Sets the built-in screen and keyboard backlight to zero after saving their levels, and puts them back when the lid opens, when availability ends or when the app quits. External displays are never touched.")
                .font(.caption).foregroundStyle(.secondary)
            statusRow("Screen", host.backlight[.displayBrightness] ?? .normal)
            statusRow("Keyboard light", host.backlight[.keyboardBacklight] ?? .normal)
            HStack {
                Button("Dim Now and Close Lid") { host.dimNowAndCloseLid() }
                Button("Restore Screen Now") { host.restorePanel(reason: "requested on the Mac") }
            }
            .controlSize(.small)
            Text("Use Dim Now if closing the lid isn't detected. It needs a connected iPhone and puts the screen back by itself if the lid hasn't closed 20 seconds later.")
                .font(.caption).foregroundStyle(.secondary)
        } header: {
            Text("Screen While the Lid Is Closed")
        }
    }

    private func statusRow(_ label: String, _ status: BacklightStatus) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(status.message)
        }
        .font(.caption)
    }
}

// MARK: Live speech

struct SkydiveMicSection: View {
    @ObservedObject var host: SkydiveHost
    @State private var normalMicUID = ""

    var body: some View {
        Section {
            Picker("Virtual microphone", selection: Binding(get: { host.loopbackUID }, set: { host.setLoopbackUID($0) })) {
                ForEach(candidates, id: \.uid) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            if host.loopbackDevice == nil {
                Text("BlackHole 2ch isn't installed. Install it yourself from its developer (see SKYDIVE_SETUP.md); this app never installs audio drivers.")
                    .font(.caption).foregroundStyle(.orange)
            }

            HStack {
                Button(host.proofPlaying ? "Playing…" : "Play Test Phrase") { host.playProofPhrase() }
                    .disabled(host.proofPlaying || host.loopbackDevice == nil)
                Toggle("Skydive heard it", isOn: Binding(get: { host.proofIsCurrent }, set: { host.recordProof($0) }))
                    .disabled(host.loopbackDevice == nil)
            }
            Text(proofText).font(.caption).foregroundStyle(.secondary)

            HStack {
                Text("Status").foregroundStyle(.secondary)
                Spacer()
                Text(host.micSummary)
            }
            .font(.caption)
            if host.mic.isLive {
                ProgressView(value: Double(min(1, host.micLevel * 3)))
                    .accessibilityLabel("Level of audio sent to the virtual microphone")
            }

            if host.peers.isEmpty {
                Text("No iPhone connected.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(host.peers) { peer in
                if let deviceID = peer.deviceID {
                    Toggle("Allow live speech from \(peer.name)", isOn: Binding(
                        get: { host.consent(for: peer) },
                        set: { host.setMicConsent($0, deviceID: deviceID) }))
                    if !peer.features.contains(.micStream) {
                        Text("This iPhone's app doesn't offer live speech yet.").font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Switch Mac input while talking", isOn: Binding(
                        get: { host.borrowsInput(for: peer) },
                        set: { host.setBorrowInput($0, deviceID: deviceID) }))
                        .disabled(host.loopbackDevice == nil)
                }
            }
            if host.peers.contains(where: { host.borrowsInput(for: $0) }) {
                Text("Recommended for apps that use System Default, like Skydive. Only while you hold Talk (or until you mute hands-free) the Mac's input becomes the virtual microphone, then your normal microphone comes back. During that time any other app using System Default also hears the phone.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Text("Mac input").foregroundStyle(.secondary)
                Spacer()
                Text(inputReadout)
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
            if case .pendingRestore(let why) = host.inputStatus {
                Label("Your normal microphone isn't back yet: \(why)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            if case .askForNormalMicrophone(let suggested) = host.inputRepair {
                normalMicrophonePicker(suggested: suggested)
            }
            Button("Restore Mac Microphone Now") { host.restoreMacMicrophoneNow() }
                .controlSize(.small)
                .disabled(!host.currentInputIsLoopback && host.inputStatus == .idle)
            Text("Speech from the iPhone plays only into the virtual microphone, by device. Nothing is recorded, logged or kept, and audio stops when the Mac locks, the phone disconnects or you turn this off.")
                .font(.caption).foregroundStyle(.secondary)
        } header: {
            Text("Live Speech from iPhone")
        }
        .onAppear { host.refreshLoopback() }
    }

    private var inputReadout: String {
        switch host.inputStatus {
        case .switching: "Switching to \(host.loopbackDevice?.name ?? "the virtual microphone")…"
        case .borrowed: "\(host.currentInputName) · while you talk"
        case .restoring: "Putting your microphone back…"
        case .idle, .pendingRestore: host.currentInputName
        }
    }

    /// One time, when the Mac's input is the virtual microphone and nothing
    /// proves Moonlid chose it: never guess the old microphone.
    @ViewBuilder
    private func normalMicrophonePicker(suggested: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("The Mac's input is the virtual microphone, and Moonlid can't tell who chose it. Pick your normal microphone; Moonlid switches to the virtual one only while you talk.")
                .font(.caption)
            Picker("Normal microphone", selection: $normalMicUID) {
                ForEach(host.normalMicrophoneCandidates) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            HStack {
                Button("Use This Microphone") { host.chooseNormalMicrophone(uid: normalMicUID) }
                    .disabled(normalMicUID.isEmpty)
                Button("Keep the Virtual Microphone") { host.keepLoopbackAsInput() }
            }
            .controlSize(.small)
        }
        .onAppear { if normalMicUID.isEmpty { normalMicUID = suggested ?? host.normalMicrophoneCandidates.first?.uid ?? "" } }
    }

    private var candidates: [AudioDevice] {
        var list = host.loopbackCandidates
        if !list.contains(where: { $0.uid == host.loopbackUID }) {
            list.insert(AudioDevice(id: 0, uid: host.loopbackUID, name: "\(host.loopbackUID) (not installed)",
                                    inputChannels: 0, outputChannels: 0), at: 0)
        }
        return list
    }

    private var proofText: String {
        if let date = host.proofDates[host.loopbackUID] {
            return "Checked \(date.formatted(date: .abbreviated, time: .shortened)). Live speech is allowed to use this device."
        }
        return "Before live speech: play the test phrase with Skydive listening on this device, and tick the box only if Skydive heard it."
    }
}

// MARK: Ready to close the lid?

/// The closed-lid checklist (ClosedLidReadiness), refreshed every 2 s while shown.
/// Buttons act only on this Mac and only when clicked.
struct ClosedLidReadinessRows: View {
    @ObservedObject var controller: SenderController
    @ObservedObject var host: SkydiveHost
    @State private var moveNote: String?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let items = host.readiness()
            VStack(alignment: .leading, spacing: 6) {
                Text(ClosedLidReadiness.isReady(items) ? "Ready to close the lid" : "Before you close the lid")
                    .font(.subheadline.weight(.semibold))
                ForEach(items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: symbol(item.level)).foregroundStyle(color(item.level))
                            .accessibilityLabel(item.level == .ready ? "Done" : item.level == .caution ? "Check" : "To do")
                        Text(item.text).font(.caption).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        action(item)
                    }
                }
                if let moveNote { Text(moveNote).font(.caption).foregroundStyle(.secondary) }
                Text("Close it on a hard, ventilated surface, never in a bag.").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func action(_ item: ReadinessItem) -> some View {
        switch item.action {
        case .startAvailability?:
            Button("Start") { host.startAvailability() }.controlSize(.small)
        case .moveWindows?:
            let displays = Set(controller.sessions.compactMap { $0.sender.virtualDisplayID })
            Menu("Move a Window") {
                let windows = PhoneDisplayWindows.movable(to: displays)
                if windows.isEmpty { Text("No other windows to move") }
                ForEach(windows) { window in
                    Button(window.label) { move(window, displays: displays) }
                }
            }
            .controlSize(.small).fixedSize()
        case .stayAwakeWithLidClosed?, .switchToExtend?, nil:
            EmptyView()   // the switch below, or the iPhone's Extend button
        }
    }

    private func move(_ window: PhoneDisplayWindows.Candidate, displays: Set<CGDirectDisplayID>) {
        guard let display = displays.first else { moveNote = "No iPhone display to move it to."; return }
        switch PhoneDisplayWindows.move(window, to: display) {
        case .moved: moveNote = "Moved \(window.appName) to the iPhone display."
        case .needsAccessibility: moveNote = "Moving windows needs Accessibility for Moonlid (Privacy & Security)."
        case .windowGone: moveNote = "That window changed or closed. Try again."
        case .refused: moveNote = "\(window.appName) didn't move. Drag it onto the iPhone display instead."
        }
    }

    private func symbol(_ level: ReadinessItem.Level) -> String {
        switch level {
        case .ready: "checkmark.circle.fill"
        case .caution: "exclamationmark.triangle.fill"
        case .notReady: "circle"
        }
    }

    private func color(_ level: ReadinessItem.Level) -> Color {
        switch level {
        case .ready: .green
        case .caution: .orange
        case .notReady: .secondary
        }
    }
}
