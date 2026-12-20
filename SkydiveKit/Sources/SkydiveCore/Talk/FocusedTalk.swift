import Foundation

// MARK: What the Mac sees

/// How the focused window presents itself (Accessibility subrole). Never a title.
public enum FocusWindowKind: String, Codable, Sendable {
    case standard, panel, dialog, unknown
}

/// The focused process and window when a press begins. Identity only: bundle
/// ID, process instance and window number. Contents are never read.
public struct FocusSnapshot: Equatable, Sendable {
    public var bundleID: String
    public var appName: String
    public var pid: Int32
    /// Distinguishes a relaunched app with a reused pid.
    public var launchedAt: Date?
    public var windowNumber: Int?
    public var windowKind: FocusWindowKind
    /// Secure input (a password field) is on: nothing is sent.
    public var secureInput: Bool

    public init(bundleID: String, appName: String, pid: Int32, launchedAt: Date? = nil, windowNumber: Int? = nil,
                windowKind: FocusWindowKind = .standard, secureInput: Bool = false) {
        self.bundleID = bundleID
        self.appName = appName
        self.pid = pid
        self.launchedAt = launchedAt
        self.windowNumber = windowNumber
        self.windowKind = windowKind
        self.secureInput = secureInput
    }

    /// Same app instance and window (a toggle may be sent back only here).
    public func isSameTarget(as other: FocusSnapshot) -> Bool {
        bundleID == other.bundleID && pid == other.pid && launchedAt == other.launchedAt && windowNumber == other.windowNumber
    }
}

/// Whether the app is listening, if it can be read at all.
public enum AppMicState: Equatable, Sendable {
    case on, off, unreadable
}

// MARK: Profiles (stored on the Mac)

/// What one hold does in an app.
public enum TalkBehavior: String, Codable, Sendable, CaseIterable {
    /// The shortcut toggles dictation: once on press (if off), once after release (if Moonlid started it).
    case toggle
    /// The shortcut is held for the press: one key down, one matched release.
    case hold
    /// The shortcut starts dictation; the app may stay on after release.
    case startOnly
    /// No keys: audio only, into whatever the app already listens to.
    case audioOnly

    public var label: String {
        switch self {
        case .toggle: "Toggle"
        case .hold: "Hold"
        case .startOnly: "Start only"
        case .audioOnly: "Audio only"
        }
    }

    public var sendsKeys: Bool { self != .audioOnly }
}

/// How the app hears the phone.
public enum TalkAudioPath: String, Codable, Sendable, CaseIterable {
    /// The app follows the Mac's default input: Moonlid switches it to the loopback only while talking.
    case systemDefault
    /// The app itself is set to the loopback (BlackHole) in its own settings: the Mac's input is left alone.
    case appSelectsLoopback
}

/// The owner's setup for one app, kept on this Mac. The phone never sends a
/// profile, a key, a process or a script: it only asks to talk.
public struct TalkProfile: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var bundleID: String
    public var appName: String
    public var shortcut: KeyCombo?
    public var behavior: TalkBehavior
    public var audioPath: TalkAudioPath
    /// The owner watched one start/stop pair work on screen and opted in.
    /// Required for toggle and start-only when the app's state can't be read.
    public var pairTested: Bool
    /// Seconds between the shortcut and the first audio when the app's state
    /// can't be read back (the app's own start-up). Bounded.
    public var startLead: TimeInterval
    public var createdAt: Date
    /// The kind of window the paired test ran in (Skydive's panel, say). Keys
    /// then go only to that kind of window of the app. nil: any (older profiles).
    public var testedWindowKind: FocusWindowKind?

    public init(id: UUID = UUID(), bundleID: String, appName: String, shortcut: KeyCombo?, behavior: TalkBehavior,
                audioPath: TalkAudioPath = .systemDefault, pairTested: Bool = false, startLead: TimeInterval = 0.3,
                createdAt: Date = Date(), testedWindowKind: FocusWindowKind? = nil) {
        self.id = id
        self.bundleID = bundleID
        self.appName = appName
        self.shortcut = shortcut
        self.behavior = behavior
        self.audioPath = audioPath
        self.pairTested = pairTested
        self.startLead = startLead
        self.createdAt = createdAt
        self.testedWindowKind = testedWindowKind
    }

    public static let leadRange: ClosedRange<TimeInterval> = 0.1...0.8

    /// "Claude · ⌘D", "Skydive · audio only".
    public var targetLabel: String {
        guard behavior.sendsKeys, let shortcut else { return "\(appName) · audio only" }
        return "\(appName) · \(shortcut.symbolLabel)"
    }

    /// A profile that sends keys needs a key; a toggle or start that can't be read back needs a tested pair.
    public func readiness(micState: AppMicState) -> TalkSetupStep? {
        if behavior.sendsKeys, shortcut?.hidUsage == nil { return .addAppOnMac }
        if (behavior == .toggle || behavior == .startOnly), micState == .unreadable, !pairTested { return .testShortcutOnMac }
        // The shortcut only means voice in one window of the app (Skydive's panel): only the test identifies it.
        if behavior.sendsKeys, TalkPresets.keysNeedTestedWindow(bundleID), !pairTested { return .testShortcutOnMac }
        return nil
    }
}

/// Known apps the owner can start from (nothing is active until saved and tested).
public enum TalkPresets {
    /// OpenAI's Skydive lives in the ChatGPT app.
    public static let chatGPTBundleID = "com.openai.chat"
    public static let claudeBundleID = "com.anthropic.claudefordesktop"
    public static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
    ]

    public static func suggestion(bundleID: String, appName: String) -> TalkProfile? {
        switch bundleID {
        case SkydiveApp.bundleID, chatGPTBundleID, "com.openai.codex":
            // Skydive's panel toggles voice with ⌘D; ⌃Space (open/minimize the panel) is a separate action.
            // Moonlid prefers Skydive's own microphone control and keeps ⌘D as the tested fallback.
            TalkProfile(bundleID: bundleID, appName: "Skydive", shortcut: .commandD, behavior: .toggle)
        case claudeBundleID:
            TalkProfile(bundleID: bundleID, appName: "Claude", shortcut: .commandD, behavior: .toggle)
        default:
            nil
        }
    }

    /// Apps where the voice shortcut belongs to one window (ChatGPT: ⌘D is
    /// Skydive's panel, not the main window). Keys wait for the paired test.
    public static func keysNeedTestedWindow(_ bundleID: String) -> Bool { SkydiveApp.isSkydive(bundleID) }

    /// A terminal's bundle ID can't prove Claude Code is the focused program,
    /// so terminals default to reviewed text, never keys.
    public static func isTerminal(_ bundleID: String) -> Bool { terminalBundleIDs.contains(bundleID) }
}

// MARK: Collaborators

/// Posts the profile's keys through the session's input injector, with exact
/// modifiers and its usual authorization and target checks. false = refused.
@MainActor
public protocol TalkKeySink: AnyObject {
    func press(_ combo: KeyCombo, peerID: String) -> Bool
    func down(_ combo: KeyCombo, peerID: String) -> Bool
    func up(_ combo: KeyCombo, peerID: String) -> Bool
}

/// The input switch (InputBorrower conforms).
@MainActor
public protocol InputBorrowing: AnyObject {
    func begin(_ owner: InputBorrower.Owner, loopbackUID: String, completion: @escaping (InputBorrower.BeginOutcome) -> Void)
    @discardableResult func end(token: UUID?) -> InputBorrower.EndOutcome
    /// Ends this owner's borrow even if its switch hasn't been confirmed yet.
    @discardableResult func end(owner: InputBorrower.Owner) -> InputBorrower.EndOutcome
}

extension InputBorrower: InputBorrowing {}

/// What the audio of this press does on the Mac.
public enum TalkAudioCommand: Equatable, Sendable {
    /// Keep accepted packets in a bounded pre-roll (the app is starting).
    case hold
    /// Play the pre-roll once, in order, then pass packets straight through.
    case flow
    /// Drop the pre-roll and anything after it.
    case discard
}

// MARK: Skydive restoration hold

/// Skydive may still be listening after a release, through the Mac's default
/// input. Putting the physical microphone back now could let it hear the
/// room, so the input stays on the virtual microphone (the phone's audio is
/// already cut) until Skydive is confirmed off, it quits, or the owner
/// chooses Restore Mac Microphone Now. Shown on the Mac and the phone.
public struct SkydiveHold: Equatable, Sendable {
    /// The phone whose press this was (nil: the Mac's own Mute Skydive).
    public var peerID: String?
    public var appName: String
    /// The Mac's input is still held on the virtual microphone.
    public var inputHeld: Bool
    public var detail: String

    public init(peerID: String?, appName: String, inputHeld: Bool, detail: String) {
        self.peerID = peerID
        self.appName = appName
        self.inputHeld = inputHeld
        self.detail = detail
    }

    public static let heldDetail = "Phone muted · Check Skydive. It may still be listening, so your Mac keeps the virtual microphone until Skydive's microphone is off."
}

// MARK: Coordinator

/// One hold, one operation: resolve the focused app on the Mac, borrow the
/// input if its profile needs it, start the app once, let the pre-roll
/// through, and on the end close what Moonlid started, then restore the
/// input. Every press ends exactly once, whatever ends it.
///
/// Skydive's profile prefers Skydive's own microphone control (Accessibility):
/// start once on hold, cancel a pending connection or mute a live listener on
/// release, verify it stays off, and only then give the Mac its microphone
/// back. Its tested ⌘D toggle is the fallback only in the tested panel and
/// only when no Accessibility action was attempted for the press.
@MainActor
public final class FocusedTalkCoordinator {
    public struct Hooks {
        public var focus: () -> FocusSnapshot?
        public var profile: (FocusSnapshot) -> TalkProfile?
        /// The first missing precondition for this phone (consent, proof, Control,
        /// Accessibility, lock); `needsKeys` adds Control and Accessibility.
        public var precondition: (_ peerID: String, _ needsKeys: Bool) -> TalkSetupStep?
        /// "Switch Mac input while talking" is on for this phone.
        public var borrowsInput: (_ peerID: String) -> Bool
        /// The Mac's default input is already the virtual microphone (the owner set it
        /// there), so an app that follows it hears the phone without a switch.
        public var inputIsLoopback: () -> Bool
        public var micState: (FocusSnapshot, TalkProfile) -> AppMicState
        public var loopbackUID: () -> String
        public var status: (_ peerID: String, TalkStatusMessage) -> Void
        public var audio: (TalkAudioCommand) -> Void
        public var log: (String) -> Void
        /// Skydive's microphone control on this Mac (nil: none, every press is keys or audio only).
        public var skydive: (any SkydiveMicProbing)?
        /// The profile a press uses when the focused app has none of its own:
        /// Skydive's, once its Talk is set up on the Mac (whichever agent is selected). nil otherwise.
        public var agentProfile: () -> TalkProfile?
        /// Whether Moonlid may still act for this phone's press (nil: the owner at
        /// the Mac): the Mac unlocked, Accessibility granted, Control not withdrawn.
        /// Checked again before every Skydive press, including cleanup.
        public var mayAct: (_ owner: InputBorrower.Owner?) -> Bool
        /// A Skydive restoration hold began, changed or ended.
        public var holdChanged: (SkydiveHold?) -> Void
        /// The input devices (UIDs) the app's processes are recording from right now,
        /// as macOS reports them. nil: not recording yet, or it can't be read.
        public var appInputDevices: (FocusSnapshot) -> [String]?
        /// Seconds of the phone's speech still queued on the Mac (not yet played into the
        /// virtual microphone). A release waits for it before closing the app.
        public var pendingAudio: () -> TimeInterval

        public init(focus: @escaping () -> FocusSnapshot?, profile: @escaping (FocusSnapshot) -> TalkProfile?,
                    precondition: @escaping (String, Bool) -> TalkSetupStep?, borrowsInput: @escaping (String) -> Bool,
                    inputIsLoopback: @escaping () -> Bool = { false },
                    micState: @escaping (FocusSnapshot, TalkProfile) -> AppMicState, loopbackUID: @escaping () -> String,
                    status: @escaping (String, TalkStatusMessage) -> Void, audio: @escaping (TalkAudioCommand) -> Void,
                    log: @escaping (String) -> Void = { _ in }, skydive: (any SkydiveMicProbing)? = nil,
                    agentProfile: @escaping () -> TalkProfile? = { nil },
                    mayAct: @escaping (InputBorrower.Owner?) -> Bool = { _ in true },
                    holdChanged: @escaping (SkydiveHold?) -> Void = { _ in },
                    appInputDevices: @escaping (FocusSnapshot) -> [String]? = { _ in nil },
                    pendingAudio: @escaping () -> TimeInterval = { 0 }) {
            self.focus = focus
            self.profile = profile
            self.precondition = precondition
            self.borrowsInput = borrowsInput
            self.inputIsLoopback = inputIsLoopback
            self.micState = micState
            self.loopbackUID = loopbackUID
            self.status = status
            self.audio = audio
            self.log = log
            self.skydive = skydive
            self.agentProfile = agentProfile
            self.mayAct = mayAct
            self.holdChanged = holdChanged
            self.appInputDevices = appInputDevices
            self.pendingAudio = pendingAudio
        }
    }

    public enum Phase: Equatable, Sendable {
        case borrowing, starting, listening, ending, ended
    }

    /// How a press ended.
    public enum Ending: Equatable, Sendable {
        /// Released normally (end-of-stream or the phone's stop): close what Moonlid started.
        case released
        /// Link lost, watchdog, lock, revocation, sleep, quit: silence now. A toggle goes back
        /// only to the same app and window, with keys still allowed; otherwise a warning.
        case unsafe(String)
    }

    enum Method: Equatable {
        /// The profile's keys (or audio only).
        case app
        /// Skydive's own microphone control.
        case skydiveControl
    }

    struct Press {
        var owner: InputBorrower.Owner
        var mode: TalkMode
        var method: Method = .app
        var target: FocusSnapshot?
        var profile: TalkProfile?
        var skydiveTarget: SkydiveTarget?
        var borrowToken: UUID?
        /// The borrow switched the Mac's default input (its restore puts the physical mic back).
        var switchedInput = false
        var startedByMoonlid = false
        /// Skydive's listener is Moonlid's to close: this press started it, or took it over from the last one.
        var ownsListener = false
        /// The app was already listening when the press began (someone else turned it on):
        /// Moonlid leaves it on, and says so instead of implying it stopped.
        var alreadyListening = false
        var keyHeld = false
        /// Audio only because a step on the Mac is missing (an untested shortcut): said while listening too.
        var hint: String?
        /// Why the press stopped because the app wasn't hearing the phone (said on both devices).
        var inputNote: String?
        var phase: Phase
        var verified = false
        /// What Moonlid started has been closed (toggled back, muted, or handed to the cleanup).
        var closed = false
        /// Waiting for the previous release's Skydive check before starting.
        var waitingForCleanup = false
        /// Started audio-only because no `talkBegin` came in time: a late one upgrades it.
        var legacy = false
        /// Skydive's panel wasn't showing and was opened in the background once for this press.
        var revealed = false
        var timers: [any AvailabilityTimerToken] = []
    }

    /// After a Skydive release: what Moonlid pressed, the off-verification, and the
    /// borrow it still owes back. Outlives the press; never touches a newer one.
    struct Cleanup {
        var epoch: UInt64
        /// The phone the press belonged to (nil: the Mac owner's own Mute Skydive).
        var owner: InputBorrower.Owner?
        /// Who presses now: the press's phone, or whoever asked to retry (nil: the Mac's owner).
        var actor: InputBorrower.Owner?
        /// Who holds the borrow now (a later press may have taken it over and handed it back).
        var borrowOwner: InputBorrower.Owner?
        var token: UUID?
        var inputHeld: Bool
        var appName: String
        var targetLabel: String?
        var target: SkydiveTarget
        var verifier: SkydiveOffVerifier
        var lastPressed: SkydiveMicControl?
        var repressUsed = false
        var held = false
        /// The owner asked to retry: the banner stays while it checks.
        var retrying = false
        var heldIdle = 0
        var heldQuiet = 0
        var verified: Bool
        var timer: (any AvailabilityTimerToken)?
        var inputNote: String? = nil
    }

    /// After a release, the shortest wait before closing the app (the jitter buffer and device lead).
    public static let releaseDrain: TimeInterval = 0.25
    /// The longest wait: a press can run up to 2 s behind (the audio held while the app got
    /// ready plays in full), plus the jitter buffer and the device's lead.
    public static let maxReleaseDrain: TimeInterval = 2.5

    /// How long a release waits before closing the app: until the speech still queued on the
    /// Mac has played (with a little margin), never less than `releaseDrain`, never more than
    /// `maxReleaseDrain`. Closing sooner would cut off the last words.
    public static func releaseDrain(pending: TimeInterval) -> TimeInterval {
        min(max(releaseDrain, pending + 0.1), maxReleaseDrain)
    }
    /// When the app's recording device is checked after it starts listening: once the
    /// app had a moment to follow the switched input, and once more if it wasn't recording yet.
    public static let inputChecks: [TimeInterval] = [0.8, 1.5]
    public static let toggleSettle: TimeInterval = 0.3
    public static let listenPollInterval: TimeInterval = 0.05
    public static let prepareDeadline: TimeInterval = 2.0
    /// Skydive's own start: its connection takes a moment. Then it's ambiguous, never retried.
    public static let skydiveStartDeadline: TimeInterval = 5.0
    /// How long Skydive's panel gets to appear after it was opened in the background.
    public static let revealDeadline: TimeInterval = 1.5
    /// How often a held restoration re-reads Skydive (passively, never pressing).
    public static let holdRecheck: TimeInterval = 2.0

    private let keys: any TalkKeySink
    private let borrower: (any InputBorrowing)?
    private let delays: any ShortDelayScheduling
    private var hooks: Hooks
    private var press: Press?
    private var cleanup: Cleanup?
    private var epochs: UInt64 = 0
    private var quitPressed = false
    /// Profiles whose state became ambiguous (a toggle couldn't be sent back): disarmed until reset on the Mac.
    public private(set) var disarmed: Set<UUID> = []

    public init(keys: any TalkKeySink, borrower: (any InputBorrowing)?, delays: any ShortDelayScheduling, hooks: Hooks) {
        self.keys = keys
        self.borrower = borrower
        self.delays = delays
        self.hooks = hooks
    }

    public var activeOwner: InputBorrower.Owner? { press?.owner }
    public var phase: Phase? { press?.phase }

    /// The restoration hold, if Skydive may still be listening after a release.
    public var hold: SkydiveHold? {
        guard let c = cleanup, c.held || c.retrying else { return nil }
        return SkydiveHold(peerID: c.owner?.peerID, appName: c.appName, inputHeld: c.inputHeld,
                           detail: c.retrying ? "Checking Skydive's microphone…" : SkydiveHold.heldDetail)
    }

    /// Whether a release's Skydive check is still running (before it confirms or holds).
    public var verifyingSkydive: Bool { cleanup.map { !$0.held } ?? false }

    /// "Reset voice state" on the Mac: the owner checked the app is off.
    public func resetVoiceState(profileID: UUID) { disarmed.remove(profileID) }

    // MARK: Begin

    enum Resolution {
        case blocked(TalkSetupStep, String)
        case audioOnly(FocusSnapshot, TalkAudioPath, hint: String)
        case app(FocusSnapshot, TalkProfile)
        case skydive(FocusSnapshot, TalkProfile, SkydiveTarget)
    }

    /// A held press arrived (`talkBegin`), or a legacy audio-only press (`legacy`: no app, no keys).
    public func begin(_ owner: InputBorrower.Owner, mode: TalkMode, legacy: Bool = false) {
        if let current = press {
            if current.owner == owner {
                // The phone's talkBegin can land after the Mac stopped waiting for it (a slow
                // link) and started the press audio-only: it becomes the full press now.
                if current.legacy, !legacy, current.phase == .borrowing || current.phase == .listening {
                    upgradeLegacy(mode: mode)
                }
                return // otherwise a duplicate begin
            }
            // A newer press from the same phone replaces the old one; another phone waits its turn.
            guard current.owner.peerID == owner.peerID else {
                hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .blocked, target: nil,
                                                             detail: "Another device is talking to this Mac", setup: .busy))
                return
            }
        }
        let resolution = legacy ? nil : resolve(owner)
        let inherited = retireCurrent(for: resolution)
        var next = Press(owner: owner, mode: mode, phase: .borrowing)
        next.legacy = legacy
        hooks.audio(.hold)
        guard let resolution else {
            press = next
            borrowIfNeeded(path: .systemDefault, label: nil)
            return
        }
        switch resolution {
        case .blocked(let step, let detail):
            return block(owner, step, detail)
        case .audioOnly(let focus, let path, let hint):
            return beginAudioOnly(next, focus: focus, path: path, hint: hint)
        case .app(let focus, let profile):
            next.target = focus
            next.profile = profile
            if inherited == .toggleOn { next.startedByMoonlid = true }
            press = next
            hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .preparing, target: profile.targetLabel,
                                                         detail: "Getting \(profile.appName) ready"))
            armPrepareDeadline(owner, Self.prepareDeadline, name: profile.appName)
            borrowIfNeeded(path: profile.audioPath, label: profile.targetLabel)
        case .skydive(let focus, let profile, let target):
            next.method = .skydiveControl
            next.target = focus
            next.profile = profile
            next.skydiveTarget = target
            if inherited == .listener { next.ownsListener = true }
            press = next
            hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .preparing, target: profile.targetLabel,
                                                         detail: "Connecting to \(profile.appName)…"))
            let wait = SkydiveOffVerifier.interval * Double(SkydiveOffVerifier.maxSamples) + Self.skydiveStartDeadline + 1
            armPrepareDeadline(owner, wait, name: profile.appName)
            borrowIfNeeded(path: profile.audioPath, label: profile.targetLabel)
        }
    }

    /// The press began audio-only (no talkBegin yet) and its talkBegin has now arrived: resolve
    /// it as an on-time talkBegin would have been, keeping its borrow. Audio is held again
    /// until the app is ready, as for any press.
    private func upgradeLegacy(mode: TalkMode) {
        guard var p = press, p.legacy else { return }
        let owner = p.owner
        hooks.log("focusedTalk: talkBegin arrived after the press started audio-only; it becomes a Talk press")
        let deadline: TimeInterval
        switch resolve(owner) {
        case .blocked(let step, let detail):
            return block(owner, step, detail)
        case .audioOnly:
            // Nothing to press: it already is an audio-only press.
            p.legacy = false
            press = p
            return
        case .app(let focus, let profile):
            p.target = focus
            p.profile = profile
            deadline = Self.prepareDeadline
        case .skydive(let focus, let profile, let target):
            p.method = .skydiveControl
            p.target = focus
            p.profile = profile
            p.skydiveTarget = target
            deadline = SkydiveOffVerifier.interval * Double(SkydiveOffVerifier.maxSamples) + Self.skydiveStartDeadline + 1
        }
        cancelTimers(&p)
        p.legacy = false
        p.mode = mode
        // Still switching the input: its completion starts the app, as for any press.
        let borrowDone = p.phase != .borrowing
        if borrowDone { p.phase = .starting }
        press = p
        hooks.audio(.hold)
        let name = p.profile?.appName ?? "The app"
        hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .preparing, target: p.profile?.targetLabel,
                                                     detail: p.method == .skydiveControl ? "Connecting to \(name)…" : "Getting \(name) ready"))
        armPrepareDeadline(owner, deadline, name: name)
        if borrowDone { startApp() }
    }

    /// A late Dictate begin for a press that had started audio-only: Dictate takes the press
    /// over (no app, no input switch), so the audio-only part gives the input back quietly.
    /// No status goes to the phone: an "ended" would stop its microphone.
    public func withdrawLegacy(_ owner: InputBorrower.Owner) {
        guard var p = press, p.owner == owner, p.legacy else { return }
        hooks.log("focusedTalk: Dictate began after the press started audio-only; the input goes back")
        cancelTimers(&p)
        press = nil
        if let token = p.borrowToken { returnBorrow(token, owner: owner) } else { endBorrow(owner: owner) }
        hooks.audio(.discard)
    }

    private func armPrepareDeadline(_ owner: InputBorrower.Owner, _ seconds: TimeInterval, name: String) {
        arm(seconds) { [weak self] in
            guard let self, let p = self.press, p.owner == owner, p.phase == .borrowing || p.phase == .starting else { return }
            self.end(owner, .unsafe("\(name) didn't get ready in time"))
        }
    }

    /// Which app and how, decided before anything is touched.
    private func resolve(_ owner: InputBorrower.Owner) -> Resolution {
        guard let focus = hooks.focus() else {
            return .blocked(.focusApp, "Click the app you want to talk to on the Mac first.")
        }
        if focus.secureInput {
            return .blocked(.secureField, "A password field is focused on the Mac. Nothing was sent.")
        }
        let own = hooks.profile(focus)
        if own == nil, hooks.skydive != nil, let agent = hooks.agentProfile() {
            // Skydive's Talk is set up and the app in front has none of its own:
            // the hold is for Skydive, whichever app is in front.
            return resolveSkydive(owner, focus: focus, profile: agent)
        }
        guard let profile = own else {
            if TalkPresets.isTerminal(focus.bundleID) {
                return .blocked(.addAppOnMac,
                                "\(focus.appName) is a terminal: Moonlid won't press keys there. Use Dictate text, or add \(focus.appName) on the Mac for audio only.")
            }
            // No profile: the app hears the phone as before, and gets no keys.
            return .audioOnly(focus, .systemDefault, hint: "No keys: add \(focus.appName) on the Mac for one-hold voice")
        }
        if hooks.skydive != nil, SkydiveApp.isSkydive(profile.bundleID) {
            return resolveSkydive(owner, focus: focus, profile: profile)
        }
        return resolveApp(owner, focus: focus, profile: profile)
    }

    /// The profile's own keys: a tested pair in its tested window, or audio only.
    private func resolveApp(_ owner: InputBorrower.Owner, focus: FocusSnapshot, profile: TalkProfile) -> Resolution {
        if disarmed.contains(profile.id) {
            return .blocked(.testShortcutOnMac, "\(profile.appName)'s voice state is unknown. Check it's off, then Reset voice state on the Mac.")
        }
        let micState = hooks.micState(focus, profile)
        if let step = profile.readiness(micState: micState) {
            // Not opted in yet: audio only, no keys, and say what unlocks one-hold voice.
            return .audioOnly(focus, profile.audioPath, hint: step == .testShortcutOnMac
                ? "No keys: Test \(profile.appName)'s paired shortcut on the Mac for one-hold voice"
                : "No keys: set \(profile.appName)'s shortcut on the Mac")
        }
        if profile.behavior.sendsKeys, let tested = profile.testedWindowKind, focus.windowKind != tested {
            return .blocked(.focusApp, "Bring the \(profile.appName) window you tested to the front"
                            + (tested == .panel ? " (its panel)" : "") + ", then hold again.")
        }
        if let step = hooks.precondition(owner.peerID, profile.behavior.sendsKeys) {
            return .blocked(step, Self.message(step))
        }
        if let step = routeStep(owner, path: profile.audioPath) {
            return .blocked(step, Self.message(step))
        }
        return .app(focus, profile)
    }

    /// Skydive's own microphone control when it can be read; otherwise its tested
    /// ⌘D, only in the tested panel itself (no Accessibility action was attempted).
    private func resolveSkydive(_ owner: InputBorrower.Owner, focus: FocusSnapshot, profile: TalkProfile) -> Resolution {
        guard let probe = hooks.skydive else { return resolveApp(owner, focus: focus, profile: profile) }
        if let step = hooks.precondition(owner.peerID, true) { return .blocked(step, Self.message(step)) }
        guard let target = probe.target() else {
            return .blocked(.focusApp, "Open Skydive on the Mac first. Moonlid doesn't open it for you.")
        }
        if let c = cleanup, c.held {
            // An earlier release couldn't confirm Skydive off: only a readable control may continue.
            if case .unknown = probe.read() {
                return .blocked(.focusApp, "Skydive may still be listening and its microphone can't be read. Use Retry Mute or Restore Mac Microphone on the Mac.")
            }
            return .skydive(focus, profile, target)
        }
        switch probe.read() {
        case .notRunning:
            return .blocked(.focusApp, "Open Skydive on the Mac first. Moonlid doesn't open it for you.")
        case .idle:
            // Skydive itself reports its microphone off: a toggle disarmed by an old ⌘D press is safe again.
            disarmed.remove(profile.id)
            return .skydive(focus, profile, target)
        case .connecting, .live:
            return .skydive(focus, profile, target)
        case .unknown(let why):
            if SkydiveApp.isSkydive(focus.bundleID) {
                hooks.log("focusedTalk: skydive control unreadable (\(why.rawValue)); tested shortcut only")
                return resolveApp(owner, focus: focus, profile: profile)
            }
            // The panel is closed or hidden: the start opens it in the background and reads again.
            if Self.panelNotShowing(why) { return .skydive(focus, profile, target) }
            return .blocked(.focusApp, Self.unreadableOutsidePanel(why))
        }
    }

    /// A reading that opening Skydive's panel can fix: no window, or no microphone control in it.
    static func panelNotShowing(_ why: SkydiveMicUnknown) -> Bool { why == .noPanel || why == .noControl }

    static func unreadableOutsidePanel(_ why: SkydiveMicUnknown) -> String {
        "Moonlid can't read Skydive's microphone control (\(phrase(why))), so nothing was pressed. "
            + "Bring Skydive's panel to the front to use its tested ⌘D, or use the panel."
    }

    enum Inherited: Equatable { case toggleOn, listener }

    /// The previous press from this phone, when a newer one begins. If it is
    /// still live or draining in the same app instance, the newer press keeps
    /// what it started: no stop and no second start in between (two quick
    /// holds, or a stop that never arrived). Otherwise it is closed now.
    private func retireCurrent(for resolution: Resolution?) -> Inherited? {
        guard let current = press else { return nil }
        if !current.closed, current.phase == .listening || current.phase == .ending, let profile = current.profile {
            var adopt: Inherited?
            switch (current.method, resolution) {
            case (.skydiveControl, .skydive(_, let next, let target)?):
                if current.ownsListener, next.id == profile.id, current.skydiveTarget == target { adopt = .listener }
            case (.app, .app(let focus, let next)?):
                if current.startedByMoonlid, profile.behavior == .toggle, next.id == profile.id,
                   current.target?.isSameTarget(as: focus) == true { adopt = .toggleOn }
            default:
                break
            }
            if let adopt {
                var old = current
                cancelTimers(&old)
                press = nil
                hooks.log("focusedTalk: next press continues the last one")
                hooks.status(old.owner.peerID, TalkStatusMessage(generation: old.owner.press, phase: .ended, target: profile.targetLabel,
                                                                 detail: "Continued by your next press", verified: old.verified))
                return adopt
            }
        }
        if current.phase == .ending {
            // Released but not closed yet (its drain was pending): close it now, not never.
            if !current.closed {
                var old = current
                cancelTimers(&old)
                closeApp(old, unsafe: nil)
            }
            // Closed and settling: it finishes on its own; the new press takes its borrow over.
        } else {
            end(current.owner, .unsafe("A new press started"))
        }
        if press?.owner == current.owner { press = nil }
        return nil
    }

    /// The app hears the phone (through the switched input or its own
    /// BlackHole setting), and nothing is pressed.
    private func beginAudioOnly(_ start: Press, focus: FocusSnapshot, path: TalkAudioPath, hint: String) {
        var next = start
        let owner = next.owner
        if let step = hooks.precondition(owner.peerID, false) ?? routeStep(owner, path: path) {
            return block(owner, step, Self.message(step))
        }
        next.target = focus
        next.profile = nil
        next.hint = hint
        press = next
        let label = "\(focus.appName) · audio only"
        hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .preparing, target: label, detail: hint))
        borrowIfNeeded(path: path, label: label)
    }

    /// Whether the app will hear the phone at all. An app that follows the Mac's
    /// default input hears the room, not the phone, unless this phone's input
    /// switch is on or the default input already is the virtual microphone:
    /// then nothing is pressed and the phone shows the one missing step.
    /// (Skydive keeps its own route; legacy audio-only presses are unchanged.)
    private func routeStep(_ owner: InputBorrower.Owner, path: TalkAudioPath) -> TalkSetupStep? {
        guard path == .systemDefault, borrower != nil else { return nil }
        if hooks.borrowsInput(owner.peerID) || hooks.inputIsLoopback() { return nil }
        return .switchInput
    }

    private func borrowIfNeeded(path: TalkAudioPath, label: String?) {
        guard let owner = press?.owner else { return }
        guard path == .systemDefault, hooks.borrowsInput(owner.peerID), let borrower else {
            return startApp()
        }
        borrower.begin(owner, loopbackUID: hooks.loopbackUID()) { [weak self] outcome in
            guard let self, let p = self.press, p.owner == owner, p.phase == .borrowing else {
                // The press ended (or was replaced) while switching: give the borrow back,
                // unless an unresolved Skydive check still needs the input held.
                switch outcome {
                case .ready(let token), .alreadySelected(let token): self?.returnBorrow(token, owner: owner)
                case .failed: break
                }
                return
            }
            switch outcome {
            case .ready(let token), .alreadySelected(let token):
                self.press?.borrowToken = token
                if case .ready = outcome { self.press?.switchedInput = true }
                self.hooks.log(outcome == .ready(token: token)
                    ? "focusedTalk: input borrowed (switched to the phone)"
                    : "focusedTalk: input borrowed (the phone was already the input; nothing to give back)")
                // A Skydive check that was waiting on its borrow now waits on this press's.
                if var c = self.cleanup, c.token != token { c.token = nil; self.cleanup = c }
                self.startApp()
            case .failed(let why):
                self.hooks.log("focusedTalk: input switch failed")
                self.block(owner, .inputSwitchFailed, "The Mac's input couldn't switch to the phone: \(why).")
            }
        }
    }

    /// Recheck, then the shortcut (or Skydive's control), then let the audio through.
    private func startApp() {
        guard var p = press else { return }
        if p.method == .skydiveControl { return startSkydive() }
        guard let profile = p.profile, let target = p.target else {
            // Audio only: a legacy press, or an app without a profile.
            press = p
            return becomeListening(verified: false)
        }
        // Recheck at dispatch: same app and window, keys still allowed.
        guard let now = hooks.focus(), now.isSameTarget(as: target), !now.secureInput else {
            return end(p.owner, .unsafe("The focused app changed before Talk started"))
        }
        if let step = hooks.precondition(p.owner.peerID, profile.behavior.sendsKeys) {
            return end(p.owner, .unsafe(Self.message(step)))
        }
        let state = hooks.micState(target, profile)
        p.phase = .starting
        var continued = false
        switch profile.behavior {
        case .toggle:
            if p.startedByMoonlid {
                continued = true
                // Continued from the last press: it's already on, nothing to press.
            } else if state == .on {
                p.startedByMoonlid = false // already listening: stream only, leave it as it was
                p.alreadyListening = true
            } else if let combo = profile.shortcut, keys.press(combo, peerID: p.owner.peerID) {
                p.startedByMoonlid = true
            } else {
                press = p
                return end(p.owner, .unsafe("The shortcut couldn't be sent"))
            }
        case .startOnly:
            p.alreadyListening = state == .on
            if state != .on {
                guard let combo = profile.shortcut, keys.press(combo, peerID: p.owner.peerID) else {
                    press = p
                    return end(p.owner, .unsafe("The shortcut couldn't be sent"))
                }
            }
        case .hold:
            guard let combo = profile.shortcut, keys.down(combo, peerID: p.owner.peerID) else {
                press = p
                return end(p.owner, .unsafe("The shortcut couldn't be sent"))
            }
            p.keyHeld = true
        case .audioOnly:
            break
        }
        press = p
        if profile.behavior.sendsKeys && state != .on && !continued {
            waitForListening(started: Date(), lead: min(max(profile.startLead, TalkProfile.leadRange.lowerBound),
                                                         TalkProfile.leadRange.upperBound))
        } else {
            becomeListening(verified: state == .on)
        }
    }

    /// Polls the app's state (bounded) when it can be read; otherwise waits the profile's start lead.
    private func waitForListening(started: Date, lead: TimeInterval) {
        guard let p = press, let profile = p.profile, let target = p.target else { return }
        let owner = p.owner
        if hooks.micState(target, profile) == .unreadable {
            arm(lead) { [weak self] in
                guard let self, self.press?.owner == owner, self.press?.phase == .starting else { return }
                self.becomeListening(verified: false)
            }
            return
        }
        var polls = 0
        let maxPolls = Int((TalkProfile.leadRange.upperBound / Self.listenPollInterval).rounded())
        func poll() {
            guard let p = press, p.owner == owner, p.phase == .starting, let profile = p.profile, let target = p.target else { return }
            if hooks.micState(target, profile) == .on { return becomeListening(verified: true) }
            polls += 1
            if polls >= maxPolls { return becomeListening(verified: false) }
            arm(Self.listenPollInterval) { poll() }
        }
        poll()
    }

    // MARK: Skydive start

    /// Skydive's own control: start once if it reports muted, then "Connecting"
    /// until Skydive itself reports listening. Never a second start, never ⌘D
    /// after an Accessibility action, never ⌃Space.
    private func startSkydive() {
        guard var p = press, let probe = hooks.skydive, let target = p.skydiveTarget else { return }
        let owner = p.owner
        if let c = cleanup, !c.held {
            // The last release is still being checked: start from what that check settles.
            p.waitingForCleanup = true
            press = p
            return
        }
        guard probe.target() == target else { return end(owner, .unsafe("Skydive restarted before Talk started")) }
        if let step = hooks.precondition(owner.peerID, true) { return end(owner, .unsafe(Self.message(step))) }
        let reading = probe.read()
        if case .unknown(let why) = reading, Self.panelNotShowing(why), !p.revealed {
            // Running, but its panel isn't showing (you're away, another app is in front):
            // open it in the background and read again. Nothing is pressed meanwhile.
            p.revealed = true
            p.phase = .starting
            press = p
            hooks.log("focusedTalk: skydive panel not showing (\(why.rawValue)); opening it in the background")
            probe.reveal(target)
            return waitForPanel(owner)
        }
        if cleanup != nil {
            // A hold from an earlier release: this press takes the listener (and the input) over.
            switch reading {
            case .live, .connecting:
                p.ownsListener = true
                absorbCleanup()
            case .idle, .notRunning:
                absorbCleanup()
            case .unknown:
                press = p
                return block(owner, .focusApp, "Skydive may still be listening and its microphone can't be read. Use Retry Mute or Restore Mac Microphone on the Mac.")
            }
        }
        p.phase = .starting
        switch reading {
        case .live:
            if !p.ownsListener { p.alreadyListening = true }
            press = p
            becomeListening(verified: true)
        case .connecting:
            // Someone else's connection is theirs to keep; one Moonlid started is Moonlid's to close.
            if !p.ownsListener { p.alreadyListening = true }
            press = p
            waitForSkydive(owner, until: Self.skydiveStartDeadline)
        case .idle:
            guard hooks.mayAct(owner), probe.press(.start, in: target) else {
                press = p
                return end(owner, .unsafe("Skydive's microphone couldn't be started. Nothing else was pressed."))
            }
            hooks.log("focusedTalk: skydive start pressed")
            p.ownsListener = true
            press = p
            waitForSkydive(owner, until: Self.skydiveStartDeadline)
        case .notRunning:
            press = p
            end(owner, .unsafe("Skydive isn't running"))
        case .unknown(let why):
            press = p
            if p.revealed, Self.panelNotShowing(why) {
                // Opened, and still nothing to read: as before, nothing is pressed.
                hooks.log("focusedTalk: skydive panel still not readable after opening it")
                return block(owner, .focusApp, Self.unreadableOutsidePanel(why))
            }
            end(owner, .unsafe("Skydive's microphone control can't be read (\(Self.phrase(why)))"))
        }
    }

    /// Reads until Skydive's opened panel shows its control (bounded), then starts from that reading.
    private func waitForPanel(_ owner: InputBorrower.Owner) {
        var waited: TimeInterval = 0
        func poll() {
            guard let p = press, p.owner == owner, p.phase == .starting, p.revealed, let probe = hooks.skydive else { return }
            waited += SkydiveOffVerifier.interval
            if case .unknown(let why) = probe.read(), Self.panelNotShowing(why), waited < Self.revealDeadline {
                return arm(SkydiveOffVerifier.interval) { poll() }
            }
            startSkydive()
        }
        arm(SkydiveOffVerifier.interval) { poll() }
    }

    /// "Connecting" until Skydive reports listening. A timeout is ambiguous: the
    /// release cleanup handles a connection that goes live late.
    private func waitForSkydive(_ owner: InputBorrower.Owner, until deadline: TimeInterval) {
        var waited: TimeInterval = 0
        func poll() {
            guard let p = press, p.owner == owner, p.phase == .starting, let probe = hooks.skydive,
                  let target = p.skydiveTarget else { return }
            guard probe.target() == target else { return end(owner, .unsafe("Skydive quit while connecting")) }
            if probe.read() == .live { return becomeListening(verified: true) }
            waited += SkydiveOffVerifier.interval
            if waited >= deadline {
                return end(owner, .unsafe("Skydive didn't confirm it's listening, so Moonlid stopped and checked it"))
            }
            arm(SkydiveOffVerifier.interval) { poll() }
        }
        poll()
    }

    /// A press that waited for the last release's check continues from its outcome.
    private func resumeWaitingPress() {
        guard var p = press, p.waitingForCleanup else { return }
        p.waitingForCleanup = false
        press = p
        startSkydive()
    }

    /// This press continues an earlier, unresolved release: it owns the listener and the input now.
    private func absorbCleanup() {
        guard var c = cleanup else { return }
        c.timer?.cancel()
        cleanup = nil
        if c.held || c.retrying { hooks.holdChanged(nil) }
        c.timer = nil
    }

    private func becomeListening(verified: Bool) {
        guard var p = press else { return }
        p.phase = .listening
        p.verified = verified
        press = p
        hooks.audio(.flow)
        let label = p.profile?.targetLabel ?? p.target.map { "\($0.appName) · audio only" }
        let detail: String
        if p.alreadyListening {
            detail = "Already listening · it stays on after you let go"
        } else if p.method == .skydiveControl {
            detail = "Skydive listening"
        } else if p.profile?.behavior.sendsKeys == true {
            detail = verified ? "Listening" : "Shortcut sent · speak"
        } else if let hint = p.hint, !verified {
            // The app doesn't start listening on its own: say what would make it.
            detail = hint
        } else {
            detail = verified ? "Listening" : "Audio only · speak"
        }
        hooks.status(p.owner.peerID, TalkStatusMessage(
            generation: p.owner.press, phase: .listening, target: label, detail: detail, verified: verified))
        if Self.recordingTarget(p) != nil { scheduleInputCheck(p.owner, attempt: 0) }
    }

    /// The process whose recording device says whether the phone is heard: the focused app.
    /// Not on Skydive's route: macOS never names the device Skydive records from (every real
    /// check there came back unknown), so it would only poll Core Audio for nothing.
    static func recordingTarget(_ p: Press) -> FocusSnapshot? {
        p.method == .skydiveControl ? nil : p.target
    }

    // MARK: Does the app hear the phone?

    public enum AppInputCheck: Equatable, Sendable {
        /// Recording from the virtual microphone: it hears the phone.
        case hearsPhone
        /// Recording, but only from other devices (the Mac's own microphone, say).
        case otherMicrophone
        /// Not recording yet, or macOS can't say.
        case unknown
    }

    public static func inputCheck(devices: [String]?, loopbackUID: String) -> AppInputCheck {
        guard let devices, !devices.isEmpty else { return .unknown }
        return devices.contains(loopbackUID) ? .hearsPhone : .otherMicrophone
    }

    public static func otherMicrophoneNote(_ appName: String) -> String {
        "\(appName) is recording from another microphone on the Mac, not your iPhone, so Moonlid stopped. "
            + "Its voice session started before the input switched: end it in \(appName), then hold again."
    }

    /// An app keeps the device its voice session opened with. One that began on the
    /// Mac's own microphone hears the room faintly, never the phone: stop, and say so.
    private func scheduleInputCheck(_ owner: InputBorrower.Owner, attempt: Int) {
        guard attempt < Self.inputChecks.count else { return }
        arm(Self.inputChecks[attempt]) { [weak self] in
            guard let self, var p = self.press, p.owner == owner, p.phase == .listening,
                  let target = Self.recordingTarget(p) else { return }
            switch Self.inputCheck(devices: self.hooks.appInputDevices(target), loopbackUID: self.hooks.loopbackUID()) {
            case .hearsPhone:
                self.hooks.log("focusedTalk: app input=phone")
            case .unknown:
                if attempt + 1 < Self.inputChecks.count {
                    self.scheduleInputCheck(owner, attempt: attempt + 1)
                } else {
                    self.hooks.log("focusedTalk: app input=unknown")
                }
            case .otherMicrophone:
                self.hooks.log("focusedTalk: app input=otherMicrophone")
                let note = Self.otherMicrophoneNote(p.profile?.appName ?? target.appName)
                p.inputNote = note
                self.press = p
                self.end(owner, .unsafe(note))
            }
        }
    }

    // MARK: End

    /// Ends the press once. Later calls for the same press, or calls for an older press, do nothing.
    public func end(_ owner: InputBorrower.Owner, _ ending: Ending) {
        guard var p = press, p.owner == owner, p.phase != .ending, p.phase != .ended else { return }
        cancelTimers(&p)
        p.phase = .ending
        press = p
        let profile = p.profile
        let wasListening = p.borrowToken != nil || p.startedByMoonlid || p.keyHeld || p.ownsListener
        switch ending {
        case .released:
            hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .ending, target: profile?.targetLabel,
                                                         detail: "Finishing"))
            // Already-accepted audio plays out (all of it, bounded); then close what Moonlid started.
            arm(Self.releaseDrain(pending: hooks.pendingAudio())) { [weak self] in
                guard let self, let current = self.press, current.owner == owner, current.phase == .ending else { return }
                self.closeApp(current, unsafe: nil)
            }
        case .unsafe(let why):
            hooks.audio(.discard)
            hooks.log("focusedTalk: ended unsafely (\(wasListening ? "after start" : "before start"))")
            closeApp(p, unsafe: why)
        }
    }

    /// The owner picked another mic, or the phone changed: same as unsafe.
    public func endAny(_ why: String) {
        if let owner = press?.owner { end(owner, .unsafe(why)) }
    }

    private func closeApp(_ ending: Press, unsafe: String?) {
        var p = ending
        p.closed = true
        if press?.owner == p.owner { press = p }
        if p.method == .skydiveControl { return closeSkydive(p, unsafe: unsafe) }
        let owner = p.owner
        var mayStillListen = false
        if let profile = p.profile, let combo = profile.shortcut {
            if p.keyHeld {
                _ = keys.up(combo, peerID: owner.peerID)
                p.keyHeld = false
            }
            if p.startedByMoonlid, profile.behavior == .toggle {
                // Only the same app and window, only if keys are still allowed, only if it isn't already off.
                let sameTarget = p.target.flatMap { t in hooks.focus().map { $0.isSameTarget(as: t) } } ?? false
                let keysOK = hooks.precondition(owner.peerID, true) == nil
                let state = p.target.map { hooks.micState($0, profile) } ?? .unreadable
                if sameTarget && keysOK && state != .off {
                    if !keys.press(combo, peerID: owner.peerID) { mayStillListen = true }
                } else if state != .off {
                    mayStillListen = true
                }
            }
            if profile.behavior == .startOnly { mayStillListen = true }
            if mayStillListen, profile.behavior == .toggle { disarmed.insert(profile.id) }
        }
        p.startedByMoonlid = false
        if press?.owner == owner { press = p }
        let done = p
        let finish: @MainActor () -> Void = { [weak self] in self?.finishPress(done, mayStillListen: mayStillListen, unsafe: unsafe) }
        // A normal finish lets the app close its dictation before the physical mic comes back.
        if unsafe == nil, p.profile?.behavior.sendsKeys == true { _ = delays.after(Self.toggleSettle, finish) } else { finish() }
    }

    /// The press is over: give the input back (unless a Skydive check still holds it) and say how it ended.
    private func finishPress(_ p: Press, mayStillListen: Bool, unsafe: String?, detail override: String? = nil) {
        let owner = p.owner
        let isCurrent = press?.owner == owner
        let skydiveHold = mayStillListen && p.profile.map { SkydiveApp.isSkydive($0.bundleID) } == true
            && p.switchedInput && p.skydiveTarget == nil
        if let token = p.borrowToken {
            if skydiveHold, let target = hooks.skydive?.target() {
                // ⌘D couldn't confirm Skydive off: hold the input like the control path does.
                startHold(owner: owner, token: token, appName: p.profile?.appName ?? "Skydive",
                          targetLabel: p.profile?.targetLabel, target: target, verified: p.verified)
            } else {
                returnBorrow(token, owner: owner)
            }
        } else if isCurrent {
            endBorrow(owner: owner) // still switching: cancel it, undo a late landing
        }
        if isCurrent {
            hooks.audio(.discard)
            press = nil
        }
        if skydiveHold, cleanup?.held == true { return }
        let name = p.profile?.appName ?? "The app"
        // Not Moonlid's to stop, but still listening: never report it as off.
        let leftOn = p.alreadyListening && !mayStillListen
        // "May still be listening" outranks why the press stopped: it's the one that needs action now.
        let detail = override ?? (mayStillListen
            ? "\(name) may still be listening. Check it on the Mac and turn its microphone off there."
            : p.inputNote ?? (leftOn ? "\(name) was already listening before you pressed, so Moonlid left it on. Turn it off there when you're done."
            : (unsafe ?? "Done")))
        hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .ended, target: p.profile?.targetLabel,
                                                     detail: detail, verified: p.verified,
                                                     mayStillListen: mayStillListen || leftOn))
    }

    /// Ends a borrow, unless an unresolved Skydive check still needs the Mac's
    /// input held: then the check keeps it and gives it back when it resolves.
    private func returnBorrow(_ token: UUID, owner: InputBorrower.Owner) {
        if var c = cleanup, c.inputHeld, c.token == nil || c.borrowOwner == owner || c.token == token {
            c.token = token
            c.borrowOwner = owner
            cleanup = c
            return
        }
        endBorrow(token: token)
    }

    /// Ends the borrow and logs what happened to the Mac's input (a fixed word, never a device name).
    private func endBorrow(token: UUID) {
        guard let borrower else { return }
        logReturn(borrower.end(token: token))
    }

    private func endBorrow(owner: InputBorrower.Owner) {
        guard let borrower else { return }
        logReturn(borrower.end(owner: owner))
    }

    private func logReturn(_ outcome: InputBorrower.EndOutcome) {
        let word = switch outcome {
        case .restored: "restored"
        case .restoring: "restoring"
        case .changedByOwner: "changedByOwner"
        case .nothingToDo: "nothingToDo"
        case .pending: "pending"
        }
        hooks.log("focusedTalk: input given back outcome=\(word)")
    }

    // MARK: Skydive release

    /// Cut the phone's audio, then close only what Moonlid started: cancel its
    /// pending connection or mute its live listener, through Skydive's verified
    /// control. Never stop the task, minimize Skydive, or press an idle button.
    private func closeSkydive(_ p: Press, unsafe: String?) {
        let owner = p.owner
        guard p.ownsListener, let target = p.skydiveTarget, let profile = p.profile else {
            // Nothing Moonlid started (a listener that was already on stays on, and says so).
            return finishPress(p, mayStillListen: false, unsafe: unsafe)
        }
        if press?.owner == owner {
            hooks.audio(.discard)
            press = nil
        }
        hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .ending, target: profile.targetLabel,
                                                     detail: "Muting Skydive…", verified: p.verified))
        if let previous = cleanup {
            // An older release's check is superseded by this one (same listener).
            previous.timer?.cancel()
            if previous.held || previous.retrying { hooks.holdChanged(nil) }
        }
        epochs &+= 1
        cleanup = Cleanup(epoch: epochs, owner: owner, actor: owner, borrowOwner: owner, token: p.borrowToken,
                          inputHeld: p.switchedInput, appName: profile.appName, targetLabel: profile.targetLabel,
                          target: target, verifier: SkydiveOffVerifier(required: SkydiveOffVerifier.afterMute),
                          verified: p.verified, inputNote: p.inputNote)
        stepCleanup()
    }

    /// One verification read: at most one off-press per new state (the first
    /// action, then one late transition such as cancel → live), each only for
    /// the same Skydive process and while Moonlid may still act. Old timers
    /// never touch a newer check.
    private func stepCleanup() {
        guard var c = cleanup, !c.held, let probe = hooks.skydive else { return }
        let epoch = c.epoch
        let sameTarget = probe.target() == c.target
        var reading: SkydiveMicReading = sameTarget ? probe.read() : .notRunning
        if sameTarget, let control = reading.offControl, control != c.lastPressed, c.lastPressed == nil || !c.repressUsed {
            if hooks.mayAct(c.actor), probe.press(control, in: c.target) {
                if c.lastPressed != nil { c.repressUsed = true }
                c.lastPressed = control
                c.verifier.demand(control == .cancel ? SkydiveOffVerifier.afterCancel : SkydiveOffVerifier.afterMute)
                hooks.log("focusedTalk: skydive \(control.rawValue) pressed")
                reading = probe.read()
            } else {
                hooks.log("focusedTalk: skydive \(control.rawValue) not pressed")
            }
        }
        switch c.verifier.add(reading) {
        case .confirmedOff:
            cleanup = c
            resolveCleanup(detail: reading == .notRunning ? "Skydive closed, so it isn't listening" : "Skydive's microphone is off")
        case .waiting:
            c.timer = delays.after(SkydiveOffVerifier.interval) { [weak self] in
                guard let self, self.cleanup?.epoch == epoch else { return }
                self.stepCleanup()
            }
            cleanup = c
        case .failed:
            hooks.log("focusedTalk: skydive off not confirmed (\(reading.word))")
            cleanup = c
            unresolvedCleanup()
        }
    }

    /// Confirmed off (or Skydive exited): finish the owned restoration now.
    private func resolveCleanup(detail: String) {
        guard let c = cleanup else { return }
        c.timer?.cancel()
        cleanup = nil
        if c.held || c.retrying { hooks.holdChanged(nil) }
        if let token = c.token { endBorrow(token: token) }
        if let owner = c.owner {
            hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .ended, target: c.targetLabel,
                                                         detail: c.inputNote ?? (c.inputHeld ? detail + " · Mac microphone back" : detail),
                                                         verified: true))
        }
        resumeWaitingPress()
    }

    /// Not confirmed within the bounded checks. With the Mac's input switched,
    /// restoring could expose the room: keep the input held, say so on both
    /// devices, and keep watching. Otherwise there is nothing to hold.
    private func unresolvedCleanup() {
        guard var c = cleanup else { return }
        c.timer?.cancel()
        c.timer = nil
        let wasShown = c.retrying
        c.retrying = false
        if c.inputHeld {
            c.held = true
            c.heldIdle = 0
            c.heldQuiet = 0
            cleanup = c
            hooks.holdChanged(hold)
            if let owner = c.owner {
                hooks.status(owner.peerID, Self.heldStatus(owner.press, c))
            }
            armHoldRecheck()
        } else {
            cleanup = nil
            if wasShown { hooks.holdChanged(nil) }
            if let owner = c.owner {
                hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .ended, target: c.targetLabel,
                                                             detail: "Phone muted · Check Skydive: it may still be listening.",
                                                             verified: c.verified, mayStillListen: true))
            }
        }
        resumeWaitingPress()
    }

    static func heldStatus(_ generation: UInt32, _ c: Cleanup) -> TalkStatusMessage {
        var message = TalkStatusMessage(generation: generation, phase: .ended, target: c.targetLabel,
                                        detail: SkydiveHold.heldDetail, verified: c.verified, mayStillListen: true)
        message.held = true
        return message
    }

    /// The held status for this phone, to send again when it reconnects. Nothing restarts.
    public func heldStatus(for peerID: String) -> TalkStatusMessage? {
        guard let c = cleanup, c.held, let owner = c.owner, owner.peerID == peerID else { return nil }
        return Self.heldStatus(owner.press, c)
    }

    /// While held: read again now and then, never pressing. Skydive off (two
    /// idle reads), quit, or (when its control can't be read) not capturing for
    /// three reads finishes the restoration.
    private func armHoldRecheck() {
        guard let epoch = cleanup?.epoch else { return }
        cleanup?.timer = delays.after(Self.holdRecheck) { [weak self] in
            guard let self, var c = self.cleanup, c.epoch == epoch, c.held, let probe = self.hooks.skydive else { return }
            let current = probe.target()
            let reading: SkydiveMicReading = current == c.target ? probe.read() : .notRunning
            switch reading {
            case .notRunning:
                return self.resolveCleanup(detail: "Skydive closed, so it isn't listening")
            case .idle:
                c.heldIdle += 1
                c.heldQuiet = 0
            case .unknown:
                c.heldIdle = 0
                c.heldQuiet = probe.capturing(c.target) == .off ? c.heldQuiet + 1 : 0
            case .live, .connecting:
                c.heldIdle = 0
                c.heldQuiet = 0
            }
            self.cleanup = c
            if c.heldIdle >= 2 { return self.resolveCleanup(detail: "Skydive's microphone is off") }
            if c.heldQuiet >= 3 { return self.resolveCleanup(detail: "Skydive stopped using the microphone") }
            self.armHoldRecheck()
        }
    }

    private func startHold(owner: InputBorrower.Owner, token: UUID, appName: String, targetLabel: String?,
                           target: SkydiveTarget, verified: Bool) {
        if let previous = cleanup { previous.timer?.cancel() }
        epochs &+= 1
        cleanup = Cleanup(epoch: epochs, owner: owner, actor: owner, borrowOwner: owner, token: token, inputHeld: true, appName: appName,
                          targetLabel: targetLabel, target: target,
                          verifier: SkydiveOffVerifier(required: SkydiveOffVerifier.afterMute), verified: verified)
        unresolvedCleanup()
    }

    // MARK: Recovery (the owner on the Mac, or the phone with Control)

    public enum RetryOutcome: Equatable, Sendable {
        /// Pressed the off control once; checking now.
        case pressed(SkydiveMicControl)
        /// Skydive already reports off; checking before the input comes back.
        case checking
        case refused(String)
    }

    /// Retry mute: read Skydive's control and press its off control once (never
    /// start), then verify as after a release. Works while the phone stays muted,
    /// and from the Mac while the phone is disconnected. `owner` nil: the Mac's owner.
    @discardableResult
    public func retrySkydiveMute(by owner: InputBorrower.Owner?) -> RetryOutcome {
        guard let probe = hooks.skydive else { return .refused("Skydive's microphone control isn't available on this Mac.") }
        guard let target = probe.target() else {
            if cleanup != nil { resolveCleanup(detail: "Skydive isn't running, so it isn't listening") }
            return .refused("Skydive isn't running, so it isn't listening.")
        }
        if press?.method == .skydiveControl { return .refused("Talk is using Skydive right now.") }
        // A release's own check is still running: it already pressed what it may. Never a second press here.
        if let c = cleanup, !c.held { return c.lastPressed.map { .pressed($0) } ?? .checking }
        let reading = probe.read()
        if case .unknown(let why) = reading {
            return .refused("Moonlid can't read Skydive's microphone control (\(Self.phrase(why))), so it pressed nothing. Turn it off in Skydive's panel.")
        }
        guard hooks.mayAct(owner) else {
            return .refused("Moonlid can't press anything now (the Mac is locked, Accessibility is off, or Control was turned off).")
        }
        let control = reading.offControl
        if var c = cleanup {
            c.timer?.cancel()
            c.timer = nil
            c.held = false
            c.retrying = c.inputHeld
            c.actor = owner
            c.lastPressed = nil
            c.repressUsed = false
            c.verifier = SkydiveOffVerifier(required: SkydiveOffVerifier.afterMute)
            c.target = target
            cleanup = c
            hooks.holdChanged(hold)
        } else {
            guard control != nil else { return .refused("Skydive's microphone is already off.") }
            epochs &+= 1
            cleanup = Cleanup(epoch: epochs, owner: nil, actor: nil, borrowOwner: nil, token: nil, inputHeld: false, appName: "Skydive",
                              targetLabel: nil, target: target,
                              verifier: SkydiveOffVerifier(required: SkydiveOffVerifier.afterMute), verified: true)
        }
        stepCleanup()
        guard let control else { return .checking }
        // A press that took leaves `lastPressed` set (or already confirmed the app off).
        if cleanup == nil || cleanup?.lastPressed != nil { return .pressed(control) }
        return .refused("Skydive's control didn't take the press. Turn it off in Skydive's panel.")
    }

    /// Restore Mac Microphone Now, against the warning: the physical microphone
    /// comes back while Skydive may still be listening. Returns false when nothing is held.
    @discardableResult
    public func restoreHeldInput() -> Bool {
        guard let c = cleanup, c.inputHeld else { return false }
        c.timer?.cancel()
        cleanup = nil
        if c.held || c.retrying { hooks.holdChanged(nil) }
        if let token = c.token { endBorrow(token: token) }
        if let owner = c.owner {
            hooks.status(owner.peerID, TalkStatusMessage(
                generation: owner.press, phase: .ended, target: c.targetLabel,
                detail: "Mac microphone restored. Skydive may still be listening and hear the room until you turn it off.",
                verified: c.verified, mayStillListen: true))
        }
        resumeWaitingPress()
        return true
    }

    /// The owner chose another input on the Mac: theirs wins. Nothing is
    /// restored over it; Skydive's check (if any) goes on without an input to hold.
    public func inputOverridden(_ owner: InputBorrower.Owner) {
        guard var c = cleanup, c.borrowOwner == owner || c.owner == owner else { return }
        c.token = nil
        c.inputHeld = false
        if c.held || c.retrying {
            c.timer?.cancel()
            cleanup = nil
            hooks.holdChanged(nil)
            if let phone = c.owner {
                hooks.status(phone.peerID, TalkStatusMessage(
                    generation: phone.press, phase: .ended, target: c.targetLabel,
                    detail: "You chose another microphone on the Mac. Skydive may still be listening: check it.",
                    verified: c.verified, mayStillListen: true))
            }
        } else {
            cleanup = c
        }
    }

    /// Quitting: at most one protective press (mute or cancel, never start) if
    /// Skydive is still held as possibly listening. Calling it again presses nothing.
    public func prepareForQuit() {
        guard !quitPressed, let c = cleanup, let probe = hooks.skydive, probe.target() == c.target,
              let control = probe.read().offControl, control != c.lastPressed || c.held, hooks.mayAct(nil) else { return }
        quitPressed = true
        _ = probe.press(control, in: c.target)
        hooks.log("focusedTalk: skydive \(control.rawValue) pressed at quit")
    }

    /// Whether Skydive is confirmed off (or gone) for a held restoration: one read, no press.
    public func heldSkydiveConfirmedOff() -> Bool {
        guard let c = cleanup else { return true }
        guard let probe = hooks.skydive, probe.target() == c.target else { return true }
        switch probe.read() {
        case .idle, .notRunning: return true
        case .live, .connecting, .unknown: return false
        }
    }

    private func block(_ owner: InputBorrower.Owner, _ step: TalkSetupStep, _ detail: String) {
        if var p = press, p.owner == owner {
            cancelTimers(&p)
            if let token = p.borrowToken { returnBorrow(token, owner: owner) } else { endBorrow(owner: owner) }
            if p.keyHeld, let combo = p.profile?.shortcut { _ = keys.up(combo, peerID: owner.peerID) }
            press = nil
        }
        hooks.audio(.discard)
        hooks.status(owner.peerID, TalkStatusMessage(generation: owner.press, phase: .blocked, target: nil, detail: detail, setup: step))
    }

    private func arm(_ seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) {
        let token = delays.after(seconds, fire)
        press?.timers.append(token)
    }

    private func cancelTimers(_ p: inout Press) {
        for timer in p.timers { timer.cancel() }
        p.timers.removeAll()
    }

    public static func phrase(_ why: SkydiveMicUnknown) -> String {
        switch why {
        case .noAccessibility: "Accessibility is off for Moonlid"
        case .unsupportedLanguage: "Skydive isn't in English, and Moonlid only knows its English labels"
        case .noPanel: "its panel isn't open"
        case .noControl: "its controls changed or the panel is closed"
        case .ambiguous: "it shows conflicting controls"
        case .timedOut: "it didn't answer in time"
        }
    }

    public static func message(_ step: TalkSetupStep) -> String {
        switch step {
        case .allowMicOnMac: "Allow microphone audio from this phone on the Mac first."
        case .proveLoopback: "Run the virtual microphone check on the Mac first."
        case .addAppOnMac: "Set up this app under Talk to focused app on the Mac."
        case .testShortcutOnMac: "Test this app's shortcut once on the Mac."
        case .allowControl: "Turn on Control for this phone to let Talk press the app's shortcut."
        case .grantAccessibility: "Moonlid needs Accessibility on the Mac to press the app's shortcut."
        case .unlockMac: "The Mac is locked."
        case .focusApp: "Click the app you want to talk to on the Mac first."
        case .secureField: "A password field is focused on the Mac. Nothing was sent."
        case .loopbackMissing: "The loopback audio device (BlackHole 2ch) isn't installed."
        case .inputSwitchFailed: "The Mac's input couldn't switch to the phone."
        case .busy: "Another device is talking to this Mac."
        case .unsupported: "This Mac's Moonlid can't do one-hold Talk. Update it, or use the tray."
        case .switchInput: "Turn on Switch Mac input while talking for this iPhone, so the app hears your iPhone instead of the Mac's microphone."
        case .reconnect: "The Mac lost this iPhone's session. Reconnect, then hold again."
        }
    }
}
