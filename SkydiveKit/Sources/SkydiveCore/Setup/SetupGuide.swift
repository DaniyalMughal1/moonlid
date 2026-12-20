import Foundation

/// The Mac's "Getting Started" list: only the steps that still apply, in
/// order, each with the one thing to do next. Voice steps appear only when
/// Skydive is the chosen agent. Pure; the Mac reads the facts and acts only
/// when the owner clicks.
public struct SetupFacts: Equatable, Sendable {
    public var screenRecording: Bool
    public var accessibility: Bool
    /// A Moonlid iPhone is visible over Wi-Fi or USB, or already connected.
    public var phoneSeen: Bool
    public var pairedPhones: Int
    /// An iPhone finished the secure handshake and is streaming.
    public var phoneConnected: Bool
    /// That iPhone may use the pointer and keyboard.
    public var controlAllowed: Bool
    /// The owner picked an agent (Manual Desktop counts) at least once.
    public var agentChosen: Bool
    public var agent: AgentID
    public var voice: Voice

    public struct Voice: Equatable, Sendable {
        public var loopbackInstalled: Bool
        public var proofPassed: Bool
        /// Live speech allowed for at least one connected iPhone.
        public var phoneAllowed: Bool
        public init(loopbackInstalled: Bool, proofPassed: Bool, phoneAllowed: Bool) {
            self.loopbackInstalled = loopbackInstalled
            self.proofPassed = proofPassed
            self.phoneAllowed = phoneAllowed
        }
    }

    public init(screenRecording: Bool, accessibility: Bool, phoneSeen: Bool, pairedPhones: Int, phoneConnected: Bool,
                controlAllowed: Bool, agentChosen: Bool, agent: AgentID, voice: Voice) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.phoneSeen = phoneSeen
        self.pairedPhones = pairedPhones
        self.phoneConnected = phoneConnected
        self.controlAllowed = controlAllowed
        self.agentChosen = agentChosen
        self.agent = agent
        self.voice = voice
    }
}

public struct SetupStep: Equatable, Sendable, Identifiable {
    public enum Action: String, Sendable {
        case openScreenRecording, openAccessibility, openLocalNetwork, openDevices, pairNewDevice, chooseAgent,
             getBlackHole, openVoice
    }
    public var id: String
    public var title: String
    public var detail: String
    public var action: Action?
    /// Optional steps never hold up "ready".
    public var optional: Bool

    public init(id: String, title: String, detail: String, action: Action? = nil, optional: Bool = false) {
        self.id = id
        self.title = title
        self.detail = detail
        self.action = action
        self.optional = optional
    }
}

public enum SetupGuide {
    public static func steps(_ f: SetupFacts) -> [SetupStep] {
        var steps: [SetupStep] = []
        if !f.screenRecording {
            steps.append(.init(id: "screen", title: "Allow Screen Recording",
                               detail: "Moonlid needs it to show this Mac on your iPhone. macOS may ask you to reopen Moonlid.",
                               action: .openScreenRecording))
        }
        if !f.phoneConnected {
            // Nobody on the network sees this Mac until its owner opens
            // Pair New Device, so pairing comes before "finding" the iPhone.
            if f.pairedPhones == 0 {
                steps.append(.init(id: "pair", title: "Pair your iPhone",
                                   detail: "Click Pair New Device, then on the iPhone tap Add Mac and choose the name shown here. Check the codes match on both screens. Or plug the iPhone in.",
                                   action: .pairNewDevice))
            } else if !f.phoneSeen {
                steps.append(.init(id: "find", title: "Open Moonlid on your iPhone",
                                   detail: "Same Wi-Fi as this Mac, or plug it in. If it never appears, allow Local Network for Moonlid on both devices.",
                                   action: .openLocalNetwork))
            } else {
                steps.append(.init(id: "connect", title: "Connect your iPhone",
                                   detail: "Keep Moonlid open on the iPhone; it connects on its own, or choose it under Devices.",
                                   action: .openDevices))
            }
        } else if !f.controlAllowed {
            if !f.accessibility {
                steps.append(.init(id: "accessibility", title: "Allow Accessibility to use Control",
                                   detail: "You're watching now. To use the pointer and keyboard from the iPhone, Moonlid needs Accessibility.",
                                   action: .openAccessibility, optional: true))
            } else {
                steps.append(.init(id: "control", title: "Allow Control for this iPhone",
                                   detail: "Tap Request Control on the iPhone, then allow it on this Mac. It's asked for each iPhone.",
                                   optional: true))
            }
        }
        // After the basic permission, and optional: pairing and Manual Desktop never wait for it.
        if !f.agentChosen && f.screenRecording {
            steps.append(.init(id: "agent", title: "Choose how you work",
                               detail: "Skydive, Freefall, OpenDive or just your Mac. Pairing and using this Mac by hand don't need an agent, and choosing one starts nothing.",
                               action: .chooseAgent, optional: true))
        }
        if f.agent == .skydive {
            if !f.voice.loopbackInstalled {
                steps.append(.init(id: "blackhole", title: "Install BlackHole 2ch for voice",
                                   detail: "A free audio driver that carries your iPhone's voice to Skydive. Ask before installing; it needs your password.",
                                   action: .getBlackHole))
            } else if !f.voice.proofPassed {
                steps.append(.init(id: "proof", title: "Play the test phrase",
                                   detail: "Choose BlackHole 2ch as Skydive's microphone, play the phrase, and tick Skydive heard it.",
                                   action: .openVoice))
            } else if f.phoneConnected && !f.voice.phoneAllowed {
                steps.append(.init(id: "speech", title: "Allow live speech from your iPhone",
                                   detail: "Then, on the iPhone, open the Skydive tray, pick your AirPods under Microphone, and hold Talk.",
                                   action: .openVoice))
            }
        }
        return steps
    }

    /// Ready to use the Mac from the iPhone: every non-optional step is done.
    public static func isReady(_ steps: [SetupStep]) -> Bool { !steps.contains { !$0.optional } }
}
