// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// The choices a new user sees after basic Mac setup, built on SkydiveCore's
// agent model: AgentID, AgentDescriptor, AgentReadiness and AgentCapabilities.
// Nothing here selects, grants or submits anything. Every action is a
// callback the host performs.

import Foundation
import SkydiveCore

// AgentID.openDive is SkydiveCore's: a built-in id an owner-added profile can't take.

/// One thing the user can do from a card or a checklist. The host decides
/// what each does. None grants a permission or submits a task by itself.
public enum ChoiceAction: Hashable, Sendable {
    /// Make this agent the one that gets work. Selection only.
    case select(AgentID)
    /// Show the agent's setup checklist.
    case showSetup(AgentID)
    /// Bring Skydive (ChatGPT) forward on the Mac.
    case openSkydive
    /// Run the host's existing paired-shortcut test for Skydive's voice toggle. Never starts on selection.
    case testTalk
    /// Open BlackHole's download page. The owner installs it; Moonlid never installs drivers.
    case getBlackHole
    /// Moonlid's live-speech settings on the Mac (test phrase, phone consent, input switch).
    case openVoiceSettings
    /// Add (or fix) Skydive's ⌘D voice toggle under Talk to the Focused App. Nothing is pressed until it's tested.
    case addSkydiveTalk
    /// At the owner's click on the Mac: turn off a Skydive that is listening now, once, then read it back.
    case muteSkydiveOnce
    /// Read Skydive's microphone state again and say what was found. Never presses a key.
    case checkSkydiveMic
    /// Open Moonlid's Freefall settings on the Mac (runtime, Ollama, model).
    case openFreefallSettings
    /// The fully fake OpenDive walkthrough. No key, permission or network.
    case tryOpenDiveDemo
    /// Show what OpenDive shares with Google and ask for agreement, on the Mac.
    case reviewOpenDiveSharing
    /// Enter the Gemini API key on the Mac. The phone never sees it.
    case addOpenDiveKey
    /// Delete the stored Gemini key from this Mac's Keychain.
    case removeOpenDiveKey
    /// Open the System Settings pane for a privacy permission. Moonlid never changes it itself.
    case openPrivacySettings(PrivacyPermission)
    /// The owner's explicit "turn on OpenDive on this Mac".
    case enableOpenDive
    /// Use the desktop without an AI agent and finish onboarding.
    case skipForNow
    /// Bring an owner-approved app forward.
    case openApp(AgentID)
    /// Advanced: add an owner-approved app or a reviewed MCP agent profile (the host's existing flows).
    case addApp
    case addAgentProfile
    /// The owner looked at the Mac: the last task is no longer running.
    case confirmStopped
    case refresh

    public var label: String {
        switch self {
        case .select(let id): "Use \(AgentChoiceCatalog.title(for: id))"
        case .showSetup: "Set Up"
        case .openSkydive: "Open Skydive"
        case .testTalk: "Test Paired Shortcut"
        case .getBlackHole: "Get BlackHole…"
        case .openVoiceSettings: "Open Voice Settings"
        case .addSkydiveTalk: "Set Up Hold to Talk"
        case .muteSkydiveOnce: "Mute Skydive Once"
        case .checkSkydiveMic: "Check Skydive Mic"
        case .openFreefallSettings: "Open Freefall Settings"
        case .tryOpenDiveDemo: "Try the Offline Demo"
        case .reviewOpenDiveSharing: "Review What's Shared"
        case .addOpenDiveKey: "Add Gemini API Key"
        case .removeOpenDiveKey: "Remove Gemini Key"
        case .openPrivacySettings(let permission): "Open \(permission.label) Settings"
        case .enableOpenDive: "Turn On OpenDive on This Mac"
        case .skipForNow: "Skip for Now"
        case .openApp: "Open"
        case .addApp: "Add App…"
        case .addAgentProfile: "Add Agent…"
        case .confirmStopped: "I Checked: It Stopped"
        case .refresh: "Check Again"
        }
    }

    /// Read by VoiceOver after the label.
    public var hint: String? {
        switch self {
        case .select: "Selects this agent. It doesn't start a task or ask for permissions."
        case .testTalk: "Checks hold to talk. Listening starts only while you hold."
        case .getBlackHole: "Opens BlackHole's website. You install it yourself; it asks for your password."
        case .addSkydiveTalk: "Adds Skydive's voice shortcut on this Mac. Nothing is pressed until you test it."
        case .muteSkydiveOnce: "Presses Skydive's voice shortcut once, only if Skydive reports it is listening in its tested panel."
        case .checkSkydiveMic: "Reads whether Skydive is listening. It doesn't press anything."
        case .removeOpenDiveKey: "Deletes the key from this Mac's Keychain."
        case .tryOpenDiveDemo: "A simulated run. Nothing is sent and nothing happens on your Mac."
        case .openPrivacySettings: "Opens System Settings. Moonlid doesn't change permissions itself."
        case .enableOpenDive: "Only you, at this Mac, can turn it on."
        case .skipForNow: "Use the desktop now. You can choose an agent later in Settings."
        default: nil
        }
    }
}

public enum PrivacyPermission: String, Hashable, Sendable, CaseIterable {
    case accessibility
    case screenRecording

    public var label: String {
        switch self {
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        }
    }
}

/// How a card's status reads at a glance.
public enum ChoiceTone: String, Sendable {
    case ready, attention, blocked, neutral
}

public struct ChoiceStatus: Equatable, Sendable {
    public var label: String
    public var tone: ChoiceTone

    public init(_ label: String, _ tone: ChoiceTone) {
        self.label = label
        self.tone = tone
    }

    public static let ready = ChoiceStatus("Ready", .ready)
    public static let checking = ChoiceStatus("Checking…", .neutral)
}

/// A control the phone can show for an agent, only when its capabilities say so.
public enum SupportedControl: String, CaseIterable, Sendable {
    case send = "Send"
    case status = "Status"
    case stop = "Stop"
    case approve = "Approve"
    case talk = "Talk"
    case shortcut = "Shortcut"
    case panel = "Panel on screen"
    case open = "Open"

    /// Derived only from what the agent declares; nothing is assumed.
    public static func list(_ capabilities: AgentCapabilities) -> [SupportedControl] {
        var controls: [SupportedControl] = []
        if capabilities.contains(.submitText) { controls.append(.send) }
        if capabilities.contains(.status) { controls.append(.status) }
        if capabilities.contains(.stop) { controls.append(.stop) }
        if capabilities.contains(.approvals) { controls.append(.approve) }
        if !capabilities.isDisjoint(with: [.voiceText, .voiceVirtualMic]) { controls.append(.talk) }
        if capabilities.contains(.shortcut) { controls.append(.shortcut) }
        if capabilities.contains(.onScreenPanel) { controls.append(.panel) }
        if capabilities.contains(.openApp) { controls.append(.open) }
        return controls
    }
}

/// One row in "Which agent do you want to use?".
public struct AgentChoiceCard: Identifiable, Equatable, Sendable {
    public var id: AgentID
    public var title: String
    /// One plain sentence.
    public var sentence: String
    /// "Cloud · Google", "On this Mac", "Through ChatGPT", "No AI".
    public var badge: String
    /// Shown next to the badge when the agent only previews ("Preview").
    public var previewTag: String?
    public var status: ChoiceStatus
    /// The single next action for this card.
    public var nextAction: ChoiceAction?
    public var controls: [SupportedControl]
    /// Selected on the Mac (the coordinator's choice, never a second copy).
    public var isSelected: Bool

    public var accessibilityLabel: String {
        var parts = [title, sentence, badge]
        if let previewTag { parts.append(previewTag) }
        parts.append("Status: \(status.label)")
        if isSelected { parts.append("Selected") }
        return parts.joined(separator: ". ")
    }
}

/// Titles and sentences, kept in one place.
public enum AgentChoiceCatalog {
    public static let question = "Which agent do you want to use?"
    public static let builtIns: [AgentID] = [.skydive, .freefall, .openDive, .manual]

    public static func title(for id: AgentID) -> String {
        switch id {
        case .skydive: "Skydive"
        case .freefall: "Freefall"
        case .openDive: "OpenDive"
        case .manual: "Just my Mac"
        default: id.rawValue
        }
    }

    public static func sentence(for id: AgentID) -> String? {
        switch id {
        case .skydive: "Use Skydive in ChatGPT on this Mac. Hold to talk."
        case .freefall: "Preview actions on this Mac with a local model."
        case .openDive: "Use Gemini to control your Mac. Requires your own Gemini API key."
        case .manual: "View and control the desktop without an AI agent."
        default: nil
        }
    }

    public static func badge(for id: AgentID) -> String? {
        switch id {
        case .skydive: "Through ChatGPT"
        case .freefall: "On this Mac"
        case .openDive: "Cloud · Google"
        case .manual: "No AI"
        default: nil
        }
    }

    /// For agents the owner added (apps and MCP profiles): plain words by kind.
    public static func sentence(for descriptor: AgentDescriptor) -> String {
        if let builtIn = sentence(for: descriptor.id) { return builtIn }
        switch descriptor.kind {
        case .appProfile: return "Open \(descriptor.label) on this Mac. You use it yourself."
        case .adapter: return "A local agent you added on this Mac."
        case .manual, .skydive, .freefall: return descriptor.label
        }
    }
}
