import Foundation

/// Optional features this fork adds on top of the upstream protocol. Each
/// side advertises what it supports; a feature is used only when both do,
/// so an unmodified MeowDisplay peer sees none of these messages.
public struct SkydiveFeatures: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// Mac → phone availability / power / sleep / panel status.
    public static let powerStatus = SkydiveFeatures(rawValue: 1 << 0)
    /// Phone → Mac requests: end availability, restore the panel.
    public static let availabilityControl = SkydiveFeatures(rawValue: 1 << 1)
    /// Phone → Mac live microphone frames (Opus, 20 ms).
    public static let micStream = SkydiveFeatures(rawValue: 1 << 2)
    /// Agent picker: Mac → phone `agentState`, phone → Mac `agentCommand`.
    /// A phone without it keeps the original Skydive-only behavior.
    public static let agents = SkydiveFeatures(rawValue: 1 << 3)
    /// One-hold Talk into the Mac's focused app: phone → Mac `talkBegin`,
    /// Mac → phone `talkStatus`. The Mac resolves the app, sends its owner-set
    /// shortcut and borrows the input; the phone only asks. Needs `.micStream`.
    public static let focusedTalk = SkydiveFeatures(rawValue: 1 << 4)
    /// After a release Skydive couldn't be confirmed off: phone → Mac
    /// `listenerRecovery` (Retry Mute, Restore Mac Microphone). Needs `.focusedTalk`.
    public static let listenerRecovery = SkydiveFeatures(rawValue: 1 << 5)
    /// Talk's one-time setup from the phone: the newer setup steps
    /// (`switchInput`, `reconnect`) and phone → Mac `talkSetup` (turn on this
    /// phone's input switch). Needs `.focusedTalk`. An older phone gets the
    /// nearest older step instead (`TalkSetupStep.compatible(with:)`).
    public static let talkSetup = SkydiveFeatures(rawValue: 1 << 6)
    /// Dictate: a press declared as text at its start (`dictateStart`) is turned
    /// into text on the Mac and never played as audio; the phone reviews it and
    /// asks for one delivery (`dictateDeliver`), which the Mac reports
    /// (`dictateDelivery`). Mac → phone `dictateStatus` and `dictateResult`.
    /// Needs `.micStream`. A phone never sends a Dictate press to a Mac without it.
    public static let dictate = SkydiveFeatures(rawValue: 1 << 7)
    /// Agent alerts, only on this authenticated link and only for the enrolled phone:
    /// Mac → phone `alertEvent`, `alertWithdraw`, `alertStatus`; phone → Mac
    /// `alertPreferences`, `alertReceipt`, `alertSeen`, `alertTest`. Needs no
    /// video, input or microphone. Never part of the all-peer agent state.
    public static let agentAlerts = SkydiveFeatures(rawValue: 1 << 8)

    public static let all: SkydiveFeatures = [.powerStatus, .availabilityControl, .micStream, .agents, .focusedTalk,
                                              .listenerRecovery, .talkSetup, .dictate, .agentAlerts]

    /// Both sides speak Dictate.
    public var dictates: Bool { isSuperset(of: [.micStream, .dictate]) }

    /// Both sides speak one-hold Talk: the only time a press may reach the focused app.
    public var talksToFocusedApp: Bool { isSuperset(of: [.micStream, .focusedTalk]) }
    public static let wireVersion = 1

    /// Intersection, or nothing if the peer's version is newer-incompatible or absent.
    public static func negotiate(local: SkydiveFeatures, remote: SkydiveHello?) -> SkydiveFeatures {
        guard let remote, remote.version == wireVersion else { return [] }
        return local.intersection(SkydiveFeatures(rawValue: remote.features))
    }
}

public struct SkydiveHello: Codable, Equatable, Sendable {
    public var version: Int
    /// Raw `SkydiveFeatures` bits; unknown bits from newer peers are ignored.
    public var features: UInt32

    public init(version: Int = SkydiveFeatures.wireVersion, features: SkydiveFeatures) {
        self.version = version
        self.features = features.rawValue
    }
}

/// Exact sleep situation, never inferred from "the stream is up".
public struct SleepStateReport: Codable, Equatable, Sendable {
    public enum ClosedLidSetting: String, Codable, Sendable {
        /// macOS SleepDisabled off: a closed lid sleeps the Mac (unless an external display is attached).
        case normalSleep
        /// SleepDisabled on, turned on by this app in this boot.
        case disabledByThisApp
        /// SleepDisabled on, not by this app (another tool, or an earlier boot).
        case disabledExternally
        case unknown
    }

    public var idleHoldActive: Bool
    public var closedLid: ClosedLidSetting
    public var lidClosed: Bool?

    public init(idleHoldActive: Bool, closedLid: ClosedLidSetting, lidClosed: Bool?) {
        self.idleHoldActive = idleHoldActive
        self.closedLid = closedLid
        self.lidClosed = lidClosed
    }

    public var summary: String {
        switch closedLid {
        case .normalSleep:
            idleHoldActive ? "Idle sleep held; closing the lid will sleep the Mac" : "Normal sleep"
        case .disabledByThisApp: "Sleep disabled (by this app) · restore when done"
        case .disabledExternally: "Sleep disabled by another tool or an earlier session"
        case .unknown: "Sleep setting unknown"
        }
    }
}

/// Mac → phone, sent on change and every 30 s while a phone is connected.
public struct PowerStatusMessage: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case off, untilStopped, timed, restorationPending }

    public var mode: Mode
    public var since: Date?
    public var deadline: Date?
    public var pending: [String]
    public var power: PowerSnapshot
    public var sleep: SleepStateReport
    public var panel: String
    public var keyboard: String
    public var display: String
    public var streaming: String
    public var mic: String
    public var lastEnd: String?
    /// "Ready to close the lid" or the first thing to do (ClosedLidReadiness). Absent from older Macs.
    public var readiness: String?
    /// What else ends the session ("While Xcode is running"; never a file name). Absent from
    /// older Macs and for plain timed or indefinite sessions.
    public var condition: String?

    public init(mode: Mode, since: Date?, deadline: Date?, pending: [String], power: PowerSnapshot, sleep: SleepStateReport,
                panel: String, keyboard: String, display: String, streaming: String, mic: String, lastEnd: String?,
                readiness: String? = nil, condition: String? = nil) {
        self.mode = mode
        self.since = since
        self.deadline = deadline
        self.pending = pending
        self.power = power
        self.sleep = sleep
        self.panel = panel
        self.keyboard = keyboard
        self.display = display
        self.streaming = streaming
        self.mic = mic
        self.lastEnd = lastEnd
        self.readiness = readiness
        self.condition = condition
    }

    public static func mode(of state: AvailabilityState) -> (Mode, Date?, Date?, [String]) {
        switch state {
        case .off: (.off, nil, nil, [])
        case .untilStopped(let since): (.untilStopped, since, nil, [])
        case .timed(let since, let deadline): (.timed, since, deadline, [])
        case .restorationPending(let items): (.restorationPending, nil, nil, items.map(\.message))
        }
    }

    /// "∞ · Available since 14:05", "Available · 23 min left", "Off".
    public func headline(now: Date, time: (Date) -> String) -> String {
        AvailabilityText.headline(mode: mode, since: since, deadline: deadline, pending: pending, now: now, time: time,
                                  condition: condition)
    }
}

public enum AvailabilityText {
    public static func headline(mode: PowerStatusMessage.Mode, since: Date?, deadline: Date?, pending: [String], now: Date,
                                time: (Date) -> String, condition: String? = nil) -> String {
        switch mode {
        case .off: return "Off"
        case .untilStopped:
            if let condition { return "\(condition) · since \(since.map(time) ?? "—")" }
            return "∞ · Available since \(since.map(time) ?? "—")"
        case .timed:
            guard let deadline else { return "Available · time unknown" }
            return "Available · \(remaining(deadline.timeIntervalSince(now))) left"
        case .restorationPending: return pending.first ?? "Restoration pending"
        }
    }

    public static func headline(_ state: AvailabilityState, now: Date, time: (Date) -> String) -> String {
        let (mode, since, deadline, pending) = PowerStatusMessage.mode(of: state)
        return headline(mode: mode, since: since, deadline: deadline, pending: pending, now: now, time: time)
    }

    public static func remaining(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.up)))
        if s >= 3600 { return "\(s / 3600) h \((s % 3600) / 60) min" }
        if s >= 60 { return "\((s + 59) / 60) min" }
        return "\(s) s"
    }
}

/// Phone → Mac. The Mac checks that the sending phone is paired and allowed.
public enum AvailabilityRequest: Codable, Equatable, Sendable {
    /// Confirmed on the phone. Releases only this app's own hold.
    case endAvailability(requestID: UUID)
    /// Put the built-in panel and keyboard brightness back now.
    case restorePanel(requestID: UUID)
    case statusRefresh
}

/// Phone → Mac control for the mic stream (frames themselves use `MicPacket`).
public enum MicControlMessage: Codable, Equatable, Sendable {
    case start(generation: UInt32, mode: TalkMode)
    case stop(generation: UInt32, reason: PhoneMicStop)
}

/// Phone → Mac (`.focusedTalk` only): a held press that wants the Mac's
/// focused app. Sent once the phone's audio engine is running, with the same
/// generation its mic packets carry. The end is the usual end-of-stream and
/// `micControl(.stop)`.
public struct TalkBegin: Codable, Equatable, Sendable {
    public var generation: UInt32
    public var mode: TalkMode
    /// "Dictate text": the Mac turns this press into text on the Mac (on-device
    /// only) and returns it for review on the phone. No app, key or input
    /// switch is touched. nil (an older phone) means audio.
    public var dictate: Bool?
    public init(generation: UInt32, mode: TalkMode, dictate: Bool? = nil) {
        self.generation = generation
        self.mode = mode
        self.dictate = dictate
    }
}

/// Where one press stands, as the Mac reports it.
public enum TalkPhase: String, Codable, Sendable {
    /// Resolving the app, switching the input, sending the shortcut.
    case preparing
    /// The route is ready and audio flows into it: speak.
    case listening
    /// Released: last audio, closing the dictation Moonlid started, restoring the input.
    case ending
    case ended
    /// Nothing was sent to the app. `setup` says the first fix.
    case blocked
}

/// The first missing step, so the phone can say exactly what to fix.
public enum TalkSetupStep: String, Codable, Sendable {
    case allowMicOnMac, proveLoopback, addAppOnMac, testShortcutOnMac, allowControl, grantAccessibility
    case unlockMac, focusApp, secureField, loopbackMissing, inputSwitchFailed, busy, unsupported
    /// `.talkSetup` only: "Switch Mac input while talking" is off for this phone and the
    /// Mac's input isn't the virtual microphone, so the app would hear the room, not the phone.
    case switchInput
    /// `.talkSetup` only: the Mac no longer has this phone's session. Reconnect, then hold again.
    case reconnect

    /// What a phone with these features understands. The Mac's `detail` still
    /// says exactly what to do; only the machine-readable step is older.
    public func compatible(with features: SkydiveFeatures) -> TalkSetupStep {
        guard !features.contains(.talkSetup) else { return self }
        switch self {
        case .switchInput: return .inputSwitchFailed
        case .reconnect: return .busy
        default: return self
        }
    }
}

/// Mac → phone (`.focusedTalk` only).
public struct TalkStatusMessage: Codable, Equatable, Sendable {
    public var generation: UInt32
    public var phase: TalkPhase
    /// Short and safe to show: "Claude · ⌘D", "Skydive · audio only". Never a window title.
    public var target: String?
    public var detail: String
    /// The app's listening state was read back (not just a shortcut posted).
    public var verified: Bool
    /// The app may still be listening after the press (start-only, or the toggle couldn't be sent back).
    public var mayStillListen: Bool
    public var setup: TalkSetupStep?
    /// Skydive may still be listening, so the Mac keeps its input on the virtual
    /// microphone: the phone offers Retry Mute and Restore Mac Microphone (with
    /// `.listenerRecovery`). Optional: older phones ignore it.
    public var held: Bool?

    public init(generation: UInt32, phase: TalkPhase, target: String?, detail: String, verified: Bool = false,
                mayStillListen: Bool = false, setup: TalkSetupStep? = nil) {
        self.generation = generation
        self.phase = phase
        self.target = target
        self.detail = detail
        self.verified = verified
        self.mayStillListen = mayStillListen
        self.setup = setup
    }

    /// A step this phone doesn't know yet (from a newer Mac) is read as none:
    /// the status itself, and its `detail`, still arrive.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generation = try c.decode(UInt32.self, forKey: .generation)
        phase = try c.decode(TalkPhase.self, forKey: .phase)
        target = try c.decodeIfPresent(String.self, forKey: .target)
        detail = try c.decode(String.self, forKey: .detail)
        verified = try c.decode(Bool.self, forKey: .verified)
        mayStillListen = try c.decode(Bool.self, forKey: .mayStillListen)
        setup = try c.decodeIfPresent(String.self, forKey: .setup).flatMap(TalkSetupStep.init(rawValue:))
        held = try c.decodeIfPresent(Bool.self, forKey: .held)
    }
}

/// Phone → Mac (`.talkSetup` only): one-time setup for one-hold Talk that the
/// phone may ask for. The Mac decides, checks this phone's grants and answers
/// with `requestResult`. Steps only the Mac's owner can take (live speech,
/// Accessibility, the loopback check, a shortcut test) are never requested.
public enum TalkSetupRequest: Codable, Equatable, Sendable {
    /// Turn on "Switch Mac input while talking" for this phone. Refused unless
    /// this phone has live speech and Control, the Mac is unlocked and the
    /// owner hasn't turned the switch off for this phone on the Mac.
    case enableInputSwitch(requestID: UUID)

    public var requestID: UUID {
        switch self {
        case .enableInputSwitch(let id): id
        }
    }
}

/// Phone → Mac, after Skydive couldn't be confirmed off. The Mac checks this
/// phone's Control and decides what (if anything) to press.
public enum ListenerRecoveryRequest: Codable, Equatable, Sendable {
    /// Press Skydive's mute (or cancel) once, never start, then verify.
    case retryMute(requestID: UUID)
    /// Put the Mac's microphone back now, against the warning.
    case restoreMacMicrophone(requestID: UUID)

    public var requestID: UUID {
        switch self {
        case .retryMute(let id), .restoreMacMicrophone(let id): id
        }
    }
}

/// Mac → phone: whether the Mac is actually feeding the loopback input.
public struct MacMicStatusMessage: Codable, Equatable, Sendable {
    public var ready: Bool
    public var live: Bool
    public var detail: String
    /// Peak level of the loopback output over the last ~100 ms, 0...1.
    public var level: Float
    /// The phone's packets reached the Mac within the last ~300 ms (nil: an
    /// older Mac). With `level`, tells silence from a stalled path.
    public var arriving: Bool?

    public init(ready: Bool, live: Bool, detail: String, level: Float) {
        self.ready = ready
        self.live = live
        self.detail = detail
        self.level = level
    }
}

/// One JSON envelope for every Skydive control message, carried inside a
/// single upstream message type so the upstream protocol grows by one case.
public enum SkydiveControl: Codable, Equatable, Sendable {
    case hello(SkydiveHello)
    case powerStatus(PowerStatusMessage)
    case availability(AvailabilityRequest)
    case micControl(MicControlMessage)
    case micStatus(MacMicStatusMessage)
    case requestResult(requestID: UUID, ok: Bool, detail: String)
    /// Requires `.agents` on both sides.
    case agentState(AgentStateMessage)
    case agentCommand(AgentCommand)
    /// Mac → phone: a hold-to-talk utterance transcribed on the Mac, for review before sending.
    case transcript(generation: UInt64, text: String)
    /// Requires `.focusedTalk` on both sides.
    case talkBegin(TalkBegin)
    case talkStatus(TalkStatusMessage)
    /// Mac → phone: a "Dictate text" press, transcribed on the Mac, for review.
    /// Never typed, pasted or sent from here.
    case dictation(generation: UInt32, text: String)
    /// Phone → Mac, requires `.listenerRecovery` on both sides.
    case listenerRecovery(ListenerRecoveryRequest)
    /// Phone → Mac, requires `.talkSetup` on both sides.
    case talkSetup(TalkSetupRequest)
    /// Requires `.dictate` on both sides. Phone → Mac: a press that must become text.
    case dictateStart(DictateStart)
    /// Mac → phone: whether Dictate can start and where its text would go.
    case dictateStatus(DictateStatus)
    /// Mac → phone: one press's text (or why there is none), for review.
    case dictateResult(DictateResult)
    /// Phone → Mac: deliver one reviewed draft, once.
    case dictateDeliver(DictateDeliveryRequest)
    /// Mac → phone: what happened to that delivery.
    case dictateDelivery(DictateDeliveryStatus)
    /// Phone → Mac: "Check Mac". Answered from what already happened; never carried out again.
    case dictateCheck(requestID: UUID)
    /// Requires `.agentAlerts` on both sides. Mac → enrolled phone: present one alert.
    case alertEvent(AgentAlert)
    /// Mac → enrolled phone: these alerts are over.
    case alertWithdraw(AlertWithdrawal)
    /// Mac → phone: monitoring, sources and delivery paths.
    case alertStatus(AlertMacStatus)
    /// Phone → Mac: this phone's alert settings (enrolls it unless "Notify me" is Off).
    case alertPreferences(AlertPreferences)
    /// Phone → Mac: an alert reached the phone (transport only).
    case alertReceipt(AlertReceipt)
    /// Phone → Mac: the owner opened or acknowledged an alert. Approves nothing.
    case alertSeen(AlertSeen)
    /// Phone → Mac: send a test alert through one path.
    case alertTest(AlertTestRequest)

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> SkydiveControl {
        guard data.count <= 64 * 1024 else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "too large")) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(SkydiveControl.self, from: data)
    }
}
