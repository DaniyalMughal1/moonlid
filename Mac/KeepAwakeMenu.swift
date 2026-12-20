import AppKit
import SkydiveCore

// The menu bar's menu: one click shows the keep-awake session first (how long the Mac stays
// awake, its options, End), then Start New Session, then devices, Quick Settings and the app.
// `KeepAwakeMenuModel` turns a snapshot of the app's state into items (pure, tested in MacTests);
// `KeepAwakeMenuRenderer` applies them to one NSMenu in place, keyed by item id, so the open
// menu updates (the countdown every second, a session ending) without being rebuilt under the
// pointer.

// MARK: State

/// Everything the menu shows, read from the app in one go.
struct KeepAwakeMenuState: Equatable {
    /// Whether the Mac can sleep with its lid closed (macOS SleepDisabled), as the menu shows it.
    enum LidSleep: Equatable {
        /// Not read yet: no control and no warning.
        case notApplicable
        case allowed
        /// Sleep is off for the whole Mac, turned off by Moonlid.
        case preventedByMoonlid
        /// Sleep is off, and Moonlid has no record of doing it (another app, an earlier boot).
        case preventedElsewhere
        case waitingForApproval
        case unknown
    }

    struct Device: Equatable {
        var id: String
        var name: String
        var status: String
        var videoOn: Bool
        var inputOn: Bool
        var canPauseOrResume: Bool
        var isPaused: Bool
    }

    struct App: Equatable {
        var instance: RunningAppInstance
    }

    /// A warning that stays until it's resolved, with the actions that resolve it.
    struct Warning: Equatable {
        var id: String
        var text: String
        var actions: [(title: String, action: KeepAwakeMenuAction)]

        static func == (a: Warning, b: Warning) -> Bool {
            a.id == b.id && a.text == b.text && a.actions.map(\.title) == b.actions.map(\.title)
                && a.actions.map(\.action) == b.actions.map(\.action)
        }
    }

    var availability: AvailabilityState = .off
    var condition: SessionCondition?
    var trigger: SessionTrigger?
    var resumedAfterRestart = false
    var lastEnd: AvailabilityEndReason?
    var allowDisplaySleep = true
    var displayHoldRefused = false
    var lidSleep: LidSleep = .notApplicable
    /// A pending closed-lid message (a confirmation, a cancelled prompt), with its actions.
    var lidNotice: Warning?
    var problem: String?
    var safetyNote: String?
    /// Skydive or the Mac's input needing attention (Retry Mute, Restore Mac Microphone Now).
    var microphoneWarnings: [Warning] = []
    var devices: [Device] = []
    var receiverModeEnabled = false
    var receiverStatus: String?
    var hasBattery = false
    var allowBattery = false
    var batteryReserve = PowerPolicy.defaultReserve
    var hasLid = false
    var darkenOnLidClose = true
    var brightnessPending = false
    var runningApps: [App] = []
}

// MARK: Items

enum KeepAwakeMenuAction: Equatable {
    case endSession
    case start(DurationChoice)
    case otherTime
    case whileApp(RunningAppInstance)
    case whileDownloading
    case toggleDisplaySleep
    case toggleLidSleep
    case turnSleepBackOn
    case screenSaverSettings
    case restore(PendingRestoration)
    case lidNotice(String)
    case microphone(String)
    case pauseOrResume(deviceID: String)
    case reconnect(deviceID: String)
    case disconnect(deviceID: String)
    case toggleReceiverMode
    case toggleBattery
    case toggleDarken
    case restoreBrightness
    case settings
    case about
    case help
    case quit
}

struct KeepAwakeMenuItem: Equatable {
    enum Kind: Equatable {
        case action
        /// Not clickable: a line of status.
        case info
        /// Not clickable, marked with a warning sign.
        case warning
        case header
        case separator
        /// The custom summary at the top: a title and an optional second line.
        case summary(detail: String?)
        case submenu([KeepAwakeMenuItem])
    }

    var id: String
    var title = ""
    var kind: Kind = .action
    var action: KeepAwakeMenuAction?
    var checked = false
    var enabled = true
    var keyEquivalent = ""
    /// An explanation (the tooltip, which VoiceOver also reads as help).
    var help: String?
    /// An app's icon in While App Is Running.
    var appProcessID: Int32?
}

/// Times and durations in the user's locale (injected for tests).
struct KeepAwakeClock {
    var locale: Locale = .autoupdatingCurrent
    var calendar: Calendar = .autoupdatingCurrent

    func time(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateStyle = .none
        f.timeStyle = .short
        return f.string(from: date)
    }

    /// "24 min", "1 hr, 5 min", "45 sec": minutes round up, so it never reads less than is left.
    func remaining(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.up)))
        let f = DateComponentsFormatter()
        var calendar = self.calendar
        calendar.locale = locale
        f.calendar = calendar
        f.unitsStyle = .short
        if s < 60 {
            f.allowedUnits = [.second]
            return f.string(from: TimeInterval(s)) ?? "\(s) s"
        }
        f.allowedUnits = [.hour, .minute]
        let minutes = (s + 59) / 60
        return f.string(from: TimeInterval(minutes * 60)) ?? "\(minutes) min"
    }

    /// "Ends at 8:00 PM", or "Ends tomorrow at 7:30 AM" past midnight.
    func ends(_ end: Date, now: Date) -> String {
        if calendar.isDate(end, inSameDayAs: now) { return String(localized: "Ends at \(time(end))") }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(end, inSameDayAs: tomorrow) {
            return String(localized: "Ends tomorrow at \(time(end))")
        }
        let f = DateFormatter()
        f.locale = locale
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateStyle = .medium
        f.timeStyle = .short
        return String(localized: "Ends \(f.string(from: end))")
    }
}

enum KeepAwakeMenuModel {
    static let idleSummary = String(localized: "No active keep-awake session")

    /// The summary's title and its second line (the trigger, when known).
    static func summary(_ s: KeepAwakeMenuState, now: Date, clock: KeepAwakeClock) -> (title: String, detail: String?) {
        let title: String
        switch s.availability {
        case .timed(_, let deadline):
            title = String(localized: "\(clock.remaining(deadline.timeIntervalSince(now))) left · \(clock.ends(deadline, now: now))")
        case .untilStopped(let since):
            if let condition = s.condition {
                title = "\(condition.title) · " + String(localized: "Since \(clock.time(since))")
            } else {
                title = String(localized: "Indefinite · Since \(clock.time(since))")
            }
        case .off, .restorationPending:
            return (idleSummary, nil)
        }
        var detail: String?
        switch (s.trigger, s.resumedAfterRestart) {
        case (.mac?, false): detail = String(localized: "Started on Mac")
        case (.mac?, true): detail = String(localized: "Started on Mac · resumed after Moonlid restarted")
        case (nil, true): detail = String(localized: "Resumed after Moonlid restarted")
        case (nil, false): detail = nil
        }
        return (title, detail)
    }

    static func items(_ s: KeepAwakeMenuState, now: Date, clock: KeepAwakeClock = KeepAwakeClock()) -> [KeepAwakeMenuItem] {
        var items: [KeepAwakeMenuItem] = []
        let active = s.availability.isActive

        // 1. Current Session
        items.append(.init(id: "session.header", title: String(localized: "Current Session"), kind: .header))
        let summary = summary(s, now: now, clock: clock)
        items.append(.init(id: "session.summary", title: summary.title, kind: .summary(detail: summary.detail)))
        items += warnings(s)

        // 2. Session options, 3. End Current Session
        if active {
            items.append(.init(id: "options.separator", kind: .separator))
            items.append(.init(id: "options.displaySleep", title: String(localized: "Allow Display Sleep"),
                               action: .toggleDisplaySleep, checked: s.allowDisplaySleep,
                               help: s.allowDisplaySleep
                                   ? String(localized: "The display may sleep as usual while the Mac stays awake.")
                                   : String(localized: "The display stays on until this session ends.")))
            if s.displayHoldRefused {
                items.append(.init(id: "options.displayRefused", title: String(localized: "macOS didn't allow keeping the display on"),
                                   kind: .warning))
            }
            items += lidOption(s)
            items.append(.init(id: "options.screenSaver", title: String(localized: "Screen Saver Timing…"),
                               action: .screenSaverSettings,
                               help: String(localized: "Opens Lock Screen in System Settings. Moonlid doesn't change when the screen saver starts or when the Mac locks.")))
            items.append(.init(id: "end.separator", kind: .separator))
            items.append(.init(id: "end", title: String(localized: "End Current Session"), action: .endSession,
                               help: String(localized: "Lets this Mac sleep normally again. Connected devices stay connected.")))
        }

        // 4. Start New Session, 5. While App Is Running / While File Is Downloading…
        items.append(.init(id: "start.separator", kind: .separator))
        items.append(.init(id: "start", title: String(localized: "Start New Session"), kind: .submenu(startItems(s))))

        // 6. Devices, Quick Settings, the app
        items.append(.init(id: "devices.separator", kind: .separator))
        items += deviceItems(s)
        items.append(.init(id: "quick", title: String(localized: "Quick Settings"), kind: .submenu(quickSettings(s))))
        items.append(.init(id: "app.separator", kind: .separator))
        items.append(.init(id: "settings", title: String(localized: "Settings…"), action: .settings, keyEquivalent: ","))
        items.append(.init(id: "about", title: String(localized: "About Moonlid"), action: .about))
        items.append(.init(id: "help", title: String(localized: "Moonlid Help"), action: .help))
        items.append(.init(id: "quit.separator", kind: .separator))
        items.append(.init(id: "quit", title: String(localized: "Quit Moonlid"), action: .quit, keyEquivalent: "q"))
        return items
    }

    // MARK: Sections

    /// What must stay visible until it's resolved, active or not: sleep still off for the whole
    /// Mac, anything not yet restored, a safety stop, a refused start, and the microphone.
    private static func warnings(_ s: KeepAwakeMenuState) -> [KeepAwakeMenuItem] {
        var items: [KeepAwakeMenuItem] = []
        switch s.lidSleep {
        case .preventedByMoonlid:
            items.append(.init(id: "warn.sleepOff", title: String(localized: "Sleep is off for the whole Mac (turned off by Moonlid)"),
                               kind: .warning,
                               help: String(localized: "This Mac won't sleep at all, even with its lid closed, until sleep is turned back on.")))
            items.append(.init(id: "warn.sleepOff.restore", title: String(localized: "Turn Sleep Back On…"), action: .turnSleepBackOn))
        case .preventedElsewhere:
            items.append(.init(id: "warn.sleepOff", title: String(localized: "Sleep is off for the whole Mac (not by Moonlid)"),
                               kind: .warning,
                               help: String(localized: "Another app, an administrator or an earlier session turned sleep off. Moonlid leaves it alone unless you ask.")))
            items.append(.init(id: "warn.sleepOff.restore", title: String(localized: "Turn Sleep Back On…"), action: .turnSleepBackOn))
        default:
            break
        }
        if let notice = s.lidNotice { items += warning(notice) }
        if case .restorationPending(let pending) = s.availability {
            for (i, item) in pending.enumerated() where item != .sleepStillDisabled || s.lidSleep != .preventedByMoonlid {
                items.append(.init(id: "warn.pending.\(i)", title: item.message, kind: .warning))
                if let (title, action) = restorationAction(item) {
                    items.append(.init(id: "warn.pending.\(i).action", title: title, action: action))
                }
            }
        }
        if !s.availability.isActive, let end = s.lastEnd, case .safety = end {
            items.append(.init(id: "warn.safety", title: end.message, kind: .warning))
        } else if let note = s.safetyNote {
            items.append(.init(id: "warn.safety", title: note, kind: .warning))
        }
        if let problem = s.problem { items.append(.init(id: "warn.problem", title: problem, kind: .warning)) }
        for warning in s.microphoneWarnings { items += self.warning(warning) }
        return items
    }

    private static func warning(_ w: KeepAwakeMenuState.Warning) -> [KeepAwakeMenuItem] {
        [.init(id: "warn.\(w.id)", title: w.text, kind: .warning)]
            + w.actions.enumerated().map { i, a in .init(id: "warn.\(w.id).\(i)", title: a.title, action: a.action) }
    }

    static func restorationAction(_ item: PendingRestoration) -> (String, KeepAwakeMenuAction)? {
        switch item {
        case .sleepStillDisabled: (String(localized: "Turn Sleep Back On…"), .turnSleepBackOn)
        case .brightnessAwaitingLidOpen, .brightnessRestoreFailed: (String(localized: "Restore Brightness"), .restore(item))
        case .defaultInputNotRestored: (String(localized: "Restore Mac Microphone Now"), .restore(item))
        case .recoveryError: (String(localized: "Dismiss"), .restore(item))
        case .holdNotReleased: (String(localized: "Check Again"), .restore(item))
        }
    }

    private static func lidOption(_ s: KeepAwakeMenuState) -> [KeepAwakeMenuItem] {
        let title = String(localized: "Allow Sleep When Lid Closes")
        guard s.hasLid else { return [] }
        switch s.lidSleep {
        case .notApplicable:
            return []
        case .allowed:
            return [.init(id: "options.lidSleep", title: title, action: .toggleLidSleep, checked: true,
                          help: String(localized: "Unchecking turns off sleep for the whole Mac until you turn it back on. macOS asks for an administrator password."))]
        case .preventedByMoonlid:
            return [.init(id: "options.lidSleep", title: title, action: .toggleLidSleep, checked: false,
                          help: String(localized: "Sleep is off for the whole Mac. Checking turns it back on (administrator password)."))]
        case .preventedElsewhere:
            return [.init(id: "options.lidSleep", title: title, action: .toggleLidSleep, checked: false,
                          help: String(localized: "Sleep was turned off outside Moonlid. Checking asks before turning it back on."))]
        case .waitingForApproval:
            return [.init(id: "options.lidSleep", title: String(localized: "Waiting for Administrator Approval…"), enabled: false)]
        case .unknown:
            return [.init(id: "options.lidSleep", title: title, enabled: false,
                          help: String(localized: "Moonlid can't read this Mac's sleep setting, so it won't change it."))]
        }
    }

    private static func startItems(_ s: KeepAwakeMenuState) -> [KeepAwakeMenuItem] {
        let indefinite: Bool = {
            if case .untilStopped = s.availability, s.condition == nil { return true }
            return false
        }()
        var items: [KeepAwakeMenuItem] = [
            .init(id: "start.indefinitely", title: String(localized: "Indefinitely"), action: .start(.untilStopped), checked: indefinite),
            .init(id: "start.minutes", title: String(localized: "Minutes"), kind: .submenu(DurationChoice.minutePresets.map { m in
                .init(id: "start.minutes.\(m)", title: String(localized: "\(m) minutes"), action: .start(.minutes(m)))
            })),
            .init(id: "start.hours", title: String(localized: "Hours"), kind: .submenu(DurationChoice.hourPresets.map { h in
                .init(id: "start.hours.\(h)", title: h == 1 ? String(localized: "1 hour") : String(localized: "\(h) hours"),
                      action: .start(.minutes(h * 60)))
            })),
            .init(id: "start.other", title: String(localized: "Other Time / Until…"), action: .otherTime),
            .init(id: "start.conditions.separator", kind: .separator),
        ]
        let apps: [KeepAwakeMenuItem] = s.runningApps.isEmpty
            ? [.init(id: "start.app.none", title: String(localized: "No Apps Running"), enabled: false)]
            : s.runningApps.map { app in
                let current = s.condition == .appRunning(app.instance)
                return .init(id: "start.app.\(app.instance.processID)", title: app.instance.name, action: .whileApp(app.instance),
                             checked: current, appProcessID: app.instance.processID)
            }
        items.append(.init(id: "start.app", title: String(localized: "While App Is Running"), kind: .submenu(apps)))
        let downloading: Bool = {
            if case .fileDownloading = s.condition { return true }
            return false
        }()
        items.append(.init(id: "start.download", title: String(localized: "While File Is Downloading…"), action: .whileDownloading,
                           checked: downloading,
                           help: String(localized: "Choose a download in progress from Safari, Chrome, Edge, other Chromium browsers or Firefox.")))
        if s.availability.isActive {
            items.append(.init(id: "start.replaces", title: String(localized: "Replaces the current session"), kind: .info))
        }
        return items
    }

    private static func deviceItems(_ s: KeepAwakeMenuState) -> [KeepAwakeMenuItem] {
        guard !s.devices.isEmpty else {
            return [.init(id: "devices.none", title: String(localized: "No devices connected"), kind: .info)]
        }
        var items: [KeepAwakeMenuItem] = [.init(id: "devices.header", title: String(localized: "Connected Devices"), kind: .header)]
        for d in s.devices {
            var actions: [KeepAwakeMenuItem] = [
                .init(id: "device.\(d.id).status", title: d.status, kind: .info),
                .init(id: "device.\(d.id).video", title: d.videoOn ? String(localized: "Video: On") : String(localized: "Video: Off"), kind: .info),
                .init(id: "device.\(d.id).input", title: d.inputOn ? String(localized: "Input: On") : String(localized: "Input: Off"), kind: .info),
                .init(id: "device.\(d.id).separator", kind: .separator),
            ]
            if d.canPauseOrResume {
                actions.append(.init(id: "device.\(d.id).pause", title: d.isPaused ? String(localized: "Resume") : String(localized: "Pause"),
                                     action: .pauseOrResume(deviceID: d.id)))
            }
            actions.append(.init(id: "device.\(d.id).reconnect", title: String(localized: "Reconnect"), action: .reconnect(deviceID: d.id)))
            actions.append(.init(id: "device.\(d.id).disconnect", title: String(localized: "Disconnect"), action: .disconnect(deviceID: d.id)))
            items.append(.init(id: "device.\(d.id)", title: "\(d.name) — \(d.status)", kind: .submenu(actions)))
        }
        return items
    }

    private static func quickSettings(_ s: KeepAwakeMenuState) -> [KeepAwakeMenuItem] {
        var items: [KeepAwakeMenuItem] = [
            .init(id: "quick.receiver", title: String(localized: "Use This Mac as a Display"), action: .toggleReceiverMode,
                  checked: s.receiverModeEnabled),
        ]
        if s.receiverModeEnabled, let status = s.receiverStatus {
            items.append(.init(id: "quick.receiver.status", title: status, kind: .info))
        }
        if s.hasBattery || s.hasLid { items.append(.init(id: "quick.separator", kind: .separator)) }
        if s.hasBattery {
            items.append(.init(id: "quick.battery", title: String(localized: "Allow Battery Use"), action: .toggleBattery,
                               checked: s.allowBattery,
                               help: s.allowBattery
                                   ? String(localized: "Sessions end at \(s.batteryReserve)% battery.")
                                   : String(localized: "Sessions need the power adapter and end when it's unplugged.")))
        }
        if s.hasLid {
            items.append(.init(id: "quick.darken", title: String(localized: "Darken Screen When Lid Closes"), action: .toggleDarken,
                               checked: s.darkenOnLidClose))
        }
        if s.brightnessPending {
            items.append(.init(id: "quick.brightness", title: String(localized: "Restore Screen Brightness"), action: .restoreBrightness))
        }
        return items
    }
}

// MARK: AppKit

/// Ticks while the menu is open. Scheduled in the common run loop modes, so it keeps firing
/// while AppKit tracks the menu (`.eventTracking`), where a default-mode timer would wait.
@MainActor
final class KeepAwakeMenuTicker {
    let interval: TimeInterval
    private var timer: Timer?
    var isRunning: Bool { timer != nil }

    init(interval: TimeInterval = 1) {
        self.interval = interval
    }

    func start(_ tick: @escaping @MainActor () -> Void) {
        stop()
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { tick() }
        }
        timer.tolerance = interval / 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}

/// Carries an action on an NSMenuItem.
final class KeepAwakeMenuActionBox: NSObject {
    let action: KeepAwakeMenuAction
    init(_ action: KeepAwakeMenuAction) { self.action = action }
}

/// Applies items to `menu` in place. An item keeps its NSMenuItem while its id stays, so an
/// update during tracking changes titles and checkmarks without replacing the item under the
/// pointer; only items that come or go are inserted or removed. Every row is a standard item, so
/// AppKit keeps the spacing, checkmark column, submenu arrows, keyboard navigation, VoiceOver and
/// light and dark appearance.
@MainActor
final class KeepAwakeMenuRenderer: NSObject {
    let menu: NSMenu
    var perform: (KeepAwakeMenuAction) -> Void = { _ in }
    /// An app's icon for While App Is Running (nil in tests).
    var appIcon: (Int32) -> NSImage? = { pid in
        guard let icon = NSRunningApplication(processIdentifier: pid)?.icon?.copy() as? NSImage else { return nil }
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    init(menu: NSMenu = NSMenu()) {
        self.menu = menu
        menu.autoenablesItems = false
        super.init()
    }

    func render(_ items: [KeepAwakeMenuItem]) {
        apply(items, to: menu)
    }

    /// The menu item for `id`, anywhere in the menu.
    func item(_ id: String, in menu: NSMenu? = nil) -> NSMenuItem? {
        for item in (menu ?? self.menu).items {
            if item.identifier?.rawValue == id { return item }
            if let sub = item.submenu, let found = self.item(id, in: sub) { return found }
        }
        return nil
    }

    private func apply(_ items: [KeepAwakeMenuItem], to menu: NSMenu) {
        // What goes away goes first, so what stays never moves under the pointer.
        let wanted = Set(items.map(\.id))
        for item in menu.items.reversed() where !wanted.contains(item.identifier?.rawValue ?? "") {
            menu.removeItem(item)
        }
        var existing: [String: NSMenuItem] = [:]
        for item in menu.items { if let id = item.identifier?.rawValue { existing[id] = item } }
        for (index, spec) in items.enumerated() {
            let menuItem: NSMenuItem
            if let old = existing[spec.id], matches(old, spec) {
                menuItem = old
            } else {
                if let old = existing[spec.id] { menu.removeItem(old) }
                menuItem = make(spec)
            }
            configure(menuItem, spec)
            if index < menu.items.count, menu.items[index] === menuItem { continue }
            if menuItem.menu === menu { menu.removeItem(menuItem) }
            menu.insertItem(menuItem, at: min(index, menu.items.count))
        }
        while menu.items.count > items.count { menu.removeItem(at: menu.items.count - 1) }
    }

    /// Separators and the summary are their own kinds of item: a change of kind replaces it.
    private func matches(_ item: NSMenuItem, _ spec: KeepAwakeMenuItem) -> Bool {
        switch spec.kind {
        case .separator: item.isSeparatorItem
        case .summary: !item.isSeparatorItem && item.view == nil && !item.isSectionHeader
        case .header: !item.isSeparatorItem && item.view == nil && item.isSectionHeader
        default: !item.isSeparatorItem && item.view == nil && !item.isSectionHeader
        }
    }

    private func make(_ spec: KeepAwakeMenuItem) -> NSMenuItem {
        let item: NSMenuItem
        switch spec.kind {
        case .separator: item = .separator()
        case .header: item = .sectionHeader(title: spec.title)
        case .summary:
            item = NSMenuItem()
        default: item = NSMenuItem()
        }
        item.identifier = NSUserInterfaceItemIdentifier(spec.id)
        return item
    }

    private func configure(_ item: NSMenuItem, _ spec: KeepAwakeMenuItem) {
        switch spec.kind {
        case .separator:
            return
        case .header:
            if item.title != spec.title { item.title = spec.title }
            return
        case .summary(let detail):
            // A native status row, as in the Battery and Wi-Fi menus: lined up with the other
            // titles, read by VoiceOver, skipped by the arrow keys, its second line smaller.
            let text = Self.summaryTitle(spec.title, detail: detail)
            if item.attributedTitle != text { item.attributedTitle = text }
            item.isEnabled = false
            return
        case .submenu(let children):
            if item.title != spec.title { item.title = spec.title }
            let sub = item.submenu ?? {
                let m = NSMenu(title: spec.title)
                m.autoenablesItems = false
                item.submenu = m
                return m
            }()
            apply(children, to: sub)
            item.isEnabled = spec.enabled
            item.target = nil
            item.action = nil
        case .action, .info, .warning:
            if item.title != spec.title { item.title = spec.title }
            item.submenu = nil
            item.isEnabled = spec.kind == .action && spec.enabled
            if let action = spec.action, spec.kind == .action {
                item.target = self
                item.action = #selector(invoke(_:))
                item.representedObject = KeepAwakeMenuActionBox(action)
            } else {
                item.target = nil
                item.action = nil
                item.representedObject = nil
            }
        }
        item.state = spec.checked ? .on : .off
        item.keyEquivalent = spec.keyEquivalent
        item.keyEquivalentModifierMask = spec.keyEquivalent.isEmpty ? [] : .command
        item.toolTip = spec.help
        if spec.kind == .warning {
            item.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: String(localized: "Warning"))?
                .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
        } else if let pid = spec.appProcessID {
            item.image = appIcon(pid)
        } else {
            item.image = nil
        }
    }

    static func summaryTitle(_ title: String, detail: String?) -> NSAttributedString {
        let text = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        if let detail {
            text.append(NSAttributedString(string: "\n" + detail,
                                           attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize)]))
        }
        return text
    }

    @objc private func invoke(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? KeepAwakeMenuActionBox else { return }
        perform(box.action)
    }
}
