import AppKit
import Combine
import SkydiveCore
import SkydiveMac

/// The status item's menu: reads `SenderController` and `SkydiveHost` into a
/// `KeepAwakeMenuState`, renders it, and carries out what's chosen. While the menu is open a
/// 1 s timer (in the menu's event-tracking run loop mode) and every published change re-render
/// it in place, so the countdown stays current and a session ending shows at once.
@MainActor
final class KeepAwakeMenuController: NSObject, NSMenuDelegate {
    let renderer = KeepAwakeMenuRenderer()
    var menu: NSMenu { renderer.menu }
    private let controller: SenderController
    private var host: SkydiveHost { controller.skydive }
    private let untilPanel = KeepAwakeUntilPanel()
    private let ticker = KeepAwakeMenuTicker()
    private var observations: [AnyCancellable] = []
    private(set) var isOpen = false
    var now: () -> Date = Date.init
    var clock = KeepAwakeClock()

    init(controller: SenderController) {
        self.controller = controller
        super.init()
        menu.delegate = self
        renderer.perform = { [weak self] action in self?.perform(action) }
        // On the main queue whichever thread published (as the popover's observer did).
        observations.append(controller.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.renderSoon() }
        })
        observations.append(controller.skydive.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.renderSoon() }
        })
        render()
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        controller.refreshClosedLidState()
        refreshApps()
        render()
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isOpen = true
        ticker.start { [weak self] in self?.tick() }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isOpen = false
        ticker.stop()
    }

    /// Each second while open: a timer that expired ends the session even if the run loop is
    /// busy tracking the menu, and the countdown moves on.
    func tick() {
        host.checkDeadline()
        refreshApps()
        render()
    }

    /// The running apps, read on open and each second while open (not on every change).
    private var runningApps: [KeepAwakeMenuState.App] = []
    private var renderPending = false

    private func refreshApps() {
        runningApps = RunningApps.userApps().map { .init(instance: RunningApps.instance(of: $0)) }
    }

    /// A published change while open: one render shortly after, however many changes arrive (a
    /// microphone level changes many times a second). objectWillChange fires before the value
    /// changes, so it never renders synchronously. Closed, the menu renders when it next opens.
    private func renderSoon() {
        guard isOpen, !renderPending else { return }
        renderPending = true
        // The main queue is served while the menu tracks (common modes).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.renderPending = false
                if self.isOpen { self.render() }
            }
        }
    }

    func render() {
        renderer.render(KeepAwakeMenuModel.items(state(), now: now(), clock: clock))
    }

    // MARK: State

    func state() -> KeepAwakeMenuState {
        var s = KeepAwakeMenuState()
        s.availability = host.availability
        s.condition = host.sessionCondition
        s.trigger = host.sessionTrigger
        s.resumedAfterRestart = host.resumedAfterRestart
        s.lastEnd = host.lastEnd
        s.allowDisplaySleep = host.preferences.allowDisplaySleep
        s.displayHoldRefused = host.displayHoldRefused
        s.hasLid = LidMonitor.readClamshellClosed() != nil
        s.lidSleep = Self.lidSleep(controller.closedLidState)
        s.lidNotice = controller.closedLidNotice.map(lidNoticeWarning)
        s.problem = host.problem
        s.safetyNote = host.safetyNote
        s.microphoneWarnings = microphoneWarnings()
        s.devices = controller.activeDisplayEntries.map { entry in
            let session = controller.session(for: entry.id)
            return KeepAwakeMenuState.Device(
                id: entry.id, name: entry.name,
                status: CanonicalRuntimeStatus.entryStatusText(mode: entry.mode, routeLabel: entry.routeLabel, phase: entry.phase),
                videoOn: entry.videoActive, inputOn: entry.allowInput,
                canPauseOrResume: session?.canPauseOrResume ?? false, isPaused: session?.isPaused ?? false)
        }
        s.receiverModeEnabled = controller.receiverModeEnabled
        s.receiverStatus = controller.receiverModeEnabled ? ReceiverController.shared.statusTitle : nil
        s.hasBattery = host.power.hasBattery
        s.allowBattery = host.preferences.power.allowBattery
        s.batteryReserve = host.preferences.power.batteryReserve
        s.darkenOnLidClose = host.darkenOnLidClose
        switch host.backlight[.displayBrightness] {
        case .restorePending?, .restoreFailed?: s.brightnessPending = true
        default: s.brightnessPending = false
        }
        s.runningApps = runningApps
        return s
    }

    static func lidSleep(_ state: ClosedLidState) -> KeepAwakeMenuState.LidSleep {
        switch state {
        case .off: .allowed
        case .onByMEOW: .preventedByMoonlid
        case .onExternally: .preventedElsewhere
        case .authorizing: .waitingForApproval
        case .unknown: .unknown
        }
    }

    private func lidNoticeWarning(_ notice: ClosedLidNotice) -> KeepAwakeMenuState.Warning {
        let text = ClosedLidAvailabilityRow.text(for: notice)
        switch notice {
        case .confirmRestoreWithUtilities:
            return .init(id: "lidNotice", text: text, actions: [
                (String(localized: "Turn Sleep Back On Anyway"), .lidNotice("restoreAnyway")),
                (String(localized: "Keep Sleep Off"), .lidNotice("dismiss")),
            ])
        case .confirmExternalRestore:
            return .init(id: "lidNotice", text: text, actions: [
                (String(localized: "Turn Sleep Back On"), .lidNotice("confirmExternal")),
                (String(localized: "Cancel"), .lidNotice("dismiss")),
            ])
        default:
            return .init(id: "lidNotice", text: text, actions: [(String(localized: "Dismiss"), .lidNotice("dismiss"))])
        }
    }

    /// The menu-bar Skydive warnings, as the old popover showed them.
    private func microphoneWarnings() -> [KeepAwakeMenuState.Warning] {
        var warnings: [KeepAwakeMenuState.Warning] = []
        if let hold = host.skydiveHold {
            var actions: [(String, KeepAwakeMenuAction)] = [(String(localized: "Retry Mute"), .microphone("retryMute"))]
            if hold.inputHeld { actions.append((String(localized: "Restore Mac Microphone Now…"), .microphone("restoreOverSkydive"))) }
            warnings.append(.init(id: "skydiveHold", text: hold.detail, actions: actions))
        }
        let borrowed: Bool = switch host.inputStatus {
        case .borrowed, .switching: true
        default: false
        }
        let pending: Bool = if case .pendingRestore = host.inputStatus { true } else { false }
        if host.skydiveHold == nil, host.currentInputIsLoopback && !borrowed || pending {
            warnings.append(.init(id: "macInput", text: String(localized: "Mac input: \(host.currentInputName)"),
                                  actions: [(String(localized: "Restore Mac Microphone Now"), .microphone("restore"))]))
        }
        return warnings
    }

    // MARK: Actions

    func perform(_ action: KeepAwakeMenuAction) {
        switch action {
        case .endSession:
            host.stopAvailability()
        case .start(let choice):
            host.startSession(choice)
        case .otherTime:
            untilPanel.show(replacing: host.availability.isActive) { [weak self] minutes in
                self?.host.startSession(.minutes(minutes))
            }
        case .whileApp(let app):
            host.startSession(.untilStopped, condition: .appRunning(app))
        case .whileDownloading:
            chooseDownload()
        case .toggleDisplaySleep:
            host.setAllowDisplaySleep(!host.preferences.allowDisplaySleep)
        case .toggleLidSleep:
            toggleLidSleep()
        case .turnSleepBackOn:
            if controller.closedLidState == .onExternally {
                controller.requestExternalClosedLidRestore()
            } else {
                controller.setClosedLidAvailability(false)
            }
        case .screenSaverSettings:
            openScreenSaverSettings()
        case .restore(let item):
            switch item {
            case .sleepStillDisabled: controller.setClosedLidAvailability(false)
            case .brightnessAwaitingLidOpen, .brightnessRestoreFailed: host.restorePanel(reason: "requested on the Mac")
            case .defaultInputNotRestored: host.restoreMacMicrophoneNow()
            case .recoveryError: host.dismissRecoveryErrors()
            case .holdNotReleased: host.refreshRestorations()
            }
        case .lidNotice(let choice):
            switch choice {
            case "restoreAnyway": controller.setClosedLidAvailability(false, confirmedDespiteUtilities: true)
            case "confirmExternal": controller.confirmExternalClosedLidRestore()
            default: controller.dismissClosedLidNotice()
            }
        case .microphone(let choice):
            switch choice {
            case "retryMute": _ = host.retrySkydiveMute()
            case "restoreOverSkydive": confirmRestoreOverSkydive()
            default: host.restoreMacMicrophoneNow()
            }
        case .pauseOrResume(let id):
            guard let session = controller.session(for: id), session.canPauseOrResume else { return }
            if session.isPaused { session.sender.resumeDisplay() } else { session.sender.pauseDisplay() }
        case .reconnect(let id):
            guard let session = controller.session(for: id) else { return }
            if session.failed { controller.retry(session) } else { session.sender.forceReconnect() }
        case .disconnect(let id):
            guard let session = controller.session(for: id) else { return }
            controller.disconnect(session)
        case .toggleReceiverMode:
            controller.setReceiverModeEnabled(!controller.receiverModeEnabled)
        case .toggleBattery:
            let policy = host.preferences.power
            host.setPowerPolicy(PowerPolicy(allowBattery: !policy.allowBattery, batteryReserve: policy.batteryReserve))
        case .toggleDarken:
            host.darkenOnLidClose.toggle()
        case .restoreBrightness:
            host.restorePanel(reason: "requested on the Mac")
        case .settings:
            MacSettingsWindow.show()
        case .about:
            NSApp.activate(ignoringOtherApps: true)
            NSApp.orderFrontStandardAboutPanel(nil)
        case .help:
            NSWorkspace.shared.open(ProjectLinks.gitHub)
        case .quit:
            NSApp.terminate(nil)
        }
        render()
    }

    /// Unchecking Allow Sleep When Lid Closes turns off sleep for the whole Mac: say so and ask
    /// first, then go through the existing administrator prompt. Checking it goes through the
    /// existing restore flow (which asks first when sleep was turned off outside Moonlid).
    private func toggleLidSleep() {
        switch controller.closedLidState {
        case .off:
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = String(localized: "Turn off sleep for this whole Mac?")
            alert.informativeText = String(localized: "This Mac won't sleep at all, not with the lid closed and not from Apple menu → Sleep, until you turn sleep back on. It isn't tied to this session and won't end when the session ends. Keep it on power and ventilated. macOS asks for an administrator password.")
            alert.addButton(withTitle: String(localized: "Turn Off Sleep…"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.alertStyle = .warning
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            controller.setClosedLidAvailability(true)
        case .onByMEOW:
            controller.setClosedLidAvailability(false)
        case .onExternally:
            controller.requestExternalClosedLidRestore()
        case .authorizing, .unknown:
            break
        }
    }

    private func confirmRestoreOverSkydive() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "Restore the Mac microphone while Skydive may still be listening?")
        alert.informativeText = SkydiveHoldBanner.restoreWarning
        alert.addButton(withTitle: String(localized: "Restore Mac Microphone"))
        alert.addButton(withTitle: String(localized: "Keep the Virtual Microphone"))
        alert.alertStyle = .warning
        if alert.runModal() == .alertFirstButtonReturn { host.restoreMacMicrophoneOverSkydive() }
    }

    /// While File Is Downloading…: the person picks the partial file in an open panel (no folder
    /// is listed or scanned by Moonlid). Something that can't be followed is explained, with a
    /// timed session as the way instead.
    private func chooseDownload() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose a download in progress (.download, .crdownload or .part).")
        panel.prompt = String(localized: "Keep Awake Until Done")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        switch DownloadWatch.make(for: url) {
        case .success(let watch):
            if !host.startSession(.untilStopped, condition: .fileDownloading(watch)), let problem = host.problem {
                explain(problem)
            }
        case .failure(let refusal):
            explain(refusal.localizedDescription)
        }
    }

    private func explain(_ text: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Moonlid can't follow that download")
        alert.informativeText = text
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private func openScreenSaverSettings() {
        for pane in ["com.apple.Lock-Screen-Settings.extension", "com.apple.ScreenSaver-Settings.extension"] {
            if let url = URL(string: "x-apple.systempreferences:\(pane)"), NSWorkspace.shared.open(url) { return }
        }
    }
}
