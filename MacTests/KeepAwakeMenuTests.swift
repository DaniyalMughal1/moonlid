import AppKit
import SkydiveCore
import XCTest

/// The menu bar's keep-awake menu: what it shows for each state (`KeepAwakeMenuModel`), how the
/// open menu updates in place (`KeepAwakeMenuRenderer`), its ticker while AppKit tracks the menu,
/// and the app and download watches that end condition sessions.
@MainActor
final class KeepAwakeMenuTests: XCTestCase {
    private let clock: KeepAwakeClock = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return KeepAwakeClock(locale: Locale(identifier: "en_US"), calendar: calendar)
    }()

    private func at(_ hour: Int, _ minute: Int, _ second: Int = 0, day: Int = 17) -> Date {
        clock.calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second))!
    }

    private var now: Date { at(19, 36) }

    private func items(_ s: KeepAwakeMenuState, at date: Date? = nil) -> [KeepAwakeMenuItem] {
        KeepAwakeMenuModel.items(s, now: date ?? now, clock: clock)
    }

    private func find(_ id: String, in items: [KeepAwakeMenuItem]) -> KeepAwakeMenuItem? {
        for item in items {
            if item.id == id { return item }
            if case .submenu(let children) = item.kind, let found = find(id, in: children) { return found }
        }
        return nil
    }

    private func all(_ items: [KeepAwakeMenuItem]) -> [KeepAwakeMenuItem] {
        items.flatMap { item -> [KeepAwakeMenuItem] in
            if case .submenu(let children) = item.kind { return [item] + all(children) }
            return [item]
        }
    }

    /// Times use a narrow no-break space before AM/PM on current macOS.
    private func plain(_ s: String?) -> String? { s?.replacingOccurrences(of: "\u{202F}", with: " ") }

    private func summary(_ items: [KeepAwakeMenuItem]) -> (title: String?, detail: String?) {
        guard let item = find("session.summary", in: items), case .summary(let detail) = item.kind else { return (nil, nil) }
        return (plain(item.title), plain(detail))
    }

    private let safari = RunningAppInstance(name: "Safari", bundleID: "com.apple.Safari", processID: 4242, launchDate: nil)

    // MARK: Model

    func testIdleShowsOneQuietLineThenStartNewSession() {
        let list = items(KeepAwakeMenuState())
        XCTAssertEqual(summary(list).title, "No active keep-awake session")
        XCTAssertNil(summary(list).detail)
        let visible = list.filter { $0.kind != .separator }.map(\.id)
        XCTAssertEqual(Array(visible.prefix(3)), ["session.header", "session.summary", "start"], "straight to Start New Session")
        XCTAssertNil(find("end", in: list), "nothing to end")
        XCTAssertNil(find("options.displaySleep", in: list), "no session options while idle")
        let titles = all(list).map(\.title)
        for gone in ["No active display", "Idle", "Off", "Normal sleep"] {
            XCTAssertFalse(titles.contains(gone), "\(gone) is gone from the menu")
        }
    }

    func testAnIndefiniteSessionShowsSinceAndItsTrigger() {
        var s = KeepAwakeMenuState()
        s.availability = .untilStopped(since: at(19, 30))
        s.trigger = .mac
        let list = items(s)
        XCTAssertEqual(summary(list).title, "Indefinite · Since 7:30 PM")
        XCTAssertEqual(summary(list).detail, "Started on Mac")
        XCTAssertEqual(find("start.indefinitely", in: list)?.checked, true)
        XCTAssertEqual(find("options.displaySleep", in: list)?.checked, true, "Allow Display Sleep is on by default")
        let ids = list.map(\.id)
        let end = try! XCTUnwrap(ids.firstIndex(of: "end"))
        XCTAssertLessThan(ids.firstIndex(of: "options.displaySleep")!, end, "options sit right under the summary")
        XCTAssertLessThan(end, ids.firstIndex(of: "start")!, "End comes before Start New Session")
        XCTAssertNotNil(find("start.replaces", in: list), "starting another replaces it")
        // No trigger known: no second line.
        s.trigger = nil
        XCTAssertNil(summary(items(s)).detail)
    }

    func testATimedSessionCountsDownAndNamesTomorrow() {
        var s = KeepAwakeMenuState()
        s.availability = .timed(since: at(19, 30), deadline: at(20, 0))
        XCTAssertEqual(summary(items(s)).title, "24 min left · Ends at 8:00 PM")
        XCTAssertEqual(summary(items(s, at: at(19, 59, 30))).title, "30 sec left · Ends at 8:00 PM")
        XCTAssertEqual(summary(items(s, at: at(19, 35, 1))).title, "25 min left · Ends at 8:00 PM", "rounds up, never short")
        s.availability = .timed(since: at(23, 0), deadline: at(0, 30, day: 18))
        XCTAssertEqual(summary(items(s, at: at(23, 0))).title, "1 hr, 30 min left · Ends tomorrow at 12:30 AM")
        XCTAssertEqual(find("start.indefinitely", in: items(s))?.checked, false)
    }

    func testConditionSessionsShowTheActualCondition() {
        var s = KeepAwakeMenuState()
        s.availability = .untilStopped(since: at(19, 30))
        s.condition = .appRunning(safari)
        s.runningApps = [.init(instance: safari)]
        var list = items(s)
        XCTAssertEqual(summary(list).title, "While Safari Is Running · Since 7:30 PM")
        XCTAssertEqual(find("start.app.4242", in: list)?.checked, true)
        XCTAssertEqual(find("start.app.4242", in: list)?.action, .whileApp(safari))
        XCTAssertEqual(find("start.indefinitely", in: list)?.checked, false)

        let watch = DownloadWatch(partialPath: "/tmp/x.zip.crdownload", finishedName: "x.zip", source: .chromium)
        s.condition = .fileDownloading(watch)
        list = items(s)
        XCTAssertEqual(summary(list).title, "While a Download Finishes · Since 7:30 PM")
        XCTAssertEqual(find("start.download", in: list)?.checked, true)
        XCTAssertFalse(all(list).contains { $0.title.contains("x.zip") }, "the summary names no file")
    }

    func testStartChoicesMatchSettingsPresets() {
        let list = items(KeepAwakeMenuState())
        let minutes = find("start.minutes", in: list)
        let hours = find("start.hours", in: list)
        guard case .submenu(let m)? = minutes?.kind, case .submenu(let h)? = hours?.kind else {
            return XCTFail("Minutes and Hours are submenus")
        }
        XCTAssertEqual(m.map(\.title), ["5 minutes", "10 minutes", "15 minutes", "30 minutes", "45 minutes"])
        XCTAssertEqual(h.map(\.title), ["1 hour", "2 hours", "4 hours", "8 hours", "12 hours"])
        var choices: [DurationChoice] = [.untilStopped]
        for item in m + h { if case .start(let c)? = item.action { choices.append(c) } }
        XCTAssertEqual(choices, DurationChoice.presets, "the same presets as Settings")
        XCTAssertEqual(find("start.indefinitely", in: list)?.action, .start(.untilStopped))
        XCTAssertEqual(find("start.other", in: list)?.action, .otherTime)
        XCTAssertEqual(find("start.download", in: list)?.action, .whileDownloading)
        XCTAssertEqual(find("start.app.none", in: list)?.enabled, false, "no apps: said so, not an empty submenu")
    }

    func testDisplaySleepOptionShowsTheRealState() {
        var s = KeepAwakeMenuState()
        s.availability = .untilStopped(since: at(19, 30))
        s.allowDisplaySleep = false
        var list = items(s)
        XCTAssertEqual(find("options.displaySleep", in: list)?.checked, false)
        XCTAssertEqual(find("options.displaySleep", in: list)?.action, .toggleDisplaySleep)
        XCTAssertNil(find("options.displayRefused", in: list))
        s.displayHoldRefused = true
        list = items(s)
        XCTAssertEqual(find("options.displayRefused", in: list)?.kind, .warning, "a refusal isn't shown as on")
    }

    func testLidOptionShowsTheRealSettingAndWarnsWhileSleepIsOff() {
        var s = KeepAwakeMenuState()
        s.availability = .untilStopped(since: at(19, 30))
        s.hasLid = true
        s.lidSleep = .allowed
        var list = items(s)
        XCTAssertEqual(find("options.lidSleep", in: list)?.checked, true)
        XCTAssertNil(find("warn.sleepOff", in: list))

        s.lidSleep = .preventedByMoonlid
        list = items(s)
        XCTAssertEqual(find("options.lidSleep", in: list)?.checked, false)
        XCTAssertEqual(find("warn.sleepOff", in: list)?.kind, .warning)
        XCTAssertEqual(find("warn.sleepOff.restore", in: list)?.action, .turnSleepBackOn)

        s.lidSleep = .preventedElsewhere
        list = items(s)
        XCTAssertEqual(find("warn.sleepOff", in: list)?.title, "Sleep is off for the whole Mac (not by Moonlid)")

        s.lidSleep = .unknown
        list = items(s)
        XCTAssertEqual(find("options.lidSleep", in: list)?.enabled, false, "unreadable: no checkbox to fake")
        XCTAssertNil(find("options.lidSleep", in: list)?.action)
        XCTAssertNotNil(find("options.lidSleep", in: list)?.help)

        s.lidSleep = .waitingForApproval
        XCTAssertEqual(find("options.lidSleep", in: items(s))?.enabled, false)

        // A Mac without a lid: no option, but sleep being off still shows, with its way back.
        s.hasLid = false
        s.lidSleep = .preventedByMoonlid
        list = items(s)
        XCTAssertNil(find("options.lidSleep", in: list))
        XCTAssertNotNil(find("warn.sleepOff.restore", in: list))
        // And after the session ends: the warning stays.
        s.availability = .off
        XCTAssertNotNil(find("warn.sleepOff", in: items(s)), "never hidden while idle")
    }

    func testPendingRestorationStaysVisibleWithItsActions() {
        var s = KeepAwakeMenuState()
        s.availability = .restorationPending([.brightnessAwaitingLidOpen, .defaultInputNotRestored("busy"), .holdNotReleased])
        let list = items(s)
        XCTAssertEqual(summary(list).title, "No active keep-awake session")
        XCTAssertNil(find("end", in: list))
        XCTAssertEqual(find("warn.pending.0", in: list)?.title, "Screen brightness restores when the lid opens")
        XCTAssertEqual(find("warn.pending.0.action", in: list)?.action, .restore(.brightnessAwaitingLidOpen))
        XCTAssertEqual(find("warn.pending.1.action", in: list)?.action, .restore(.defaultInputNotRestored("busy")))
        XCTAssertEqual(find("warn.pending.2.action", in: list)?.title, "Check Again")
    }

    func testSafetyStopsAndRefusalsAreShown() {
        var s = KeepAwakeMenuState()
        s.lastEnd = .safety(.criticalHeat)
        var list = items(s)
        XCTAssertEqual(find("warn.safety", in: list)?.title, "Stopped: the Mac reached critical heat")
        s.lastEnd = .manual
        list = items(s)
        XCTAssertNil(find("warn.safety", in: list), "an ordinary end isn't a warning")
        s.problem = "macOS refused the keep-awake hold."
        XCTAssertEqual(find("warn.problem", in: items(s))?.kind, .warning)
        s.problem = nil
        s.microphoneWarnings = [.init(id: "macInput", text: "Mac input: Moonlid Microphone",
                                      actions: [("Restore Mac Microphone Now", .microphone("restore"))])]
        list = items(s)
        XCTAssertEqual(find("warn.macInput", in: list)?.kind, .warning)
        XCTAssertEqual(find("warn.macInput.0", in: list)?.action, .microphone("restore"))
    }

    func testDevicesKeepTheirActionsAndAPhoneDisconnectLeavesTheSessionAlone() {
        var s = KeepAwakeMenuState()
        s.availability = .untilStopped(since: at(19, 30))
        s.devices = [.init(id: "d1", name: "iPhone", status: "Streaming over USB", videoOn: true, inputOn: true,
                           canPauseOrResume: true, isPaused: false)]
        var list = items(s)
        XCTAssertEqual(find("device.d1", in: list)?.title, "iPhone — Streaming over USB")
        XCTAssertEqual(find("device.d1.pause", in: list)?.title, "Pause")
        XCTAssertEqual(find("device.d1.reconnect", in: list)?.action, .reconnect(deviceID: "d1"))
        XCTAssertEqual(find("device.d1.disconnect", in: list)?.action, .disconnect(deviceID: "d1"))
        XCTAssertEqual(find("device.d1.video", in: list)?.title, "Video: On")
        let before = summary(list)

        s.devices = []
        list = items(s)
        XCTAssertEqual(find("devices.none", in: list)?.title, "No devices connected")
        XCTAssertEqual(summary(list).title, before.title, "the session doesn't depend on a phone")
        XCTAssertNotNil(find("end", in: list))
    }

    func testQuickSettingsAndAppItemsComeLast() {
        var s = KeepAwakeMenuState()
        s.receiverModeEnabled = true
        s.receiverStatus = "Waiting for a Mac"
        s.hasBattery = true
        s.allowBattery = false
        s.hasLid = true
        s.brightnessPending = true
        let list = items(s)
        XCTAssertEqual(find("quick.receiver", in: list)?.checked, true)
        XCTAssertEqual(find("quick.receiver", in: list)?.title, "Use This Mac as a Display")
        XCTAssertEqual(find("quick.receiver.status", in: list)?.kind, .info)
        XCTAssertEqual(find("quick.battery", in: list)?.checked, false)
        XCTAssertEqual(find("quick.darken", in: list)?.checked, true)
        XCTAssertEqual(find("quick.brightness", in: list)?.action, .restoreBrightness)
        s.availability = .restorationPending([.sleepStillDisabled, .brightnessAwaitingLidOpen])
        s.lidSleep = .preventedElsewhere
        s.devices = [.init(id: "a", name: "A", status: "", videoOn: false, inputOn: false, canPauseOrResume: false, isPaused: false),
                     .init(id: "b", name: "B", status: "", videoOn: false, inputOn: false, canPauseOrResume: false, isPaused: false)]
        let ids = all(items(s)).map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "every item has its own id")
        let tail = list.filter { $0.kind != .separator }.suffix(4)
        XCTAssertEqual(tail.map(\.title), ["Settings…", "About Moonlid", "Moonlid Help", "Quit Moonlid"])
        XCTAssertEqual(tail.first?.keyEquivalent, ",")
        XCTAssertEqual(tail.last?.keyEquivalent, "q")
    }

    // MARK: Renderer

    private func render(_ renderer: KeepAwakeMenuRenderer, _ s: KeepAwakeMenuState, at date: Date) {
        renderer.render(KeepAwakeMenuModel.items(s, now: date, clock: clock))
    }

    func testTheOpenMenuUpdatesInPlace() throws {
        let renderer = KeepAwakeMenuRenderer()
        renderer.appIcon = { _ in nil }
        var s = KeepAwakeMenuState()
        s.availability = .timed(since: at(19, 30), deadline: at(20, 0))
        render(renderer, s, at: at(19, 36))
        let summaryItem = try XCTUnwrap(renderer.item("session.summary"))
        let end = try XCTUnwrap(renderer.item("end"))
        let start = try XCTUnwrap(renderer.item("start"))
        let fiveMinutes = try XCTUnwrap(renderer.item("start.minutes.5"))
        let count = renderer.menu.items.count

        render(renderer, s, at: at(19, 37))
        XCTAssertTrue(renderer.item("session.summary") === summaryItem, "same item under the pointer")
        XCTAssertTrue(renderer.item("end") === end)
        XCTAssertTrue(renderer.item("start") === start)
        XCTAssertTrue(renderer.item("start.minutes.5") === fiveMinutes, "an open submenu keeps its items")
        XCTAssertEqual(renderer.menu.items.count, count)
        XCTAssertEqual(plain(summaryItem.title), "23 min left · Ends at 8:00 PM")

        // The session ends while open: End and the options go, everything else stays put.
        s.availability = .off
        s.lastEnd = .expired
        render(renderer, s, at: at(20, 0))
        XCTAssertNil(renderer.item("end"))
        XCTAssertNil(renderer.item("options.displaySleep"))
        XCTAssertTrue(renderer.item("start") === start)
        XCTAssertTrue(renderer.item("session.summary") === summaryItem)
        XCTAssertEqual(summaryItem.title, "No active keep-awake session")
        XCTAssertEqual(renderer.menu.items.map { $0.identifier?.rawValue ?? "" },
                       KeepAwakeMenuModel.items(s, now: at(20, 0), clock: clock).map(\.id), "in the model's order")
    }

    func testMenuItemsAreNative() throws {
        let renderer = KeepAwakeMenuRenderer()
        renderer.appIcon = { _ in nil }
        var chosen: [KeepAwakeMenuAction] = []
        renderer.perform = { chosen.append($0) }
        var s = KeepAwakeMenuState()
        s.availability = .untilStopped(since: at(19, 30))
        s.trigger = .mac
        s.lidSleep = .preventedByMoonlid
        s.hasLid = true
        render(renderer, s, at: now)

        XCTAssertTrue(try XCTUnwrap(renderer.item("session.header")).isSectionHeader)
        XCTAssertEqual(renderer.item("session.summary")?.isEnabled, false, "keyboard navigation skips the summary")
        XCTAssertEqual(renderer.item("options.displaySleep")?.state, .on, "a native checkmark")
        XCTAssertEqual(renderer.item("options.lidSleep")?.state, .off)
        XCTAssertEqual(renderer.item("warn.sleepOff")?.isEnabled, false)
        XCTAssertNotNil(renderer.item("warn.sleepOff")?.image, "marked as a warning")
        XCTAssertNotNil(renderer.item("start")?.submenu, "a hover submenu with AppKit's own arrow")
        XCTAssertNotNil(renderer.item("start.minutes")?.submenu)
        XCTAssertEqual(renderer.item("settings")?.keyEquivalent, ",")
        XCTAssertEqual(renderer.item("settings")?.keyEquivalentModifierMask, .command)
        XCTAssertEqual(renderer.item("quit")?.keyEquivalent, "q")
        XCTAssertNotNil(renderer.item("options.displaySleep")?.toolTip, "explained")
        let summaryItem = try XCTUnwrap(renderer.item("session.summary"))
        XCTAssertNil(summaryItem.view, "a standard item, lined up with the rest")
        XCTAssertEqual(plain(summaryItem.title), "Indefinite · Since 7:30 PM\nStarted on Mac", "VoiceOver reads both lines")

        let end = try XCTUnwrap(renderer.item("end"))
        renderer.menu.performActionForItem(at: renderer.menu.index(of: end))
        let minutes = try XCTUnwrap(renderer.item("start.minutes")?.submenu)
        let fifteen = try XCTUnwrap(renderer.item("start.minutes.15"))
        minutes.performActionForItem(at: minutes.index(of: fifteen))
        XCTAssertEqual(chosen, [.endSession, .start(.minutes(15))])
    }

    // MARK: While the menu is open

    func testTheTickerKeepsFiringWhileAMenuTracks() {
        let ticker = KeepAwakeMenuTicker(interval: 0.05)
        var ticks = 0
        ticker.start { ticks += 1 }
        // AppKit runs this mode while a menu is open; a default-mode timer would not fire.
        wait(.eventTracking) { ticks >= 2 }
        XCTAssertGreaterThanOrEqual(ticks, 2)
        ticker.stop()
        let stopped = ticks
        spin(0.2, mode: .eventTracking)
        XCTAssertEqual(ticks, stopped, "stops when the menu closes")
    }

    func testATimedSessionEndsWhileTheMenuIsOpen() throws {
        var clockNow = at(19, 36)
        let hold = FakeHold()
        let controller = AvailabilityController(hold: hold, scheduler: SilentScheduler(), store: MemoryStore(),
                                                now: { clockNow }, bootSessionID: { "boot" })
        let power = PowerSnapshot(onExternalPower: true, hasBattery: true, batteryPercent: 80, thermal: .nominal)
        try controller.start(.minutes(5), power: power, policy: PowerPolicy())
        let renderer = KeepAwakeMenuRenderer()
        func state() -> KeepAwakeMenuState {
            var s = KeepAwakeMenuState()
            s.availability = controller.state
            s.lastEnd = controller.lastEnd
            return s
        }
        render(renderer, state(), at: clockNow)
        let summaryItem = try XCTUnwrap(renderer.item("session.summary"))
        XCTAssertEqual(plain(summaryItem.title), "5 min left · Ends at 7:41 PM")

        // The deadline passes while the menu is open and the wall-clock timer hasn't fired.
        clockNow = at(19, 41, 1)
        let ticker = KeepAwakeMenuTicker(interval: 0.05)
        ticker.start {
            controller.checkDeadline()
            self.render(renderer, state(), at: clockNow)
        }
        wait(.eventTracking) { controller.state == .off }
        ticker.stop()
        XCTAssertEqual(controller.state, .off)
        XCTAssertEqual(controller.lastEnd, .expired)
        XCTAssertFalse(hold.isHeld, "the hold is released")
        XCTAssertEqual(summaryItem.title, "No active keep-awake session")
        XCTAssertNil(renderer.item("end"))
    }

    // MARK: Download watches

    private var folder: URL!

    override func setUpWithError() throws {
        // As in the app: NSApplication adds the menu's event-tracking mode to the common modes
        // and delivers menu item actions.
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("KeepAwakeMenuTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func partial(_ name: String, bytes: Int = 64) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(repeating: 1, count: bytes).write(to: url)
        return url
    }

    private func watcher(for url: URL, stallLimit: TimeInterval = 600, now: @escaping () -> Date = Date.init,
                         outcomes: @escaping (DownloadOutcome) -> Void) throws -> DownloadFileWatcher {
        var watch = try DownloadWatch.make(for: url).get()
        watch.stallLimit = stallLimit
        return try DownloadFileWatcher(watch, now: now, onOutcome: outcomes)
    }

    /// Runs the main run loop for the whole of `seconds`: for checks that nothing happens.
    /// (`run(mode:before:)` returns after any one source, so a single call can end early.)
    private func spin(_ seconds: TimeInterval = 0.3, mode: RunLoop.Mode = .default) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(mode: mode, before: deadline) }
    }

    /// Runs the main run loop until `done` holds (a file event, a timer), or 5 s pass.
    private func wait(_ mode: RunLoop.Mode = .default, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !done(), Date() < deadline {
            RunLoop.main.run(mode: mode, before: Date().addingTimeInterval(0.05))
        }
    }

    func testADownloadRenamedToItsFinalNameFinished() throws {
        let url = try partial("report.pdf.crdownload")
        var outcomes: [DownloadOutcome] = []
        let w = try watcher(for: url) { outcomes.append($0) }
        try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent("report.pdf"))
        wait { !outcomes.isEmpty }
        XCTAssertEqual(outcomes, [.finished])
        XCTAssertEqual(outcomes.first?.endMessage, "Download finished")
        w.cancel()
    }

    func testARemovedDownloadIsCancelledNotFinished() throws {
        let url = try partial("movie.mp4.part")
        var outcomes: [DownloadOutcome] = []
        let w = try watcher(for: url) { outcomes.append($0) }
        try FileManager.default.removeItem(at: url)
        wait { !outcomes.isEmpty }
        XCTAssertEqual(outcomes, [.cancelledOrFailed], "a failed Chrome or Firefox download removes its partial file")
        w.cancel()
    }

    func testADownloadMovedToTheTrashIsCancelled() throws {
        let url = try partial("disk.dmg.crdownload")
        let trash = folder.appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        var outcomes: [DownloadOutcome] = []
        let w = try watcher(for: url) { outcomes.append($0) }
        try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent("disk.dmg"))
        wait { !outcomes.isEmpty }
        XCTAssertEqual(outcomes, [.cancelledOrFailed])
        w.cancel()
    }

    func testChromiumNamingAnUnconfirmedDownloadIsStillInProgress() throws {
        let url = try partial("Unconfirmed 81234.crdownload")
        var outcomes: [DownloadOutcome] = []
        let w = try watcher(for: url) { outcomes.append($0) }
        let renamed = folder.appendingPathComponent("archive.zip.crdownload")
        try FileManager.default.moveItem(at: url, to: renamed)
        spin()
        XCTAssertEqual(outcomes, [], "still partial")
        try FileManager.default.moveItem(at: renamed, to: folder.appendingPathComponent("archive.zip"))
        wait { !outcomes.isEmpty }
        XCTAssertEqual(outcomes, [.finished])
        w.cancel()
    }

    func testADownloadWithoutProgressEndsAsStalledNotFinished() throws {
        let url = try partial("big.iso.crdownload")
        var fake = Date()
        var outcomes: [DownloadOutcome] = []
        let w = try watcher(for: url, stallLimit: 60, now: { fake }) { outcomes.append($0) }
        fake += 50
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 2, count: 128))
        try handle.close()
        w.check()  // sees the growth at +50 s (its file event may come later)
        fake += 50
        w.check()
        XCTAssertEqual(outcomes, [], "it grew 50 s ago")
        fake += 11
        w.check()
        XCTAssertEqual(outcomes, [.stalled(60)])
        XCTAssertEqual(outcomes.first?.endMessage, "Download made no progress for 1 min")
        w.cancel()
    }

    func testASafariDownloadFinishesWhenItsDataLeavesThePackage() throws {
        let package = folder.appendingPathComponent("photos.zip.download")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: package.appendingPathComponent("Info.plist"))
        let data = package.appendingPathComponent("photos.zip")
        try Data(repeating: 3, count: 4096).write(to: data)
        var outcomes: [DownloadOutcome] = []
        let w = try watcher(for: package) { outcomes.append($0) }
        try FileManager.default.moveItem(at: data, to: folder.appendingPathComponent("photos.zip"))
        wait { !outcomes.isEmpty }
        XCTAssertEqual(outcomes, [.finished])
        w.cancel()

        // Cancelled in Safari: the package goes away with its data.
        let second = folder.appendingPathComponent("notes.txt.download")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try Data(repeating: 4, count: 512).write(to: second.appendingPathComponent("notes.txt"))
        var later: [DownloadOutcome] = []
        let w2 = try watcher(for: second) { later.append($0) }
        try FileManager.default.removeItem(at: second)
        wait { !later.isEmpty }
        XCTAssertEqual(later, [.cancelledOrFailed])
        w2.cancel()
    }

    func testDownloadsThatCantBeFollowedAreRefused() throws {
        let finished = try partial("done.zip")
        XCTAssertEqual(DownloadWatch.make(for: finished), .failure(.notInProgress))
        let missing = DownloadWatch(partialPath: folder.appendingPathComponent("gone.crdownload").path, finishedName: nil,
                                    source: .chromium)
        XCTAssertEqual(DownloadFileWatcher.refusal(for: missing), .unreadable)
        let live = try partial("ok.zip.crdownload")
        XCTAssertNil(DownloadFileWatcher.refusal(for: try DownloadWatch.make(for: live).get()))
        XCTAssertThrowsError(try DownloadFileWatcher(missing) { _ in })
        XCTAssertTrue((DownloadWatchRefusal.notInProgress.errorDescription ?? "").contains("timed session"),
                      "offers a timed session instead")
    }

    // MARK: Condition watches

    /// A real running app (Finder), whose quit is posted in this process only: nothing quits.
    private func finder() throws -> NSRunningApplication {
        try XCTUnwrap(NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" })
    }

    func testAnAppQuittingEndsOnlyTheSessionThatArmedIt() throws {
        let me = try finder()
        let instance = RunningApps.instance(of: me)
        XCTAssertTrue(RunningApps.isRunning(instance))
        XCTAssertTrue(RunningApps.userApps().contains { $0.processIdentifier == me.processIdentifier }, "listed")
        let watcher = KeepAwakeConditionWatcher()
        var ended: [(UInt64, String)] = []
        watcher.onEnded = { ended.append(($0, $1)) }

        try watcher.arm(.appRunning(instance), generation: 1)
        XCTAssertTrue(ended.isEmpty, "still running")
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didTerminateApplicationNotification, object: NSWorkspace.shared,
                                                   userInfo: [NSWorkspace.applicationUserInfoKey: me])
        XCTAssertEqual(ended.map { $0.0 }, [1])
        XCTAssertEqual(ended.first?.1, "\(instance.name) quit")

        // Replaced by a download session: the app's quit no longer ends anything.
        ended.removeAll()
        try watcher.arm(.appRunning(instance), generation: 2)
        let file = try partial("data.bin.crdownload")
        try watcher.arm(.fileDownloading(try DownloadWatch.make(for: file).get()), generation: 3)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didTerminateApplicationNotification, object: NSWorkspace.shared,
                                                   userInfo: [NSWorkspace.applicationUserInfoKey: me])
        XCTAssertTrue(ended.isEmpty, "the stale watch is gone")
        try FileManager.default.removeItem(at: file)
        wait { !ended.isEmpty }
        XCTAssertEqual(ended.map { $0.0 }, [3])
        XCTAssertEqual(ended.first?.1, "Download was cancelled or failed")
        watcher.cancel()
    }

    func testAnAppThatAlreadyQuitEndsAtOnceAndAReusedProcessIDIsNotTheSameApp() throws {
        let gone = RunningAppInstance(name: "Gone", bundleID: "com.example.gone", processID: 999_999, launchDate: nil)
        XCTAssertFalse(RunningApps.isRunning(gone))
        let watcher = KeepAwakeConditionWatcher()
        var ended: [String] = []
        watcher.onEnded = { ended.append($1) }
        try watcher.arm(.appRunning(gone), generation: 7)
        XCTAssertEqual(ended, ["Gone quit"])

        var impostor = RunningApps.instance(of: try finder())
        impostor.launchDate = Date(timeIntervalSince1970: 0)
        XCTAssertFalse(RunningApps.isRunning(impostor), "same process ID, different launch")
    }
}

// MARK: Fakes

@MainActor
private final class FakeHold: AvailabilityHold {
    private(set) var isHeld = false
    func acquire() -> Bool {
        isHeld = true
        return true
    }
    func release() { isHeld = false }
}

/// A wall-clock timer that never fires: the menu's ticker has to catch the deadline.
@MainActor
private final class SilentScheduler: AvailabilityTimerScheduling {
    final class Token: AvailabilityTimerToken { func cancel() {} }
    func schedule(at deadline: Date, _ fire: @escaping @MainActor () -> Void) -> any AvailabilityTimerToken { Token() }
}

@MainActor
private final class MemoryStore: AvailabilityRecordStoring {
    var record: AvailabilityRecord?
    func load() -> Result<AvailabilityRecord?, any Error> { .success(record) }
    func save(_ record: AvailabilityRecord?) throws { self.record = record }
}
