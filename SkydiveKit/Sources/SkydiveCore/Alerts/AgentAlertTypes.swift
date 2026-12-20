import Foundation

// Agent alerts: the Mac watches coding agents the owner follows (Claude Code,
// Codex) on its own, independent of Skydive, Talk, a selected agent, the
// microphone, the stream or a connected phone. When one needs a decision or
// finishes its main turn, the Mac tells the enrolled phone once, then reminds
// on a fixed schedule while the same wait is still verifiably open.
//
// Only minimal metadata ever moves: a source, opaque IDs, a kind and the
// owner's own short label. Never prompts, paths, commands, tool details or
// transcripts.

/// Where a signal came from. Each source is followed separately; one that is
/// unsupported or unavailable never blocks another.
public enum AlertSource: String, Codable, Hashable, Sendable, CaseIterable {
    case claudeCode
    case codex
    case chatGPT
    case claudeChat
    case skydive

    /// The agent's name in banners ("Claude needs permission").
    public var agentName: String {
        switch self {
        case .claudeCode, .claudeChat: "Claude"
        case .codex: "Codex"
        case .chatGPT: "ChatGPT"
        case .skydive: "Skydive"
        }
    }

    /// The source's name in setup ("Claude Code").
    public var setupName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .chatGPT: "ChatGPT"
        case .claudeChat: "Claude (chat)"
        case .skydive: "Skydive"
        }
    }
}

/// What an alert is about.
public enum AlertKind: String, Codable, Hashable, Sendable, CaseIterable {
    /// A tool or sandbox permission is waiting.
    case permission
    /// The agent asked a question (AskUserQuestion, an MCP elicitation).
    case question
    /// A plan is waiting for review.
    case plan
    /// Some other confirmed request for input.
    case input
    /// The main turn ended normally.
    case ready
    /// The turn ended with an error.
    case failed
    /// The turn was interrupted or stopped.
    case interrupted
    /// Only idleness is known (a source with status but no finish event).
    /// An opt-in hint, never "ready".
    case looksIdle
    /// A test the owner asked for.
    case test

    public var needsYou: Bool {
        switch self {
        case .permission, .question, .plan, .input: true
        case .ready, .failed, .interrupted, .looksIdle, .test: false
        }
    }

    /// The cue that announces it: two rising notes for a decision, one soft chime for ready.
    public var cue: AlertCue? {
        switch self {
        case .permission, .question, .plan, .input: .needsYou
        case .ready, .looksIdle: .ready
        case .test: .needsYou
        case .failed, .interrupted: nil
        }
    }

    /// The banner's title. Lock-screen previews stay generic by default, so
    /// this never carries more than the agent's name and the kind.
    public func title(_ source: AlertSource) -> String {
        let name = source.agentName
        switch self {
        case .permission: return "\(name) needs permission"
        case .question: return "\(name) has a question"
        case .plan: return "\(name) has a plan to review"
        case .input: return "\(name) needs your input"
        case .ready: return "\(name) is ready"
        case .failed: return "\(name) stopped with an error"
        case .interrupted: return "\(name) was interrupted"
        case .looksIdle: return "\(name) looks idle"
        case .test: return "Test alert from \(name)"
        }
    }

    /// The fixed local phrase Voice speaks. Nothing from the agent is read aloud.
    public func spoken(_ source: AlertSource) -> String { title(source) }
}

/// The two shipped sounds. File names are fixed: `UNNotificationSound` looks
/// them up by name in the app bundle and in Library/Sounds.
public enum AlertCue: String, Codable, Hashable, Sendable, CaseIterable {
    case needsYou
    case ready

    /// Bundled default, never renamed.
    public var bundledFileName: String {
        switch self {
        case .needsYou: "Moonlid-Needs-You.wav"
        case .ready: "Moonlid-Ready.wav"
        }
    }

    /// The owner's imported replacement, under Library/Sounds on the phone only.
    public var customFileName: String {
        switch self {
        case .needsYou: "Moonlid-Custom-Needs-You.wav"
        case .ready: "Moonlid-Custom-Ready.wav"
        }
    }
}

// MARK: Preferences

/// "Notify me".
public enum NotifyLevel: String, Codable, Hashable, Sendable, CaseIterable {
    case off
    case needsMe
    case needsMeAndFinished

    public var title: String {
        switch self {
        case .off: "Off"
        case .needsMe: "Needs me"
        case .needsMeAndFinished: "Needs me + finished"
        }
    }
}

/// "Reminders" for a request that is still waiting. The Mac owns the timing.
public enum ReminderPlan: Codable, Hashable, Sendable {
    case off
    /// Once at 30 seconds and once at 2 minutes from the first alert, then stop.
    case standard
    /// A single reminder after this many seconds (30, 60 or 300).
    case once(seconds: Int)

    public static let choices: [ReminderPlan] = [.off, .standard, .once(seconds: 30), .once(seconds: 60), .once(seconds: 300)]

    /// Seconds after the first alert.
    public var offsets: [TimeInterval] {
        switch self {
        case .off: []
        case .standard: [30, 120]
        case .once(let seconds): [TimeInterval(min(max(seconds, 10), 600))]
        }
    }

    public var title: String {
        switch self {
        case .off: "Off"
        case .standard: "At 30 s and 2 min"
        case .once(let seconds): seconds < 60 ? "Once after \(seconds) s" : "Once after \(seconds / 60) min"
        }
    }
}

/// "Sound".
public enum AlertSoundMode: String, Codable, Hashable, Sendable, CaseIterable {
    case chime
    case voice
    case silent

    public var title: String {
        switch self {
        case .chime: "Chime"
        case .voice: "Voice"
        case .silent: "Silent"
        }
    }
}

/// The phone's alert settings. The phone owns them; each Mac it enrolls with
/// gets a copy so its reminder timers follow them.
public struct AlertPreferences: Codable, Equatable, Hashable, Sendable {
    public var level: NotifyLevel
    public var reminders: ReminderPlan
    /// A single reminder 5 minutes after a ready alert nobody opened. Off by default.
    public var unseenReadyReminder: Bool
    /// A banner (no sound) when work fails or is interrupted.
    public var failureBanner: Bool
    public var sound: AlertSoundMode
    /// Play sound only when headphones are verified; otherwise a silent banner.
    public var headphonesOnly: Bool
    /// The owner imported their own sound for this cue (the file stays on the phone).
    public var customNeedsYou: Bool
    public var customReady: Bool
    /// Nothing is delivered until then.
    public var mutedUntil: Date?
    /// The phone registered for push through this Mac's relay pair (a build with
    /// the push entitlement and a relay with push on). Off in the default build.
    public var pushReady: Bool

    public init(level: NotifyLevel = .off, reminders: ReminderPlan = .standard, unseenReadyReminder: Bool = false,
                failureBanner: Bool = false, sound: AlertSoundMode = .chime, headphonesOnly: Bool = false,
                customNeedsYou: Bool = false, customReady: Bool = false, mutedUntil: Date? = nil, pushReady: Bool = false) {
        self.level = level
        self.reminders = reminders
        self.unseenReadyReminder = unseenReadyReminder
        self.failureBanner = failureBanner
        self.sound = sound
        self.headphonesOnly = headphonesOnly
        self.customNeedsYou = customNeedsYou
        self.customReady = customReady
        self.mutedUntil = mutedUntil
        self.pushReady = pushReady
    }

    private enum CodingKeys: String, CodingKey {
        case level, reminders, unseenReadyReminder, failureBanner, sound, headphonesOnly, customNeedsYou, customReady,
             mutedUntil, pushReady
    }

    /// Missing fields take their defaults, so either side can add one later.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(level: try c.decodeIfPresent(NotifyLevel.self, forKey: .level) ?? .off,
                  reminders: try c.decodeIfPresent(ReminderPlan.self, forKey: .reminders) ?? .standard,
                  unseenReadyReminder: try c.decodeIfPresent(Bool.self, forKey: .unseenReadyReminder) ?? false,
                  failureBanner: try c.decodeIfPresent(Bool.self, forKey: .failureBanner) ?? false,
                  sound: try c.decodeIfPresent(AlertSoundMode.self, forKey: .sound) ?? .chime,
                  headphonesOnly: try c.decodeIfPresent(Bool.self, forKey: .headphonesOnly) ?? false,
                  customNeedsYou: try c.decodeIfPresent(Bool.self, forKey: .customNeedsYou) ?? false,
                  customReady: try c.decodeIfPresent(Bool.self, forKey: .customReady) ?? false,
                  mutedUntil: try c.decodeIfPresent(Date.self, forKey: .mutedUntil),
                  pushReady: try c.decodeIfPresent(Bool.self, forKey: .pushReady) ?? false)
    }

    public func isMuted(at now: Date) -> Bool { mutedUntil.map { now < $0 } ?? false }

    /// Whether this kind is delivered at all under these settings.
    public func wants(_ kind: AlertKind) -> Bool {
        switch kind {
        case .test: true
        case .permission, .question, .plan, .input: level != .off
        case .ready, .looksIdle: level == .needsMeAndFinished
        case .failed, .interrupted: level == .needsMeAndFinished && failureBanner
        }
    }

    public func usesCustom(_ cue: AlertCue) -> Bool {
        switch cue {
        case .needsYou: customNeedsYou
        case .ready: customReady
        }
    }
}

// MARK: Wire

/// Mac → phone: one alert presentation. `id` is stable for the whole wait (or
/// finished turn); `reminder` is 0 for the first alert and counts up.
public struct AgentAlert: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var reminder: Int
    public var kind: AlertKind
    public var source: AlertSource
    /// Opaque routing ID for the session; the Mac maps it to the source's own ID locally.
    public var session: String
    /// The owner's own short label for the session, when they set one.
    public var label: String?
    public var createdAt: Date
    public var expiresAt: Date
    /// The session's app is frontmost on the (unlocked) Mac: someone viewing
    /// that Mac full-screen is already looking at it.
    public var visibleOnMac: Bool
    /// Tests only: which sound to try.
    public var cueOverride: AlertCue?

    public init(id: String, reminder: Int, kind: AlertKind, source: AlertSource, session: String, label: String? = nil,
                createdAt: Date, expiresAt: Date, visibleOnMac: Bool = false) {
        self.id = id
        self.reminder = reminder
        self.kind = kind
        self.source = source
        self.session = session
        self.label = label
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.visibleOnMac = visibleOnMac
    }

    /// One presentation's identity: the same event's reminders are distinct presentations.
    public var presentationID: String { "\(id).\(reminder)" }

    public var title: String { kind.title(source) }
    public var cue: AlertCue? { cueOverride ?? kind.cue }
}

/// Mac → phone: these alerts are over (answered, cancelled, expired). The
/// phone removes them from the screen and drops anything still deferred.
public struct AlertWithdrawal: Codable, Equatable, Sendable {
    public var ids: [String]
    public init(ids: [String]) { self.ids = ids }
}

/// Phone → Mac: a presentation reached the phone (transport only: never "seen").
public struct AlertReceipt: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var reminder: Int
    public init(id: String, reminder: Int) {
        self.id = id
        self.reminder = reminder
    }
}

/// Phone → Mac: the owner opened the alert's task or acknowledged it.
/// Cancels that event's reminders. Approves nothing.
public struct AlertSeen: Codable, Equatable, Sendable {
    public enum How: String, Codable, Sendable { case opened, acknowledged }
    public var id: String
    public var how: How
    public init(id: String, how: How) {
        self.id = id
        self.how = how
    }
}

/// How the Mac can reach the phone.
public enum AlertDeliveryPath: String, Codable, Hashable, Sendable, CaseIterable {
    /// The existing authenticated link, while it is connected.
    case direct
    /// Visible APNs through the relay's provider (push-enabled builds only).
    case push
}

/// Phone → Mac: "send me a test alert" through one path.
public struct AlertTestRequest: Codable, Equatable, Sendable {
    public var path: AlertDeliveryPath
    public var cue: AlertCue
    public init(path: AlertDeliveryPath, cue: AlertCue) {
        self.path = path
        self.cue = cue
    }
}

/// How well a source can be followed on this Mac right now.
public enum SourceSupport: String, Codable, Hashable, Sendable {
    /// Positive events for waits and finished turns.
    case live
    /// Works with a stated limitation (slower, polling only, waits only).
    case limited
    /// Turned off by the owner.
    case off
    /// Can't be followed here (not installed, no supported events, blocked by policy).
    case unavailable

    public var title: String {
        switch self {
        case .live: "Live"
        case .limited: "Limited"
        case .off: "Off"
        case .unavailable: "Unavailable"
        }
    }
}

public struct AlertSourceStatus: Codable, Equatable, Hashable, Sendable {
    public var source: AlertSource
    public var support: SourceSupport
    /// One line: what works and what doesn't ("Hooks on · status checks with claude agents").
    public var detail: String
    public init(source: AlertSource, support: SourceSupport, detail: String) {
        self.source = source
        self.support = support
        self.detail = detail
    }
}

/// Mac → phone: whether this Mac is watching, what, and how it can reach this phone.
public struct AlertMacStatus: Codable, Equatable, Sendable {
    /// The owner turned monitoring on in the Mac's settings.
    public var monitoring: Bool
    /// This phone is enrolled with this Mac (its "Notify me" isn't Off).
    public var enrolled: Bool
    public var sources: [AlertSourceStatus]
    /// Paths that can reach this phone now ([.direct] while connected; .push when set up).
    public var paths: [AlertDeliveryPath]
    /// Short line for the phone: "While connected", "Connected · push ready".
    public var delivery: String

    public init(monitoring: Bool, enrolled: Bool, sources: [AlertSourceStatus], paths: [AlertDeliveryPath], delivery: String) {
        self.monitoring = monitoring
        self.enrolled = enrolled
        self.sources = sources
        self.paths = paths
        self.delivery = delivery
    }
}
