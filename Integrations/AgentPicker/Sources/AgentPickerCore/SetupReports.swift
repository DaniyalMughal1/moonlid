// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// What the Mac reports about each agent's setup, and the checklist built
// from it. Reports are plain values the host fills in from what it already
// knows (SkydiveAgentHost, FreefallAgent, the OpenDive adapter). Nothing
// here probes the system.

import Foundation
import SkydiveCore

// MARK: Reports

public struct SkydiveSetupReport: Equatable, Sendable {
    /// ChatGPT's Mac app is installed (identity only; nothing else is read).
    public var chatGPTInstalled: Bool
    /// The owner confirmed Skydive's panel, typing, submission and Stop work here.
    public var ownerConfirmed: Bool
    /// What "Listen only while held" needs, from the Mac's live-speech and Talk
    /// settings. nil when the host doesn't report it (the picker then shows
    /// only the two steps above).
    public var voice: SkydiveVoiceReport?

    public init(chatGPTInstalled: Bool, ownerConfirmed: Bool, voice: SkydiveVoiceReport? = nil) {
        self.chatGPTInstalled = chatGPTInstalled
        self.ownerConfirmed = ownerConfirmed
        self.voice = voice
    }
}

/// One-hold voice for Skydive: Moonlid turns Skydive's voice on when a press
/// starts and back to Typing when it ends, through the Talk profile the owner
/// tested on this Mac. Every field is read by the host; nothing here probes.
public struct SkydiveVoiceReport: Equatable, Sendable {
    public enum Profile: Equatable, Sendable {
        /// No Talk profile for ChatGPT yet.
        case missing
        /// A profile that doesn't toggle Skydive's voice with a key (its label, e.g. "Audio only").
        case notToggle(String)
        /// The ⌘D toggle is saved but the paired test hasn't passed in Skydive's panel.
        case untested
        case tested
    }

    /// Skydive's microphone as macOS reports it now.
    public enum Listener: Equatable, Sendable {
        case off
        /// Capturing now, whoever started it.
        case on
        /// macOS can't report it on this Mac: Moonlid relies on the tested shortcut pair.
        case unreadable
        /// Moonlid couldn't confirm Skydive stopped after a press, so it presses nothing until checked.
        case uncertain
    }

    public var loopbackInstalled: Bool
    public var proofPassed: Bool
    /// Live speech is allowed for at least one phone.
    public var phoneAllowed: Bool
    /// Skydive hears the phone: "Switch Mac input while talking" is on for a phone, or Skydive's own microphone is BlackHole.
    public var hearsPhone: Bool
    public var accessibility: Bool
    public var profile: Profile
    public var listener: Listener
    /// ChatGPT is running now.
    public var appRunning: Bool

    public init(loopbackInstalled: Bool, proofPassed: Bool, phoneAllowed: Bool, hearsPhone: Bool, accessibility: Bool,
                profile: Profile, listener: Listener, appRunning: Bool) {
        self.loopbackInstalled = loopbackInstalled
        self.proofPassed = proofPassed
        self.phoneAllowed = phoneAllowed
        self.hearsPhone = hearsPhone
        self.accessibility = accessibility
        self.profile = profile
        self.listener = listener
        self.appRunning = appRunning
    }

    /// Every step is done and nothing is listening on its own: a press turns voice on, its release turns it off.
    public var listensOnlyWhileHeld: Bool {
        loopbackInstalled && proofPassed && phoneAllowed && hearsPhone && accessibility && profile == .tested
            && (listener == .off || listener == .unreadable)
    }
}

/// Freefall as the Mac sees it. `liveRefusal` is the current reliability
/// verdict for the chosen weights (FreefallReliability.verdict), never a
/// remembered number.
public enum Connectivity: Equatable, Sendable {
    case online
    case offline
}

/// Everything the picker shows, from the host. `selected` is read from the
/// coordinator: the picker never stores its own copy.
public struct PickerInputs: Equatable, Sendable {
    public var selected: AgentID?
    /// What the Mac's registry offers now.
    public var registered: [AgentDescriptor]
    public var readiness: [AgentID: AgentReadiness]
    public var skydive: SkydiveSetupReport
    public var connectivity: Connectivity
    /// Set while a stop is unconfirmed (AgentCoordinator.Phase.stopUnconfirmed).
    public var stopUnconfirmed: String?

    public init(selected: AgentID?, registered: [AgentDescriptor], readiness: [AgentID: AgentReadiness],
                skydive: SkydiveSetupReport,
                connectivity: Connectivity = .online, stopUnconfirmed: String? = nil) {
        self.selected = selected
        self.registered = registered
        self.readiness = readiness
        self.skydive = skydive
        self.connectivity = connectivity
        self.stopUnconfirmed = stopUnconfirmed
    }

    public func isRegistered(_ id: AgentID) -> Bool { registered.contains { $0.id == id } }
    public func descriptor(_ id: AgentID) -> AgentDescriptor? { registered.first { $0.id == id } }
}

// MARK: Checklist

public struct AgentSetupStep: Identifiable, Equatable, Sendable {
    public enum State: String, Sendable {
        case todo
        case done
        /// Can't be done from here (not in this build, no internet).
        case blocked
        /// Recommended but not required.
        case optional
    }

    public var id: String
    public var title: String
    public var detail: String?
    public var state: State
    public var action: ChoiceAction?

    public init(id: String, title: String, detail: String? = nil, state: State, action: ChoiceAction? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.state = state
        self.action = action
    }
}

public struct SetupChecklist: Equatable, Sendable {
    public var agent: AgentID
    public var title: String
    public var sentence: String
    public var badge: String
    public var status: ChoiceStatus
    /// Only what's left to do (Freefall), or the ordered steps (OpenDive).
    public var steps: [AgentSetupStep]
    /// Plain disclosures: allowance, sharing, charges, supervision.
    public var notes: [String]
    /// Callbacks the host offers here (Open Skydive, Test Talk…).
    public var actions: [ChoiceAction]
    /// Selecting, once the agent can be selected. Never a task, never a permission.
    public var primary: ChoiceAction?
    /// Freefall's "nothing runs on your Mac" notice.
    public var previewNotice: String?
    public var controls: [SupportedControl]

    public var remaining: [AgentSetupStep] { steps.filter { $0.state == .todo || $0.state == .blocked } }
}

/// Builds cards and checklists. Pure: same inputs, same output.
public enum AgentChoicePresenter {
    // MARK: Cards

    public static func cards(_ inputs: PickerInputs, showSelection: Bool = true) -> [AgentChoiceCard] {
        AgentChoiceCatalog.builtIns.compactMap { card(for: $0, inputs, showSelection: showSelection) }
    }

    public static func card(for id: AgentID, _ inputs: PickerInputs, showSelection: Bool = true) -> AgentChoiceCard? {
        guard let list = checklist(for: id, inputs) else { return nil }
        let next: ChoiceAction? = switch id {
        case .manual: .skipForNow
        default: list.remaining.first?.action ?? list.primary ?? list.actions.first
        }
        return AgentChoiceCard(
            id: id, title: list.title, sentence: list.sentence, badge: list.badge,
            status: list.status, nextAction: next.flatMap { inputs.stopUnconfirmed != nil && selects($0) ? nil : $0 },
            controls: list.controls,
            isSelected: showSelection && inputs.selected == id)
    }

    public static func status(_ readiness: AgentReadiness) -> ChoiceStatus {
        switch readiness {
        case .ready: .ready
        case .needsSetup(let what): ChoiceStatus(what, .attention)
        case .needsFix(let fix): ChoiceStatus(fix, .attention)
        case .unavailable(let why): ChoiceStatus(why, .blocked)
        case .checking: .checking
        }
    }

    // MARK: Checklists

    public static func checklist(for id: AgentID, _ inputs: PickerInputs) -> SetupChecklist? {
        let list: SetupChecklist? = switch id {
        case .skydive: skydive(inputs)
        case .manual: manual(inputs)
        default: nil
        }
        guard var list, inputs.stopUnconfirmed != nil else { return list }
        // The coordinator refuses to switch until the owner confirms the stop,
        // so nothing here offers a selection. The banner's confirm is the action.
        list.primary = nil
        list.actions.removeAll(where: selects)
        for index in list.steps.indices where list.steps[index].action.map(selects) == true {
            list.steps[index].action = nil
        }
        return list
    }

    /// Actions that change the selected agent.
    public static func selects(_ action: ChoiceAction) -> Bool {
        switch action {
        case .select, .skipForNow: true
        default: false
        }
    }

    static func controls(_ id: AgentID, _ inputs: PickerInputs, fallback: AgentCapabilities) -> [SupportedControl] {
        SupportedControl.list(inputs.descriptor(id)?.capabilities ?? fallback)
    }

    static func skydive(_ inputs: PickerInputs) -> SetupChecklist {
        let report = inputs.skydive
        var steps: [AgentSetupStep] = []
        var status: ChoiceStatus
        if !report.chatGPTInstalled {
            steps.append(AgentSetupStep(id: "skydive.app", title: "Install ChatGPT for Mac",
                                   detail: "Skydive runs inside ChatGPT. Moonlid doesn't install it.", state: .blocked))
            status = ChoiceStatus("ChatGPT isn't installed on this Mac", .blocked)
        } else if !report.ownerConfirmed {
            steps.append(AgentSetupStep(id: "skydive.confirm", title: "Open Skydive with its voice off",
                                   detail: "Start it in Typing (or muted). Then confirm in Moonlid's Settings that typing, sending and Stop work.",
                                   state: .todo, action: .openSkydive))
            status = ChoiceStatus("Open Skydive once to check it", .attention)
        } else {
            status = inputs.readiness[.skydive].map(Self.status) ?? .ready
        }
        var notes = ["Listening uses your ChatGPT allowance.",
                     "Moonlid doesn't ask for your ChatGPT sign-in or any key.",
                     "Choosing Skydive doesn't start listening. Talk starts only while you hold."]
        if report.chatGPTInstalled, let voice = report.voice {
            let voiceSteps = Self.skydiveVoiceSteps(voice)
            steps += voiceSteps
            if report.ownerConfirmed, status.tone == .ready {
                switch voice.listener {
                case .on: status = ChoiceStatus("Skydive is listening now", .attention)
                case .uncertain: status = ChoiceStatus("Check Skydive's mic", .attention)
                case .off, .unreadable:
                    status = voiceSteps.isEmpty ? ChoiceStatus("Listens only while you hold", .ready)
                        : ChoiceStatus(voiceSteps.count == 1 ? "1 voice step left" : "\(voiceSteps.count) voice steps left", .attention)
                }
            }
            notes = [
                "Listen only while held (recommended): Moonlid turns on Skydive's voice when you press Talk and back to Typing when you let go. A task Skydive already started keeps going.",
                "Listening uses your ChatGPT allowance, and a task that keeps going after you let go may still use it. Moonlid can't promise it uses nothing.",
                "Hands-free is a separate choice on the iPhone: Skydive keeps listening until you mute it, using your allowance the whole time.",
                "Moonlid doesn't ask for your ChatGPT sign-in or any key.",
                "Choosing Skydive doesn't start listening. Talk starts only while you hold.",
            ]
            if voice.listener == .unreadable {
                notes.append("This Mac can't report whether Skydive is listening, so Moonlid relies on the shortcut you tested and presses it back only in the same Skydive panel.")
            }
        }
        let selectable = inputs.isRegistered(.skydive) && report.chatGPTInstalled
        var actions: [ChoiceAction] = report.chatGPTInstalled ? [.openSkydive, .testTalk] : [.refresh]
        if report.voice != nil, report.chatGPTInstalled { actions.append(.checkSkydiveMic) }
        return SetupChecklist(
            agent: .skydive, title: "Skydive", sentence: AgentChoiceCatalog.sentence(for: .skydive)!,
            badge: AgentChoiceCatalog.badge(for: .skydive)!, status: status, steps: steps,
            notes: notes, actions: actions,
            primary: selectable ? .select(.skydive) : nil, previewNotice: nil,
            controls: controls(.skydive, inputs, fallback: [.onScreenPanel, .shortcut, .voiceVirtualMic]))
    }

    /// One step per missing requirement for "Listen only while held", each with one action.
    static func skydiveVoiceSteps(_ voice: SkydiveVoiceReport) -> [AgentSetupStep] {
        var steps: [AgentSetupStep] = []
        if !voice.loopbackInstalled {
            steps.append(AgentSetupStep(id: "skydive.blackhole", title: "Install BlackHole 2ch",
                                        detail: "A free audio driver that carries your iPhone's voice to Skydive. You install it; it asks for your password.",
                                        state: .todo, action: .getBlackHole))
        } else if !voice.proofPassed {
            steps.append(AgentSetupStep(id: "skydive.proof", title: "Play the test phrase",
                                        detail: "Start Skydive listening, play the phrase into BlackHole 2ch, and tick Skydive heard it. Then turn Skydive's voice off again.",
                                        state: .todo, action: .openVoiceSettings))
        }
        if voice.loopbackInstalled, !voice.hearsPhone {
            steps.append(AgentSetupStep(id: "skydive.input", title: "Let Skydive hear your iPhone",
                                        detail: "Turn on Switch Mac input while talking for your iPhone, unless Skydive's own microphone is BlackHole 2ch.",
                                        state: .todo, action: .openVoiceSettings))
        }
        if voice.loopbackInstalled, !voice.phoneAllowed {
            steps.append(AgentSetupStep(id: "skydive.phone", title: "Allow live speech from your iPhone",
                                        detail: "Connect your iPhone first. Only phones you allow can send their voice.",
                                        state: .todo, action: .openVoiceSettings))
        }
        switch voice.profile {
        case .missing:
            steps.append(AgentSetupStep(id: "skydive.talk", title: "Set up Listen only while held",
                                        detail: "Adds Skydive's ⌘D voice toggle under Talk to the Focused App. Nothing is pressed until you test it.",
                                        state: .todo, action: .addSkydiveTalk))
        case .notToggle(let label):
            steps.append(AgentSetupStep(id: "skydive.talk", title: "Use Skydive's voice toggle",
                                        detail: "Skydive is set to \(label). Choose Toggle with ⌘D so it listens only while you hold.",
                                        state: .todo, action: .addSkydiveTalk))
        case .untested, .tested:
            break
        }
        if !voice.accessibility {
            steps.append(AgentSetupStep(id: "skydive.accessibility", title: "Allow Accessibility for Moonlid",
                                        detail: "Moonlid needs it to press Skydive's voice shortcut. You grant it in System Settings.",
                                        state: .todo, action: .openPrivacySettings(.accessibility)))
        }
        if voice.profile == .untested {
            steps.append(AgentSetupStep(id: "skydive.test", title: "Test Skydive's ⌘D once",
                                        detail: "Open Skydive's panel with its voice off, then press to start and press to stop. Until then Talk sends audio only.",
                                        state: .todo, action: .testTalk))
        }
        switch voice.listener {
        case .on:
            let canMute = voice.profile == .tested && voice.accessibility && voice.appRunning
            steps.append(AgentSetupStep(id: "skydive.listening", title: "Skydive is listening now",
                                        detail: canMute
                                            ? "It's using your allowance. Mute it once from here before Moonlid takes over, or turn its voice off in Skydive's panel."
                                            : "It's using your allowance. Turn its voice off in Skydive's panel, then check again.",
                                        state: .todo, action: canMute ? .muteSkydiveOnce : .checkSkydiveMic))
        case .uncertain:
            steps.append(AgentSetupStep(id: "skydive.uncertain", title: "Check Skydive's microphone",
                                        detail: "Moonlid couldn't confirm Skydive stopped listening, so it won't press ⌘D again until you check.",
                                        state: .todo, action: .checkSkydiveMic))
        case .off, .unreadable:
            break
        }
        return steps
    }

    static func manual(_ inputs: PickerInputs) -> SetupChecklist {
        SetupChecklist(
            agent: .manual, title: "Just my Mac", sentence: AgentChoiceCatalog.sentence(for: .manual)!,
            badge: AgentChoiceCatalog.badge(for: .manual)!, status: .ready, steps: [],
            notes: ["No model, key or virtual audio device needed. You can choose an agent later in Settings."],
            actions: [.skipForNow], primary: .select(.manual), previewNotice: nil, controls: [])
    }

}
