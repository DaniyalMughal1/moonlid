// Skydive Remote: Mac settings for one-hold Talk. Profiles live on this Mac
// only; the phone never sends a key, an app or a profile.

import AgentPickerCore
import AppKit
import SkydiveCore
import SkydiveMac
import SwiftUI

struct SkydiveTalkSection: View {
    @ObservedObject var host: SkydiveHost
    @State private var editing: TalkProfile?
    @State private var testing: TalkProfile?
    @State private var listenerNote: String?
    @State private var muting = false

    var body: some View {
        Section {
            Text("Hold the mic button on the iPhone to talk into the app in front on this Mac. Apps with a profile below also get their own voice shortcut pressed for you; any other app gets audio only, and terminals never get keys. Once Skydive is set up below, a hold talks to Skydive through its own microphone control, whichever app is in front, unless that app has its own profile.")
                .font(.caption).foregroundStyle(.secondary)
            SkydiveHoldBanner(host: host)
            ForEach(host.talkProfiles.profiles) { profile in
                profileRow(profile)
            }
            HStack {
                Menu("Add App") {
                    ForEach(addable, id: \.bundleID) { app in
                        Button(app.name) { editing = draft(bundleID: app.bundleID, name: app.name) }
                    }
                }
                .fixedSize()
                if let note = host.talkNote {
                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Text("Moonlid presses a shortcut only for a press you hold, only into the app and window that were in front when you started, and only with Control and Accessibility allowed. It never presses Return and never pastes.")
                .font(.caption).foregroundStyle(.secondary)
            DictationRow(host: host, agents: host.agents)
        } header: {
            Text("Talk to the Focused App")
        }
        .sheet(item: $editing) { profile in
            TalkProfileEditor(profile: profile, onSave: { host.saveTalkProfile($0); editing = nil },
                              onCancel: { editing = nil })
        }
        .sheet(item: $testing) { profile in
            PairedShortcutTest(profile: profile, onFinish: { passed, windowKind in
                host.setTalkPairTested(passed, id: profile.id, windowKind: windowKind)
                testing = nil
            }, micState: { host.testMicState(profile) }, leftOpenNote: { host.testLeftOpenNote(profile) })
        }
    }

    @ViewBuilder
    private func profileRow(_ profile: TalkProfile) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(profile.targetLabel)
                Spacer()
                Text(profile.behavior.label).foregroundStyle(.secondary)
            }
            if profile.behavior.sendsKeys {
                Text(testNote(profile))
                    .font(.caption).foregroundStyle(profile.pairTested ? Color.secondary : Color.orange)
            }
            if host.isTalkDisarmed(profile.id) {
                Label("Moonlid isn't sure whether \(profile.appName) is still listening, so it won't press the shortcut again. Check the app, then reset.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            if SkydiveApp.isSkydive(profile.bundleID), let listenerNote {
                Text(listenerNote).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Edit") { editing = profile }
                if profile.behavior.sendsKeys, profile.shortcut?.hidUsage != nil {
                    Button("Test Paired Shortcut…") { testing = profile }
                }
                if SkydiveApp.isSkydive(profile.bundleID) {
                    // Reads Skydive's microphone; presses nothing.
                    Button(ChoiceAction.checkSkydiveMic.label) { listenerNote = host.checkSkydiveMic() }
                    // One tested toggle, only when Skydive reports listening in its tested panel.
                    Button(ChoiceAction.muteSkydiveOnce.label) {
                        muting = true
                        Task {
                            listenerNote = await host.muteSkydiveOnce()
                            muting = false
                        }
                    }
                    .disabled(muting)
                }
                if host.isTalkDisarmed(profile.id) {
                    Button("Reset Voice State") { host.resetVoiceState(id: profile.id) }
                }
                Spacer()
                Button("Remove", role: .destructive) { host.removeTalkProfile(id: profile.id) }
            }
            .controlSize(.small)
        }
    }

    private func testNote(_ profile: TalkProfile) -> String {
        if profile.pairTested {
            return profile.testedWindowKind == .panel ? "Shortcut tested in the app's panel on this Mac." : "Shortcut tested on this Mac."
        }
        if TalkPresets.keysNeedTestedWindow(profile.bundleID) {
            return "Not tested yet: Talk sends audio only until you test the shortcut with Skydive's panel in front."
        }
        return "Not tested yet. Until you test it, Moonlid presses it only when it can see whether the app is listening, and sends audio only otherwise."
    }

    private struct AppChoice { let bundleID: String; let name: String }

    /// The suggested apps, then the regular apps running now, without ones already set up.
    private var addable: [AppChoice] {
        // Skydive's own app when installed (its panel and microphone live there), else ChatGPT's.
        let skydive = NSWorkspace.shared.urlForApplication(withBundleIdentifier: SkydiveApp.bundleID) != nil
            ? SkydiveApp.bundleID : TalkPresets.chatGPTBundleID
        var list = [AppChoice(bundleID: skydive, name: "Skydive"),
                    AppChoice(bundleID: TalkPresets.claudeBundleID, name: "Claude")]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            // Skydive and ChatGPT share the one Skydive profile.
            guard let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier, !SkydiveApp.isSkydive(id),
                  !list.contains(where: { $0.bundleID == id }) else { continue }
            list.append(AppChoice(bundleID: id, name: app.localizedName ?? id))
        }
        return list.filter { choice in
            host.talkProfiles.profile(for: choice.bundleID) == nil
                && !(SkydiveApp.isSkydive(choice.bundleID) && host.skydiveTalkProfile != nil)
        }
    }

    private func draft(bundleID: String, name: String) -> TalkProfile {
        TalkPresets.suggestion(bundleID: bundleID, appName: name)
            ?? TalkProfile(bundleID: bundleID, appName: name, shortcut: nil, behavior: .audioOnly)
    }
}

/// Behavior, the app's own shortcut (recorded here), audio path and start lead.
private struct TalkProfileEditor: View {
    @State var profile: TalkProfile
    let onSave: (TalkProfile) -> Void
    let onCancel: () -> Void
    @State private var recording = false
    @State private var monitor: Any?
    @State private var problem: String?

    var body: some View {
        Form {
            Section(profile.appName) {
                if TalkPresets.isTerminal(profile.bundleID) {
                    Text("Terminals get audio only: Moonlid can't tell which program inside has the focus, so it never presses keys there.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker("When you hold Talk", selection: $profile.behavior) {
                        ForEach(TalkBehavior.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Text(behaviorHelp).font(.caption).foregroundStyle(.secondary)
                    if profile.behavior.sendsKeys {
                        HStack {
                            Text("The app's voice shortcut")
                            Spacer()
                            Button(recording ? "Press the shortcut…" : (profile.shortcut?.symbolLabel ?? "Record")) {
                                recording ? stopRecording() : startRecording()
                            }
                        }
                        if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
                        LabeledContent("Wait before audio") {
                            Slider(value: $profile.startLead, in: TalkProfile.leadRange, step: 0.05)
                                .frame(width: 160)
                            Text("\(Int(profile.startLead * 1000)) ms").monospacedDigit()
                        }
                        Text("Only when Moonlid can't see the app start listening. Your first words are held meanwhile, not lost.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Picker("The app hears the phone through", selection: $profile.audioPath) {
                    Text("System Default (switched while talking)").tag(TalkAudioPath.systemDefault)
                    Text("Its own microphone setting (BlackHole)").tag(TalkAudioPath.appSelectsLoopback)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button("Cancel", action: { stopRecording(); onCancel() })
                Button("Save") { stopRecording(); onSave(profile) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(profile.behavior.sendsKeys && profile.shortcut?.hidUsage == nil
                              && !TalkPresets.isTerminal(profile.bundleID))
            }
            .padding()
        }
        .onDisappear { stopRecording() }
    }

    private var behaviorHelp: String {
        switch profile.behavior {
        case .toggle: "Pressed once to start (if the app isn't already listening) and once after you let go, only if Moonlid started it."
        case .hold: "Held down while you hold Talk, released when you let go."
        case .startOnly: "Pressed once to start; the app decides when to stop."
        case .audioOnly: "No keys. Use this if the app is always listening."
        }
    }

    private func startRecording() {
        problem = nil
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 0x35, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                stopRecording()   // Esc cancels
                return nil
            }
            var modifiers = KeyCombo.Modifiers()
            let flags = event.modifierFlags
            if flags.contains(.command) { modifiers.insert(.command) }
            if flags.contains(.option) { modifiers.insert(.option) }
            if flags.contains(.control) { modifiers.insert(.control) }
            if flags.contains(.shift) { modifiers.insert(.shift) }
            let label = (event.charactersIgnoringModifiers ?? "").uppercased()
            let combo = KeyCombo(keyCode: event.keyCode, modifiers: modifiers, keyLabel: label.isEmpty ? "Key \(event.keyCode)" : label)
            if combo.hidUsage == nil {
                problem = "Moonlid can't press that key. Choose a letter, number or function key."
            } else if combo == .returnKey || combo.keyCode == 0x24 || combo.keyCode == 0x4C {
                problem = "Return sends messages, so Moonlid never presses it for Talk."
            } else {
                profile.shortcut = combo
            }
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }
}

/// The deliberate one-time test: the app starts visibly off, Moonlid presses
/// the shortcut once to start and once to stop, and the owner confirms both
/// on screen. Only then does Moonlid press a toggle it can't read back.
struct PairedShortcutTest: View {
    let profile: TalkProfile
    /// Passed, and the kind of window the test ran in (keys then go only there).
    let onFinish: (Bool, FocusWindowKind?) -> Void
    /// Whether the app is listening, read on this Mac (unreadable: the owner's answer decides).
    var micState: @MainActor () -> AppMicState = { .unreadable }
    /// After the test: a voice connection it left open, if any, said once.
    var leftOpenNote: @MainActor () -> String? = { nil }
    @State private var step = Step.ready
    @State private var problem: String?
    @State private var testedKind: FocusWindowKind?
    /// Moonlid saw the change itself, not only the owner.
    @State private var seenStart = false
    @State private var seenStop = false
    @State private var watching = false
    @State private var afterNote: String?

    enum Step { case ready, askStarted, readyToStop, askStopped, passed, failed }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Test \(profile.targetLabel)").font(.headline)
            switch step {
            case .ready:
                Text("Open \(profile.appName) and make sure its voice is off"
                     + (TalkPresets.keysNeedTestedWindow(profile.bundleID) ? ", with Skydive's panel open and in front" : "")
                     + ". Moonlid will bring it to the front and press \(profile.shortcut?.symbolLabel ?? "the shortcut") once.")
                Button("Press to Start") {
                    // A test can only see a start from off: with voice already on, nothing is pressed.
                    if micState() == .on {
                        problem = "\(profile.appName)'s voice is already on, so this test couldn't tell whether the shortcut started it. "
                            + "Turn it off in \(profile.appName), then press Start."
                        return
                    }
                    send(next: .askStarted)
                }
            case .askStarted:
                if seenStart {
                    Text("Moonlid saw \(profile.appName) start listening.")
                    Button("Continue") { step = .readyToStop }
                } else if watching {
                    Text("Checking whether \(profile.appName) started listening…")
                } else {
                    Text("Did \(profile.appName) start listening?")
                    HStack {
                        Button("Yes, It Started") { step = .readyToStop }
                        Button("No") { step = .failed }
                    }
                }
            case .readyToStop:
                Text("Now Moonlid presses it once more to stop.")
                Button("Press to Stop") { send(next: .askStopped) }
            case .askStopped:
                if watching {
                    Text("Checking whether \(profile.appName) stopped listening…")
                } else {
                    Text("Did \(profile.appName) stop listening?")
                    HStack {
                        Button("Yes, It Stopped") { finishStop() }
                        Button("No") { step = .failed }
                    }
                }
            case .passed:
                Text("Both worked\(seenStart && seenStop ? ", and Moonlid saw both" : ""). Moonlid will press this shortcut for Talk in \(profile.appName).")
                if let afterNote { Text(afterNote).font(.caption).foregroundStyle(.orange) }
                Button("Use This Shortcut") { onFinish(true, testedKind) }.keyboardShortcut(.defaultAction)
            case .failed:
                Text("Moonlid won't press this shortcut for you. If \(profile.appName) is still listening, turn it off there. Talk still sends audio.")
                Button("Done") { onFinish(false, nil) }
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { onFinish(false, nil) }
            }
        }
        .padding()
        .frame(width: 420)
    }

    private func send(next: Step) {
        problem = nil
        guard let shortcut = profile.shortcut,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: profile.bundleID).first else {
            problem = "Open \(profile.appName) first."
            return
        }
        app.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            // The window the owner is testing in (Skydive's panel, say). Never its title.
            let kind = FocusedAppReader.snapshot().flatMap { $0.bundleID == profile.bundleID ? $0.windowKind : nil }
            switch LocalShortcutTester.press(shortcut, into: profile.bundleID) {
            case nil:
                if next == .askStarted { testedKind = kind }
                step = next
                watch(for: next == .askStarted ? .on : .off)
            case .accessibility?: problem = "Allow Moonlid in System Settings › Privacy & Security › Accessibility first."
            case .notFrontmost?: problem = "\(profile.appName) didn't come to the front. Click it, then try again."
            case .secureInput?: problem = "A password field has secure input on, so nothing was pressed."
            case .noKey?: problem = "Moonlid can't press this key."
            }
        }
    }

    /// Reads the app's state for up to about 2.5 s after a press. Seen: the test records it
    /// (a stop that's seen passes at once). Not seen: the owner's answer decides, as before.
    private func watch(for wanted: AppMicState) {
        guard micState() != .unreadable else { return }
        watching = true
        func poll(_ left: Int) {
            let state = micState()
            if state == wanted {
                watching = false
                if wanted == .on { seenStart = true } else { seenStop = true; finishStop() }
                return
            }
            guard left > 0, state != .unreadable else { watching = false; return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { poll(left - 1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { poll(10) }
    }

    private func finishStop() {
        afterNote = leftOpenNote()
        step = .passed
    }
}

/// Dictate on the iPhone: speech recognized on this Mac only, returned for
/// review, then delivered once. No virtual microphone or input switch is used.
private struct DictationRow: View {
    @ObservedObject var host: SkydiveHost
    @ObservedObject var agents: SkydiveAgentHost

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Dictate")
                Spacer()
                Text(agents.transcriberStatus.message).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
            if agents.transcriberStatus == .needsPermission {
                Button("Allow Speech Recognition…") { Task { await agents.allowSpeechRecognition() } }
                    .controlSize(.small)
            }
            Text("With Dictate chosen by the iPhone's mic, a press is turned into text on this Mac (never on a server) and sent back to the iPhone to review. It never uses the virtual microphone, never changes this Mac's input and never turns on Skydive's microphone. Insert into Skydive on the iPhone types the reviewed text into Skydive's empty prompt field once and reads it back; you send it here.")
                .font(.caption).foregroundStyle(.secondary)
            skydiveChecks
        }
    }

    @ViewBuilder
    private var skydiveChecks: some View {
        let build = host.skydiveWriter.runningBuild()
        let insertVerified = build != nil && host.skydiveInsertChecked
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Skydive delivery")
                Spacer()
                Text(build == nil ? "Skydive isn't running"
                     : insertVerified ? "Insert verified · you send" : "Not checked yet")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Check Panel") { host.checkSkydivePanel() }
                    .help("Reads Skydive's panel structure only: no text is read or typed.")
                Button("Insert Check") { Task { await host.runSkydiveInsertCheck() } }
                    .help("Types a test line into Skydive's empty field, reads it back, then removes it. Nothing is sent.")
                    .disabled(build == nil || host.dictateCheck.working)
                Button("Key Check") { Task { await host.runSkydiveKeyCheck() } }
                    .help("Types a test line, sends one \".\" key to Skydive only, checks it arrived, then removes the line. Never Return; nothing is sent.")
                    .disabled(build == nil || host.dictateCheck.working)
                if insertVerified {
                    Button("Forget") { host.forgetSkydiveDeliveryChecks() }
                }
            }
            .controlSize(.small)
            .accessibilityIdentifier("mac.dictateChecks")
            if let note = host.dictateCheck.note {
                Text(note).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("mac.dictateCheckNote")
            }
            if let survey = host.dictateCheck.survey {
                Text(surveyLine(survey)).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let question = host.dictateCheck.question {
                Text(questionText(question)).font(.caption)
                HStack {
                    Button("Yes") { host.answerDictateQuestion(true) }
                    Button("No") { host.answerDictateQuestion(false) }
                }
                .controlSize(.small)
            }
        }
    }

    private func questionText(_ question: DictateCheckState.Question) -> String {
        switch question {
        case .insertVisible:
            "Did \"\(SkydiveHost.insertCheckText)\" show in Skydive's prompt field for a few seconds, as if you had typed it? (Run the check again while you watch, if you missed it.)"
        }
    }

    private func surveyLine(_ survey: SkydivePanelWriter.Survey) -> String {
        let fields = survey.candidates.map { "\($0.role.replacingOccurrences(of: "AX", with: ""))\($0.editable ? "" : " (read-only)")\($0.placeholderMatches ? " · Skydive placeholder" : "")\($0.characterCount == 0 ? " · empty" : $0.characterCount == nil ? "" : " · has text")" }
        return [
            "Skydive \(survey.version ?? "?") (\(survey.build ?? "?")) · panel \(survey.launcherFound ? "open" : "not found") · dialogs \(survey.dialogs)",
            "Fields: \(fields.isEmpty ? "none" : fields.joined(separator: "; "))",
            "Send control: \(survey.sendButtons == 1 ? (survey.sendEnabled == true ? "on" : "off") : "\(survey.sendButtons) found") · prompts \(survey.promptButtons)",
            "Controls: \(survey.controlNames.isEmpty ? "none" : survey.controlNames.joined(separator: ", "))",
        ].joined(separator: "\n")
    }
}

/// Skydive may still be listening after a release, so the Mac keeps its input on
/// the virtual microphone: shown wherever the input is, with or without a phone.
struct SkydiveHoldBanner: View {
    @ObservedObject var host: SkydiveHost
    @State private var confirmRestore = false
    @State private var note: String?

    static let restoreWarning = "Skydive may still be listening. With your Mac microphone back, it could hear the room and keep using your allowance until you turn its microphone off in its panel."

    var body: some View {
        if let hold = host.skydiveHold {
            VStack(alignment: .leading, spacing: 4) {
                Label(hold.detail, systemImage: "mic.slash.circle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("mac.skydiveHold")
                HStack {
                    Button("Retry Mute") { note = host.retrySkydiveMute() }
                        .accessibilityIdentifier("mac.skydiveRetryMute")
                    if hold.inputHeld {
                        Button("Restore Mac Microphone Now…") { confirmRestore = true }
                            .accessibilityIdentifier("mac.skydiveRestoreMic")
                    }
                }
                .controlSize(.small)
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            .confirmationDialog("Restore the Mac microphone while Skydive may still be listening?",
                                isPresented: $confirmRestore) {
                Button("Restore Mac Microphone", role: .destructive) { host.restoreMacMicrophoneOverSkydive() }
                Button("Keep the Virtual Microphone", role: .cancel) {}
            } message: {
                Text(Self.restoreWarning)
            }
        }
    }
}
