import Foundation
import Testing
@testable import SkydiveCore

/// The menu bar's keep-awake sessions on top of `AvailabilityController`: one hold however a
/// session is started or replaced, conditions owned by a generation, a separate display assertion
/// scoped to Allow Display Sleep, and records that survive a restart and older builds.
@MainActor
struct KeepAwakeSessionTests {
    let clock = FakeClock()
    let hold = FakeHold()
    let display = FakeHold()
    let scheduler = FakeScheduler()
    let store = MemoryRecordStore()

    func make(boot: String = "boot-A") -> AvailabilityController {
        let clock = self.clock
        return AvailabilityController(hold: hold, displayHold: display, scheduler: scheduler, store: store,
                                      now: { clock.now }, bootSessionID: { boot })
    }

    let xcode = RunningAppInstance(name: "Xcode", bundleID: "com.apple.dt.Xcode", processID: 4242,
                                   launchDate: Date(timeIntervalSince1970: 1_799_990_000))

    // MARK: Presets

    @Test func menuAndSettingsShareOnePresetList() {
        #expect(DurationChoice.minutePresets == [5, 10, 15, 30, 45])
        #expect(DurationChoice.hourPresets == [1, 2, 4, 8, 12])
        #expect(DurationChoice.presets == [.untilStopped, .minutes(5), .minutes(10), .minutes(15), .minutes(30), .minutes(45),
                                           .minutes(60), .minutes(120), .minutes(240), .minutes(480), .minutes(720)])
        #expect(DurationChoice.minutes(60).label == "1 h")
        #expect(DurationChoice.minutes(720).label == "12 h")
        #expect(DurationChoice.minutes(45).label == "45 min")
        #expect(!DurationChoice.minutes(90).isPreset, "an earlier custom choice stays custom")
    }

    // MARK: Replacement

    @Test func startingAnotherDurationReplacesItWithoutStackingHolds() throws {
        let c = make()
        try c.start(.minutes(15), trigger: .mac, power: acPower, policy: .init())
        let first = scheduler.armed[0]
        let since = c.state.since
        clock.advance(5 * 60)
        try c.replace(with: .minutes(45), condition: nil)
        #expect(hold.acquires == 1 && hold.releases == 0, "one hold, never released in between")
        #expect(first.token.cancelled)
        #expect(c.state == .timed(since: since!, deadline: clock.now.addingTimeInterval(45 * 60)), "counts from the replacement")
        first.fire()
        #expect(c.state.isActive, "the replaced timer can't end it")
        try c.replace(with: .untilStopped, condition: nil)
        #expect(scheduler.live.isEmpty)
        #expect(c.state == .untilStopped(since: since!))
        #expect(c.trigger == .mac, "still the same session")
    }

    @Test func aTimedSessionStillExpiresAfterReplacement() throws {
        let c = make()
        try c.start(.untilStopped, power: acPower, policy: .init())
        try c.replace(with: .minutes(5), condition: nil)
        clock.advance(5 * 60)
        scheduler.live[0].fire()
        #expect(c.state == .off)
        #expect(c.lastEnd == .expired)
        #expect(hold.releases == 1)
    }

    // MARK: Conditions

    @Test func theAppsExitEndsItsSession() throws {
        let c = make()
        try c.start(.untilStopped, condition: .appRunning(xcode), trigger: .mac, power: acPower, policy: .init())
        #expect(c.condition == .appRunning(xcode))
        #expect(store.record?.condition == .appRunning(xcode))
        #expect(store.record?.mode == .untilStopped)
        #expect(c.conditionEnded(generation: c.generation, reason: "Xcode quit"))
        #expect(c.state == .off)
        #expect(c.lastEnd == .conditionEnded("Xcode quit"))
        #expect(c.condition == nil && c.trigger == nil)
        #expect(hold.releases == 1)
    }

    @Test func aReplacedConditionsWatcherIsStale() throws {
        let c = make()
        try c.start(.untilStopped, condition: .appRunning(xcode), power: acPower, policy: .init())
        let watcherGeneration = c.generation
        try c.replace(with: .minutes(30), condition: nil)
        #expect(c.condition == nil)
        #expect(!c.conditionEnded(generation: watcherGeneration, reason: "Xcode quit"), "the old watcher can't end the new session")
        #expect(c.state.isActive)
        // A new condition gets the new generation.
        let download = try DownloadWatch.make(for: URL(fileURLWithPath: "/Users/x/Downloads/big.iso.crdownload")).get()
        try c.replace(with: .untilStopped, condition: .fileDownloading(download))
        #expect(!c.conditionEnded(generation: watcherGeneration, reason: "stale"))
        #expect(c.conditionEnded(generation: c.generation, reason: DownloadOutcome.cancelledOrFailed.endMessage))
        #expect(c.lastEnd == .conditionEnded("Download was cancelled or failed"))
    }

    @Test func endingByHandOrSafetyMakesTheWatcherStale() throws {
        let c = make()
        try c.start(.untilStopped, condition: .appRunning(xcode), power: acPower, policy: .init())
        let watcherGeneration = c.generation
        c.handle(.end(.unpluggedInACOnlyMode))
        #expect(c.lastEnd == .safety(.unpluggedInACOnlyMode))
        #expect(!c.conditionEnded(generation: watcherGeneration, reason: "Xcode quit"))
        #expect(c.lastEnd == .safety(.unpluggedInACOnlyMode), "the safety stop stays the reason")
    }

    @Test func aConditionNeverEndsASessionWithoutOne() throws {
        let c = make()
        try c.start(.minutes(30), power: acPower, policy: .init())
        #expect(!c.conditionEnded(generation: c.generation, reason: "nothing to end"))
        #expect(c.state.isActive)
    }

    @Test func thePhoneCanEndAConditionSessionButNotStartOne() throws {
        let c = make()
        #expect(c.endFromRemote(deviceAuthorized: true) == .failure(.notActive))
        try c.start(.untilStopped, condition: .appRunning(xcode), power: acPower, policy: .init())
        #expect(c.endFromRemote(deviceAuthorized: true) == .success(.off))
        #expect(c.lastEnd == .remoteRequest)
    }

    // MARK: Display sleep

    @Test func allowDisplaySleepIsTheDefaultAndTakesNoDisplayAssertion() throws {
        let c = make()
        try c.start(.untilStopped, power: acPower, policy: .init())
        #expect(c.allowDisplaySleep)
        #expect(display.acquires == 0)
        #expect(!c.displayHeldAwake)
    }

    @Test func uncheckingAllowDisplaySleepHoldsTheDisplayOnlyDuringTheSession() throws {
        let c = make()
        c.setAllowDisplaySleep(false)
        #expect(display.acquires == 0, "nothing held without a session")
        try c.start(.minutes(10), power: acPower, policy: .init())
        #expect(c.displayHeldAwake)
        c.setAllowDisplaySleep(true)
        #expect(!c.displayHeldAwake && display.releases == 1, "released on toggle")
        c.setAllowDisplaySleep(false)
        #expect(c.displayHeldAwake)
        try c.replace(with: .minutes(30), condition: nil)
        #expect(display.acquires == 2, "a replacement keeps the same display assertion")
        clock.advance(30 * 60)
        scheduler.live[0].fire()
        #expect(!c.displayHeldAwake, "released at expiry")
        #expect(display.releases == 2)
        #expect(hold.releases == 1)
    }

    @Test func theDisplayAssertionGoesWithEveryEnd() throws {
        for end in [AvailabilityEndReason.manual, .hostQuit, .safety(.criticalHeat), .remoteRequest, .conditionEnded("Xcode quit")] {
            let display = FakeHold(), hold = FakeHold()
            let clock = self.clock
            let c = AvailabilityController(hold: hold, displayHold: display, scheduler: FakeScheduler(), store: MemoryRecordStore(),
                                           now: { clock.now }, bootSessionID: { "boot-A" })
            c.setAllowDisplaySleep(false)
            try c.start(.untilStopped, condition: .appRunning(xcode), power: acPower, policy: .init())
            #expect(display.isHeld)
            switch end {
            case .remoteRequest: _ = c.endFromRemote(deviceAuthorized: true)
            case .safety(let stop): c.handle(.end(stop))
            case .conditionEnded(let why): c.conditionEnded(generation: c.generation, reason: why)
            default: c.end(end)
            }
            #expect(!display.isHeld, "\(end): display assertion released")
            #expect(!hold.isHeld, "\(end): idle hold released")
            #expect(c.state == .off)
        }
    }

    @Test func aRefusedDisplayAssertionIsReportedAndTheSessionGoesOn() throws {
        let c = make()
        display.refuse = true
        c.setAllowDisplaySleep(false)
        try c.start(.untilStopped, power: acPower, policy: .init())
        #expect(c.state.isActive, "the keep-awake hold doesn't depend on it")
        #expect(c.displayHoldRefused)
        #expect(!c.displayHeldAwake)
        c.setAllowDisplaySleep(true)
        #expect(!c.displayHoldRefused)
    }

    @Test func aDisplayAssertionThatWontReleaseIsPending() throws {
        let c = make()
        display.stickOnRelease = true
        c.setAllowDisplaySleep(false)
        try c.start(.untilStopped, power: acPower, policy: .init())
        c.end(.manual)
        #expect(c.state == .restorationPending([.holdNotReleased]))
    }

    // MARK: Restart

    @Test func aRestartResumesTheConditionTriggerAndDisplayChoice() throws {
        let first = make()
        try first.start(.untilStopped, condition: .appRunning(xcode), trigger: .mac, power: acPower, policy: .init())
        let restarted = make()
        restarted.setAllowDisplaySleep(false)
        restarted.recoverAtLaunch()
        #expect(restarted.state.isActive)
        #expect(restarted.resumedAfterRestart)
        #expect(restarted.condition == .appRunning(xcode), "for the owner to revalidate")
        #expect(restarted.trigger == .mac)
        #expect(restarted.displayHeldAwake)
        // Revalidated: the app quit while Moonlid was down.
        #expect(restarted.conditionEnded(generation: restarted.generation, reason: "Xcode quit"))
        #expect(!restarted.displayHeldAwake)
    }

    @Test func recordsFromOlderBuildsStillLoad() throws {
        let json = #"{"sessionID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","generation":3,"mode":"timed","since":0,"deadline":600,"bootSessionID":"boot-A"}"#
        let record = try JSONDecoder().decode(AvailabilityRecord.self, from: Data(json.utf8))
        #expect(record.condition == nil)
        #expect(record.trigger == nil)
        let preferences = try JSONDecoder().decode(AvailabilityPreferences.self, from: Data(#"{"lastChoice":{"untilStopped":{}},"power":{"allowBattery":false,"batteryReserve":30}}"#.utf8))
        #expect(preferences.allowDisplaySleep, "saved before the option existed: display sleep stays allowed")
        let round = try JSONDecoder().decode(AvailabilityPreferences.self,
                                             from: JSONEncoder().encode(AvailabilityPreferences(allowDisplaySleep: false)))
        #expect(!round.allowDisplaySleep)
    }

    @Test func olderPhonesAndMacsReadTheStatusEitherWay() throws {
        var status = PowerStatusMessage(mode: .untilStopped, since: Date(timeIntervalSince1970: 0), deadline: nil, pending: [],
                                        power: acPower, sleep: SleepStateReport(idleHoldActive: true, closedLid: .normalSleep, lidClosed: false),
                                        panel: "", keyboard: "", display: "", streaming: "", mic: "", lastEnd: nil,
                                        condition: SessionCondition.appRunning(xcode).phoneSummary)
        let time: (Date) -> String = { _ in "14:05" }
        #expect(status.headline(now: Date(), time: time) == "While Xcode is running · since 14:05")
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as! [String: Any]
        object.removeValue(forKey: "condition")
        status = try JSONDecoder().decode(PowerStatusMessage.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(status.headline(now: Date(), time: time) == "∞ · Available since 14:05", "from a Mac without conditions")
        let download = try DownloadWatch.make(for: URL(fileURLWithPath: "/tmp/secret-name.zip.part")).get()
        #expect(!SessionCondition.fileDownloading(download).phoneSummary.contains("secret"), "no file name to the phone")
    }

    // MARK: Apps and downloads

    @Test func aReusedProcessIDIsAnotherInstance() {
        var later = xcode
        later.launchDate = xcode.launchDate!.addingTimeInterval(3600)
        #expect(xcode.isSameInstance(as: xcode))
        #expect(!xcode.isSameInstance(as: later))
        var other = xcode
        other.bundleID = "com.example.other"
        #expect(!xcode.isSameInstance(as: other))
    }

    @Test func onlyFilesABrowserIsStillWritingCanBeFollowed() throws {
        let chrome = try DownloadWatch.make(for: URL(fileURLWithPath: "/d/Movie.mov.crdownload")).get()
        #expect(chrome.source == .chromium && chrome.finishedName == "Movie.mov")
        let unnamed = try DownloadWatch.make(for: URL(fileURLWithPath: "/d/Unconfirmed 81234.crdownload")).get()
        #expect(unnamed.finishedName == nil, "named only when it finishes")
        let firefox = try DownloadWatch.make(for: URL(fileURLWithPath: "/d/a.tar.gz.part")).get()
        #expect(firefox.source == .firefox && firefox.finishedName == "a.tar.gz")
        let safari = try DownloadWatch.make(for: URL(fileURLWithPath: "/d/Xcode.xip.download")).get()
        #expect(safari.source == .safari && safari.finishedName == "Xcode.xip")
        #expect(DownloadWatch.make(for: URL(fileURLWithPath: "/d/finished.zip")) == .failure(.notInProgress))
        #expect(chrome.stallLimit == 30 * 60, "a bounded fallback, never indefinite")
    }

    @Test func aStallIsNeverASuccess() {
        #expect(DownloadOutcome.stalled(1800).endMessage == "Download made no progress for 30 min")
        #expect(DownloadOutcome.finished.endMessage == "Download finished")
    }

    // MARK: Other Time / Until…

    @Test func untilATimeThatHasPassedMeansTomorrow() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Toronto")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 19, minute: 30))!
        let tonight = try CustomSessionEnd.until(hour: 20, minute: 0).resolve(now: now, calendar: calendar).get()
        #expect(tonight.minutes == 30 && !tonight.isTomorrow)
        let morning = try CustomSessionEnd.until(hour: 7, minute: 30).resolve(now: now, calendar: calendar).get()
        #expect(morning.minutes == 12 * 60 && morning.isTomorrow)
        let sameTime = try CustomSessionEnd.until(hour: 19, minute: 30).resolve(now: now, calendar: calendar).get()
        #expect(sameTime.minutes == 24 * 60 && sameTime.isTomorrow, "exactly now: the same time tomorrow")
        #expect(CustomSessionEnd.until(hour: 24, minute: 0).resolve(now: now, calendar: calendar) == .failure(.invalidTime))
    }

    @Test func aCustomDurationMustFitTheSupportedRange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(CustomSessionEnd.duration(hours: 0, minutes: 0).resolve(now: now, calendar: calendar) == .failure(.tooShort))
        #expect(CustomSessionEnd.duration(hours: 24, minutes: 1).resolve(now: now, calendar: calendar) == .failure(.tooLong))
        let ninety = try CustomSessionEnd.duration(hours: 1, minutes: 30).resolve(now: now, calendar: calendar).get()
        #expect(ninety.minutes == 90 && ninety.end == now.addingTimeInterval(90 * 60))
        let day = try CustomSessionEnd.duration(hours: 24, minutes: 0).resolve(now: now, calendar: calendar).get()
        #expect(day.isTomorrow)
    }
}
