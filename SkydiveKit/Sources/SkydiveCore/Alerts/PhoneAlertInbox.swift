import Foundation

/// What the phone knows when an alert arrives.
public struct PhoneAlertContext: Equatable, Sendable {
    public enum Headphones: Equatable, Sendable {
        /// Wired, USB or a Bluetooth output that identifies as headphones.
        case verified
        case notHeadphones
        /// Bluetooth that can't be told from a speaker or car, or no route read.
        case uncertain
    }

    /// The app is in the foreground and active.
    public var appActive: Bool
    /// The Mac stream is in Picture in Picture (the app keeps running).
    public var pictureInPicture: Bool
    /// Foreground, full screen, streaming the Mac that sent the alert.
    public var viewingMacFullScreen: Bool
    /// A Talk or Dictate hold owns the shared audio session (`SkydiveAudioSessionGate.micOwnsSession`).
    public var micHoldActive: Bool
    public var headphones: Headphones
    /// iOS lets Moonlid show notification banners.
    public var bannersAllowed: Bool
    /// iOS lets Moonlid's notifications play sounds.
    public var soundsAllowed: Bool

    public init(appActive: Bool, pictureInPicture: Bool = false, viewingMacFullScreen: Bool = false,
                micHoldActive: Bool = false, headphones: Headphones = .uncertain, bannersAllowed: Bool = true,
                soundsAllowed: Bool = true) {
        self.appActive = appActive
        self.pictureInPicture = pictureInPicture
        self.viewingMacFullScreen = viewingMacFullScreen
        self.micHoldActive = micHoldActive
        self.headphones = headphones
        self.bannersAllowed = bannersAllowed
        self.soundsAllowed = soundsAllowed
    }

    /// Moonlid is running and can play its own sound (foreground or PiP).
    public var appExecuting: Bool { appActive || pictureInPicture }
}

/// One alert's presentation. Never a system sound and an in-app sound together.
public struct PhonePresentation: Equatable, Sendable {
    public enum Banner: Equatable, Sendable {
        /// A notification; `sound` is the system-played cue, or nil for a silent banner.
        case system(sound: AlertCue?)
        /// iOS notifications are off: shown inside the app only.
        case inApp
        case none
    }

    public enum Audio: Equatable, Sendable {
        case none
        /// Played by Moonlid (headphones verified before and during playback).
        case cue(AlertCue)
        /// A fixed local phrase.
        case speak(String)
    }

    public var banner: Banner
    public var audio: Audio
    /// Held until the hold ends, then decided again.
    public var deferred: Bool
    /// Why, for the log and the alert settings.
    public var note: String

    public static func deferredForHold() -> PhonePresentation {
        PhonePresentation(banner: .none, audio: .none, deferred: true, note: "Held until the mic is released")
    }

    public var isAudible: Bool {
        if case .system(let sound) = banner, sound != nil { return true }
        return audio != .none
    }
}

public enum AlertPresentationPolicy {
    /// Two alerts this close together sound once; both are shown.
    public static let groupWindow: TimeInterval = 2

    public static func decide(_ alert: AgentAlert, preferences: AlertPreferences, context: PhoneAlertContext,
                              lastAudibleAt: Date?, now: Date) -> PhonePresentation? {
        guard alert.kind == .test || (preferences.wants(alert.kind) && !preferences.isMuted(at: now)) else { return nil }
        if context.micHoldActive { return .deferredForHold() }

        var note: [String] = []
        let banner: PhonePresentation.Banner
        let canBanner = context.bannersAllowed
        if !canBanner { note.append("iOS notifications are off for Moonlid") }

        // Sound: one audible presentation per event, never through both the app and the system.
        var cue: AlertCue? = alert.cue
        if preferences.sound == .silent { cue = nil; note.append("Silent") }
        if context.viewingMacFullScreen, alert.visibleOnMac, cue != nil {
            cue = nil
            note.append("You're already looking at it")
        }
        if let last = lastAudibleAt, now.timeIntervalSince(last) < groupWindow, cue != nil {
            cue = nil
            note.append("Grouped with the alert just before")
        }

        var audio: PhonePresentation.Audio = .none
        var systemSound: AlertCue?
        if let chosen = cue {
            let needsAppAudio = preferences.headphonesOnly || preferences.sound == .voice || !canBanner
            if needsAppAudio {
                if !context.appExecuting {
                    note.append(preferences.headphonesOnly ? "Headphones only: silent while Moonlid isn't running"
                                                           : "Moonlid isn't running: the system can't speak")
                    systemSound = (preferences.headphonesOnly || !canBanner) ? nil : chosen
                } else if preferences.headphonesOnly, context.headphones != .verified {
                    note.append("Headphones only: no headphones confirmed, so it's silent")
                } else if preferences.sound == .voice {
                    audio = .speak(alert.kind.spoken(alert.source))
                } else {
                    audio = .cue(chosen)
                }
            } else if context.soundsAllowed {
                systemSound = chosen
            } else {
                note.append("iOS notification sounds are off for Moonlid")
            }
        }

        if canBanner {
            banner = .system(sound: systemSound)
        } else {
            banner = context.appExecuting ? .inApp : .none
        }
        return PhonePresentation(banner: banner, audio: audio, deferred: false,
                                 note: note.isEmpty ? "Shown" : note.joined(separator: "; "))
    }
}

/// Shows alerts on the phone.
@MainActor
public protocol PhoneAlertPresenting: AnyObject {
    func present(_ alert: AgentAlert, macID: String?, presentation: PhonePresentation)
    func withdraw(ids: [String])
    /// Presentation IDs already on screen (a push may have shown one first).
    func shownPresentationIDs() async -> Set<String>
}

/// The phone's side: receipts, duplicates, expiry, holds, withdrawals and "seen".
/// Every decision is made here; the presenter only draws and plays.
@MainActor
public final class PhoneAlertInbox {
    public var preferences: AlertPreferences
    public var context: @MainActor () -> PhoneAlertContext
    public var now: @MainActor () -> Date
    public weak var presenter: PhoneAlertPresenting?
    /// The latest decision, for the settings screen.
    public private(set) var lastNote: String?

    private var shown: [String: Date] = [:]
    private var over: [String: Date] = [:]
    private var held: [(alert: AgentAlert, macID: String?, send: @MainActor (SkydiveControl) -> Bool)] = []
    private var lastAudibleAt: Date?
    /// Seen events waiting for their Mac to be reachable.
    private var pendingSeen: [String: [AlertSeen]] = [:]
    private static let memory: TimeInterval = 3600

    public init(preferences: AlertPreferences, context: @escaping @MainActor () -> PhoneAlertContext,
                now: @escaping @MainActor () -> Date = { Date() }) {
        self.preferences = preferences
        self.context = context
        self.now = now
    }

    /// From the connected Mac. `send` answers that Mac.
    public func receive(_ alert: AgentAlert, macID: String?, send: @escaping @MainActor (SkydiveControl) -> Bool) async {
        // Transport receipt first: the Mac stops waiting and won't push a copy.
        _ = send(.alertReceipt(AlertReceipt(id: alert.id, reminder: alert.reminder)))
        forget()
        let pid = alert.presentationID
        guard shown[pid] == nil, over[alert.id] == nil, alert.expiresAt > now() else { return }
        if await presenter?.shownPresentationIDs().contains(pid) == true {
            shown[pid] = now() // a push already showed it
            return
        }
        guard shown[pid] == nil, over[alert.id] == nil else { return }
        present(alert, macID: macID, send: send)
    }

    private func present(_ alert: AgentAlert, macID: String?, send: @escaping @MainActor (SkydiveControl) -> Bool) {
        guard let decision = AlertPresentationPolicy.decide(alert, preferences: preferences, context: context(),
                                                            lastAudibleAt: lastAudibleAt, now: now()) else {
            lastNote = "Not shown: off or muted"
            return
        }
        lastNote = decision.note
        if decision.deferred {
            if !held.contains(where: { $0.alert.presentationID == alert.presentationID }) {
                held.append((alert, macID, send))
            }
            return
        }
        shown[alert.presentationID] = now()
        if decision.isAudible { lastAudibleAt = now() }
        presenter?.present(alert, macID: macID, presentation: decision)
    }

    /// The hold ended: what waited is decided again, if it's still current.
    public func holdEnded() {
        let waiting = held
        held = []
        for item in waiting where over[item.alert.id] == nil && item.alert.expiresAt > now()
            && shown[item.alert.presentationID] == nil {
            present(item.alert, macID: item.macID, send: item.send)
        }
    }

    public func withdraw(_ ids: [String]) {
        for id in ids { over[id] = now() }
        held.removeAll { ids.contains($0.alert.id) }
        presenter?.withdraw(ids: ids)
    }

    /// The owner opened the alert's task or acknowledged it. Tells the Mac when it can.
    public func seen(_ id: String, how: AlertSeen.How, macID: String?, send: (@MainActor (SkydiveControl) -> Bool)?) {
        let message = AlertSeen(id: id, how: how)
        if let send, send(.alertSeen(message)) { return }
        pendingSeen[macID ?? "", default: []].append(message)
    }

    /// A Mac reconnected: deliver its pending "seen".
    public func flushSeen(macID: String?, send: @MainActor (SkydiveControl) -> Bool) {
        guard let pending = pendingSeen.removeValue(forKey: macID ?? "") else { return }
        for message in pending { _ = send(.alertSeen(message)) }
    }

    /// The link to the Mac dropped: anything held for it is dropped too (the Mac holds and re-sends).
    public func connectionLost() {
        held.removeAll()
    }

    public var heldCount: Int { held.count }

    /// A push for this presentation reached the phone while the app ran (the
    /// system is about to show it). False: a direct copy already showed it or
    /// the event is over, so the push stays quiet.
    public func pushArrived(_ alert: AgentAlert) -> Bool {
        forget()
        guard shown[alert.presentationID] == nil, over[alert.id] == nil else { return false }
        shown[alert.presentationID] = now()
        return true
    }

    /// The event was withdrawn (answered, cancelled, expired): a late tap on it opens nothing specific.
    public func isOver(_ id: String) -> Bool { over[id] != nil }

    private func forget() {
        let cutoff = now().addingTimeInterval(-Self.memory)
        shown = shown.filter { $0.value > cutoff }
        over = over.filter { $0.value > cutoff }
    }
}
