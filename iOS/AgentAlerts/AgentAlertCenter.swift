import AVFoundation
import Combine
import SkydiveAudioCodec
import SkydiveCore
import SwiftUI
import UIKit
import UserNotifications

/// Agent alerts on the iPhone: the owner's choices, the link to each Mac that
/// speaks alerts, and one presentation per event (a system notification, an
/// in-app banner, the cue or a short spoken line) as `AlertPresentationPolicy`
/// decides. Created at launch and made the notification delegate before
/// launch finishes, so a tap on a notification from a cold start arrives here.
///
/// It never answers, approves, types, starts listening or changes the
/// microphone; it never plays into a live hold and never plays the same alert
/// through both the app and the system.
@MainActor
final class AgentAlertCenter: NSObject, ObservableObject {
    static let shared = AgentAlertCenter()
    static let category = "MOONLID_AGENT_ALERT"
    static let gotItAction = "MOONLID_GOT_IT"
    private static let preferencesKey = "agentAlerts.phone.preferences.v1"
    private static let askedKey = "agentAlerts.phone.askedPermission"

    struct InAppAlert: Identifiable, Equatable {
        var id: String
        var title: String
        var macID: String?
        var detail: String
    }

    /// After a tap: where the owner wants to look. Nothing is answered.
    struct OpenRequest: Identifiable, Equatable {
        var id: String
        var title: String
        var macID: String?
        var macName: String
        var label: String?
        /// The event was already answered or withdrawn.
        var stale: Bool
        /// Connected to a different Mac: offer Connect rather than switching on our own.
        var needsConnect: Bool
    }

    @Published private(set) var preferences: AlertPreferences
    /// What each Mac said about itself (by Mac peer ID; "" when unknown).
    @Published private(set) var macStatus: [String: AlertMacStatus] = [:]
    @Published private(set) var linkedMacs: Set<String> = []
    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined
    @Published private(set) var bannersAllowed = true
    @Published private(set) var soundsAllowed = true
    @Published var settingsShown = false
    @Published private(set) var inApp: InAppAlert?
    @Published var openRequest: OpenRequest?
    @Published private(set) var note: String?
    @Published private(set) var push = AgentAlertPush.Status.notConfigured

    let inbox: PhoneAlertInbox
    let sounds: AlertSoundLibrary
    private var links: [String: @MainActor (SkydiveControl) -> Bool] = [:]
    private weak var model: ReceiverModel?
    private var player: AVAudioPlayer?
    private let speech = AVSpeechSynthesizer()
    private var activatedSession = false
    private var cancellables = Set<AnyCancellable>()
    private var pendingOpen: OpenRequest?
    private let defaults = UserDefaults.standard

    override init() {
        let stored = defaults.data(forKey: Self.preferencesKey).flatMap { try? JSONDecoder().decode(AlertPreferences.self, from: $0) }
        let library = AlertSoundLibrary(directory: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sounds", isDirectory: true))
        var preferences = stored ?? AlertPreferences()
        // A custom sound that went missing: back to the original, said honestly.
        if preferences.customNeedsYou, !library.hasCustom(.needsYou) { preferences.customNeedsYou = false }
        if preferences.customReady, !library.hasCustom(.ready) { preferences.customReady = false }
        self.preferences = preferences
        sounds = library
        var contextSource: (@MainActor () -> PhoneAlertContext)?
        inbox = PhoneAlertInbox(preferences: preferences, context: { contextSource?() ?? PhoneAlertContext(appActive: false) })
        super.init()
        contextSource = { [weak self] in self?.context() ?? PhoneAlertContext(appActive: false) }
        inbox.presenter = self
    }

    /// From `application(_:didFinishLaunchingWithOptions:)`: before any notification response is delivered.
    func installAtLaunch() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let gotIt = UNNotificationAction(identifier: Self.gotItAction, title: String(localized: "Got It"), options: [])
        center.setNotificationCategories([UNNotificationCategory(
            identifier: Self.category, actions: [gotIt], intentIdentifiers: [],
            hiddenPreviewsBodyPlaceholder: String(localized: "Agent alert"), options: [])])
        refreshAuthorization()
        InstallReminders.shared.refresh()
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.refreshAuthorization()
                InstallReminders.shared.refresh()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in self?.routeChanged(note) }
            .store(in: &cancellables)
        AgentAlertPush.shared.onStatus = { [weak self] status in self?.pushStatusChanged(status) }
        AgentAlertPush.shared.startIfConfigured()
    }

    /// The receiver's model (PiP, the session, the Mac in front). Called once it exists.
    func attach(_ model: ReceiverModel) {
        guard self.model !== model else { return }
        self.model = model
        model.skydive.alertSink = self
        // The live microphone hold ended: what waited is decided again.
        model.skydive.mic.$state
            .map(\.isLive)
            .removeDuplicates()
            .sink { [weak self] live in
                guard !live else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.inbox.holdEnded() }
            }
            .store(in: &cancellables)
        AppLockController.shared.$state
            .map(\.isLocked)
            .removeDuplicates()
            .sink { [weak self] locked in if !locked { self?.performPendingOpen() } }
            .store(in: &cancellables)
        // A tap that launched the app arrived before the screen existed.
        performPendingOpen()
    }

    // MARK: Owner's choices

    func update(_ change: (inout AlertPreferences) -> Void) {
        var next = preferences
        change(&next)
        guard next != preferences else { return }
        let optedIn = preferences.level == .off && next.level != .off
        preferences = next
        inbox.preferences = next
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.preferencesKey) }
        for send in links.values { _ = send(.alertPreferences(next)) }
        if optedIn { askOnce() }
        AgentAlertPush.shared.preferencesChanged(next)
    }

    func mute(forSeconds seconds: TimeInterval?) {
        update { $0.mutedUntil = seconds.map { Date().addingTimeInterval($0) } }
    }

    var isMuted: Bool { preferences.isMuted(at: Date()) }

    /// Ask for notification permission once, when the owner first turns alerts on.
    private func askOnce() {
        guard authorization == .notDetermined, !defaults.bool(forKey: Self.askedKey) else { return }
        defaults.set(true, forKey: Self.askedKey)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] _, _ in
            Task { @MainActor in self?.refreshAuthorization() }
        }
    }

    func refreshAuthorization() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let status = settings.authorizationStatus
            let banners = settings.alertSetting == .enabled || settings.lockScreenSetting == .enabled
                || settings.notificationCenterSetting == .enabled
            let sounds = settings.soundSetting == .enabled
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.authorization = status
                let allowed = status == .authorized || status == .provisional || status == .ephemeral
                self.bannersAllowed = allowed && banners
                self.soundsAllowed = allowed && sounds
            }
        }
    }

    // MARK: Tests and previews

    /// Ask the Mac to send a test through one path (it answers through that path only).
    func requestTest(_ path: AlertDeliveryPath, cue: AlertCue) {
        guard let send = links.values.first else {
            note = String(localized: "Connect to a Mac with agent alerts on to test.")
            return
        }
        note = send(.alertTest(AlertTestRequest(path: path, cue: cue)))
            ? (path == .push ? String(localized: "Asked the Mac to push a test. Lock the iPhone to see it.")
                             : String(localized: "Asked the Mac for a test alert."))
            : String(localized: "The Mac didn't get the request.")
    }

    /// A test on this iPhone alone, in 5 seconds (leave the app or lock it to see the banner).
    func localTest(_ cue: AlertCue) {
        var alert = AgentAlert(id: UUID().uuidString, reminder: 0, kind: .test, source: .claudeCode, session: "test",
                               createdAt: Date(), expiresAt: Date().addingTimeInterval(120))
        alert.cueOverride = cue
        let content = notificationContent(alert, macID: nil, sound: soundFile(for: cue))
        let request = UNNotificationRequest(identifier: alert.id, content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false))
        UNUserNotificationCenter.current().add(request)
        note = bannersAllowed ? String(localized: "A test arrives in 5 seconds.")
                              : String(localized: "Notifications are off for Moonlid in Settings, so no banner will show.")
    }

    /// Plays the cue now, in the app (Preview).
    func preview(_ cue: AlertCue) { playCue(cue, checkHeadphones: false) }

    func previewVoice() { speak(AlertKind.permission.spoken(.claudeCode), checkHeadphones: false) }

    // MARK: Custom sounds

    func importSound(from url: URL, for cue: AlertCue) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let result = try sounds.importSound(from: url, for: cue)
            update { if cue == .needsYou { $0.customNeedsYou = true } else { $0.customReady = true } }
            note = result.trimmed ? String(localized: "Imported and shortened to \(Int(AlertSoundLibrary.maxSeconds)) seconds.")
                                  : String(localized: "Imported.")
        } catch let failure as AlertSoundLibrary.Failure {
            note = failure.description
        } catch {
            note = String(localized: "That file couldn't be imported.")
        }
    }

    func resetSound(_ cue: AlertCue) {
        sounds.reset(cue)
        update { if cue == .needsYou { $0.customNeedsYou = false } else { $0.customReady = false } }
        note = String(localized: "Back to Moonlid's sound.")
    }

    // MARK: Context for the policy

    /// Alerts on the direct link come from the Mac this phone is connected to,
    /// so "viewing" means that Mac's stream, full screen and in front.
    private func context() -> PhoneAlertContext {
        let active = UIApplication.shared.applicationState == .active
        let pip = model?.pictureInPicture.isShowingWindow ?? false
        var viewing = false
        if let model, active, !pip, model.presentation == .session, model.receiver.connected, model.receiver.videoEnabled,
           !AppLockController.shared.isLocked {
            viewing = true
        }
        return PhoneAlertContext(appActive: active, pictureInPicture: pip, viewingMacFullScreen: viewing,
                                 micHoldActive: SkydiveAudioSessionGate.shared.micOwnsSession,
                                 headphones: Self.headphones(), bannersAllowed: bannersAllowed, soundsAllowed: soundsAllowed)
    }

    /// Wired headphones, or a Bluetooth output that identifies itself as headphones.
    /// A Bluetooth speaker or car looks the same to iOS, so anything else is uncertain.
    static func headphones(_ route: AVAudioSessionRouteDescription = AVAudioSession.sharedInstance().currentRoute)
        -> PhoneAlertContext.Headphones {
        guard let output = route.outputs.first else { return .uncertain }
        switch output.portType {
        case .headphones: return .verified
        case .builtInSpeaker, .builtInReceiver, .carAudio, .airPlay, .HDMI, .lineOut: return .notHeadphones
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP:
            let name = output.portName.lowercased()
            let known = ["airpods", "beats", "headphone", "buds", "earphone"]
            return known.contains { name.contains($0) } ? .verified : .uncertain
        default: return .uncertain
        }
    }

    // MARK: Audio (in-app only; the system plays notification sounds)

    private func soundFile(for cue: AlertCue) -> String {
        sounds.fileName(for: cue, preferCustom: preferences.usesCustom(cue))
    }

    private func soundURL(for cue: AlertCue) -> URL? {
        let name = soundFile(for: cue)
        if name == cue.customFileName { return sounds.customURL(cue) }
        return Bundle.main.url(forResource: (name as NSString).deletingPathExtension, withExtension: "wav")
    }

    private func playCue(_ cue: AlertCue, checkHeadphones: Bool) {
        guard prepareAudio(checkHeadphones: checkHeadphones), let url = soundURL(for: cue),
              let player = try? AVAudioPlayer(contentsOf: url) else { return }
        self.player?.stop()
        self.player = player
        player.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + player.duration + 0.3) { [weak self] in self?.finishAudio() }
    }

    private func speak(_ line: String, checkHeadphones: Bool) {
        guard prepareAudio(checkHeadphones: checkHeadphones) else { return }
        speech.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: line)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        speech.speak(utterance)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.finishAudio() }
    }

    /// Uses the session the app already has (the stream's mixing playback).
    /// With no stream it opens a mixing playback session (music keeps
    /// playing) and closes it after. Never during a live microphone hold.
    private func prepareAudio(checkHeadphones: Bool) -> Bool {
        guard !SkydiveAudioSessionGate.shared.micOwnsSession else { return false }
        if checkHeadphones, Self.headphones() != .verified { return false }
        guard !streamOwnsSession else { return true }
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || !session.categoryOptions.contains(.mixWithOthers) {
            // Mixing: music and other audio keep playing under the cue.
            guard (try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])) != nil else { return false }
        }
        guard (try? session.setActive(true)) != nil else { return false }
        activatedSession = true
        return true
    }

    /// The stream (connected) or a live hold has its own audio session setup: leave it as it is.
    private var streamOwnsSession: Bool { model?.receiver.connected == true }

    private func finishAudio() {
        guard activatedSession, player?.isPlaying != true, !speech.isSpeaking else { return }
        activatedSession = false
        // Only a session this cue opened, and only if nothing else took it meanwhile.
        guard !streamOwnsSession, !SkydiveAudioSessionGate.shared.micOwnsSession else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func routeChanged(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable,
              player?.isPlaying == true || speech.isSpeaking else { return }
        // Headphones went away mid-cue: stop rather than finish it out loud.
        player?.stop()
        speech.stopSpeaking(at: .immediate)
        finishAudio()
    }

    // MARK: Notifications

    private func notificationContent(_ alert: AgentAlert, macID: String?, sound: String?) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        // Generic on the lock screen: no session label, prompt, path or command.
        let mac = Self.macName(macID)
        content.body = alert.kind == .test ? String(localized: "This is how agent alerts look and sound.")
                                           : String(localized: "On \(mac). Tap to review.")
        content.categoryIdentifier = Self.category
        content.threadIdentifier = "moonlid-agent-\(alert.cue?.rawValue ?? "status")"
        content.interruptionLevel = .active
        content.userInfo = ["e": alert.id, "r": alert.reminder, "k": alert.kind.rawValue, "mac": macID ?? "",
                            "s": alert.session, "l": alert.label ?? ""]
        if let sound { content.sound = UNNotificationSound(named: UNNotificationSoundName(sound)) }
        return content
    }

    static func macName(_ macID: String?) -> String {
        macID.flatMap { id in TrustStore.receiverRole.pinnedPeers().first { $0.peerID == id }?.displayName }
            ?? String(localized: "your Mac")
    }

    // MARK: Taps

    fileprivate func opened(userInfo: [AnyHashable: Any], shownText: String, acknowledged: Bool) {
        guard let id = userInfo["e"] as? String else { return }
        var macID = (userInfo["mac"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if macID == nil, let tag = userInfo["m"] as? String { macID = AgentAlertPush.shared.macID(forTag: tag) }
        inbox.seen(id, how: acknowledged ? .acknowledged : .opened, macID: macID, send: macID.flatMap { links[$0] })
        guard !acknowledged else { return }
        // A push carries only a generic kind: its own text says what it was.
        let title = (userInfo["k"] as? String).flatMap(AlertKind.init(rawValue:))?.title(.claudeCode) ?? shownText
        let label = (userInfo["l"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let connected = model?.receiver.connectedMacPeerID
        pendingOpen = OpenRequest(id: id, title: title, macID: macID, macName: Self.macName(macID), label: label,
                                  stale: inbox.isOver(id), needsConnect: macID != nil && connected != nil && connected != macID)
        performPendingOpen()
    }

    /// Shows the right Mac: back to its session, or connects to it when no
    /// other Mac is in use. App lock and Control apply as they always do.
    private func performPendingOpen() {
        guard let request = pendingOpen, model != nil, !AppLockController.shared.isLocked else { return }
        pendingOpen = nil
        openRequest = request
        guard let model, let macID = request.macID, !request.stale else { return }
        if model.receiver.connectedMacPeerID == macID {
            model.resumeSession()
        } else if model.receiver.connectedMacPeerID == nil {
            model.receiver.connectPrimary(peerID: macID)
        }
    }

    func connect(to request: OpenRequest) {
        guard let macID = request.macID else { return }
        model?.receiver.connectPrimary(peerID: macID)
        openRequest = nil
    }

    func dismissInApp(acknowledge: Bool) {
        if acknowledge, let current = inApp { inbox.seen(current.id, how: .acknowledged, macID: current.macID,
                                                         send: current.macID.flatMap { links[$0] }) }
        inApp = nil
    }

    private func pushStatusChanged(_ status: AgentAlertPush.Status) {
        push = status
        let ready = status == .registered
        if preferences.pushReady != ready { update { $0.pushReady = ready } }
    }
}

// MARK: - Presenting (the policy already decided)

extension AgentAlertCenter: PhoneAlertPresenting {
    func present(_ alert: AgentAlert, macID: String?, presentation: PhonePresentation) {
        switch presentation.banner {
        case .system(let cue):
            let content = notificationContent(alert, macID: macID, sound: cue.map(soundFile(for:)))
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: alert.id, content: content, trigger: nil))
        case .inApp:
            inApp = InAppAlert(id: alert.id, title: alert.title, macID: macID,
                               detail: alert.label.map { String(localized: "\(Self.macName(macID)) · \($0)") } ?? Self.macName(macID))
        case .none:
            break
        }
        switch presentation.audio {
        case .none: break
        case .cue(let cue):
            playCue(cue, checkHeadphones: preferences.headphonesOnly)
        case .speak(let line):
            speak(line, checkHeadphones: preferences.headphonesOnly)
        }
    }

    func withdraw(ids: [String]) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
        if let current = inApp, ids.contains(current.id) { inApp = nil }
    }

    func shownPresentationIDs() async -> Set<String> {
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        return Set(delivered.compactMap { note in
            let info = note.request.content.userInfo
            guard let id = info["e"] as? String else { return nil }
            return "\(id).\((info["r"] as? Int) ?? 0)"
        })
    }
}

// MARK: - The Skydive link (transport only)

extension AgentAlertCenter: SkydiveAlertSink {
    func alertLinkReady(macID: String?, send: @escaping @MainActor (SkydiveControl) -> Bool) {
        let key = macID ?? ""
        links[key] = send
        linkedMacs = Set(links.keys)
        // Tell the Mac what this phone wants (Off included), then anything seen while away.
        _ = send(.alertPreferences(preferences))
        inbox.flushSeen(macID: macID, send: send)
        if let macID { AgentAlertPush.shared.macLinked(macID) }
    }

    func alertLinkLost() {
        links.removeAll()
        linkedMacs = []
        inbox.connectionLost()
    }

    func alertMessage(_ control: SkydiveControl, macID: String?) {
        let key = macID ?? ""
        guard let send = links[key] else { return }
        switch control {
        case .alertEvent(let alert): Task { await inbox.receive(alert, macID: macID, send: send) }
        case .alertWithdraw(let withdrawal): inbox.withdraw(withdrawal.ids)
        case .alertStatus(let status): macStatus[key] = status
        default: break
        }
    }
}

// MARK: - Notification delegate

extension AgentAlertCenter: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let content = notification.request.content
        let info = content.userInfo
        let hasSound = content.sound != nil
        let fromPush = notification.request.trigger is UNPushNotificationTrigger
        let id = info["e"] as? String, reminder = (info["r"] as? Int) ?? 0
        nonisolated(unsafe) let completion = completionHandler
        Task { @MainActor in
            // A push that a direct copy already showed (or that's over) stays quiet.
            if fromPush, let id {
                let alert = AgentAlert(id: id, reminder: reminder, kind: .test, source: .claudeCode, session: "push",
                                       createdAt: Date(), expiresAt: Date().addingTimeInterval(60))
                guard AgentAlertCenter.shared.inbox.pushArrived(alert) else { return completion([]) }
            }
            // Never into a live Talk or Dictate hold: the banner shows, silently.
            let sound = hasSound && !SkydiveAudioSessionGate.shared.micOwnsSession
            completion(sound ? [.banner, .list, .sound] : [.banner, .list])
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        nonisolated(unsafe) let info = response.notification.request.content.userInfo
        let shownText = response.notification.request.content.body
        let action = response.actionIdentifier
        nonisolated(unsafe) let completion = completionHandler
        Task { @MainActor in
            switch action {
            case UNNotificationDefaultActionIdentifier:
                AgentAlertCenter.shared.opened(userInfo: info, shownText: shownText, acknowledged: false)
            case AgentAlertCenter.gotItAction:
                AgentAlertCenter.shared.opened(userInfo: info, shownText: shownText, acknowledged: true)
            default: break // dismissed: not seen
            }
            completion()
        }
    }
}

/// Installs the notification delegate before launch finishes (cold-start taps).
final class AgentAlertAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MainActor.assumeIsolated { AgentAlertCenter.shared.installAtLaunch() }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { AgentAlertPush.shared.tokenReceived(deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MainActor.assumeIsolated { AgentAlertPush.shared.registrationFailed() }
    }
}
