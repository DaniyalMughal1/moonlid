import Foundation
import Testing
@testable import SkydiveCore

@MainActor
struct AvailabilityTests {
    let clock = FakeClock()
    let hold = FakeHold()
    let scheduler = FakeScheduler()
    let store = MemoryRecordStore()
    var boot = "boot-A"

    func make(boot: String = "boot-A") -> AvailabilityController {
        let clock = self.clock
        return AvailabilityController(hold: hold, scheduler: scheduler, store: store, now: { clock.now }, bootSessionID: { boot })
    }

    @Test func indefiniteNeverExpiresOverThirtyDays() throws {
        let c = make()
        try c.start(.untilStopped, power: acPower, policy: .init())
        #expect(c.state == .untilStopped(since: clock.now))
        #expect(scheduler.armed.isEmpty, "indefinite mode arms no timer")
        for _ in 0..<(30 * 24) {
            clock.advance(3600)
            c.checkDeadline()
            c.handle(SafetyPolicy.evaluate(acPower, policy: .init()))
        }
        #expect(c.state.isActive)
        #expect(hold.isHeld)
        #expect(hold.releases == 0)
        #expect(store.record?.mode == .untilStopped)
        #expect(store.record?.deadline == nil)
    }

    @Test func timedExpiresAtDeadlineAndReleasesOnce() throws {
        let c = make()
        try c.start(.minutes(15), power: acPower, policy: .init())
        #expect(scheduler.live.count == 1)
        clock.advance(15 * 60)
        scheduler.live[0].fire()
        #expect(c.state == .off)
        #expect(c.lastEnd == .expired)
        #expect(hold.releases == 1)
        #expect(store.record == nil)
    }

    @Test func earlyTimerFireRearmsForRealDeadline() throws {
        let c = make()
        try c.start(.minutes(30), power: acPower, policy: .init())
        clock.advance(10 * 60)
        scheduler.live[0].fire()
        #expect(c.state.isActive)
        #expect(scheduler.live.count == 1, "re-armed once")
    }

    @Test func oldTimerCannotEndNewerIndefiniteSession() throws {
        let c = make()
        try c.start(.minutes(15), power: acPower, policy: .init())
        let oldTimer = scheduler.armed[0]
        try c.switchDuration(to: .untilStopped)
        #expect(oldTimer.token.cancelled)
        #expect(hold.releases == 0, "switching never releases the hold")
        clock.advance(20 * 60)
        oldTimer.fire() // a stale callback that fired anyway
        #expect(c.state.isActive)
        if case .untilStopped = c.state {} else { Issue.record("expected indefinite, got \(c.state)") }
        #expect(hold.isHeld)
    }

    @Test func switchBackToTimedCleansUpOnce() throws {
        let c = make()
        try c.start(.minutes(15), power: acPower, policy: .init())
        try c.switchDuration(to: .untilStopped)
        try c.switchDuration(to: .minutes(30))
        #expect(scheduler.live.count == 1)
        let since = c.state.since
        clock.advance(30 * 60)
        for timer in scheduler.armed { timer.fire() } // every callback, stale or not
        #expect(c.state == .off)
        #expect(hold.releases == 1, "single cleanup")
        #expect(since != nil)
    }

    @Test func timedDurationAfterSwitchCountsFromSwitch() throws {
        let c = make()
        try c.start(.untilStopped, power: acPower, policy: .init())
        let start = clock.now
        clock.advance(3600)
        try c.switchDuration(to: .minutes(15))
        guard case .timed(let since, let deadline) = c.state else { Issue.record("not timed"); return }
        #expect(since == start)
        #expect(deadline == clock.now.addingTimeInterval(15 * 60))
    }

    @Test func refusesStartOnBatteryUnlessAllowed() throws {
        let c = make()
        #expect(throws: AvailabilityError.self) { try c.start(.untilStopped, power: batteryPower, policy: .init()) }
        #expect(!hold.isHeld)
        try c.start(.untilStopped, power: batteryPower, policy: .init(allowBattery: true))
        #expect(c.state.isActive)
    }

    @Test func refusesInvalidCustomDuration() {
        let c = make()
        #expect(throws: AvailabilityError.invalidDuration(0)) { try c.start(.minutes(0), power: acPower, policy: .init()) }
        #expect(throws: AvailabilityError.invalidDuration(2000)) { try c.start(.minutes(2000), power: acPower, policy: .init()) }
    }

    @Test func endReportsPendingRestorations() throws {
        let c = make()
        c.outstandingRestorations = { [.sleepStillDisabled] }
        try c.start(.untilStopped, power: acPower, policy: .init())
        c.end(.manual)
        #expect(c.state == .restorationPending([.sleepStillDisabled]))
        c.outstandingRestorations = { [] }
        c.refreshRestorations()
        #expect(c.state == .off)
    }

    @Test func holdThatWontReleaseIsReported() throws {
        let c = make()
        try c.start(.untilStopped, power: acPower, policy: .init())
        hold.stickOnRelease = true
        c.end(.manual)
        #expect(c.state == .restorationPending([.holdNotReleased]))
    }

    @Test func remoteRequestOnlyEndsAndNeedsAuthorization() throws {
        let c = make()
        #expect(c.endFromRemote(deviceAuthorized: true) == .failure(.notActive))
        try c.start(.untilStopped, power: acPower, policy: .init())
        #expect(c.endFromRemote(deviceAuthorized: false) == .failure(.notActive))
        #expect(c.state.isActive)
        #expect(c.endFromRemote(deviceAuthorized: true) == .success(.off))
        #expect(c.lastEnd == .remoteRequest)
    }

    @Test func safetyStopsEndTheHold() throws {
        let c = make()
        try c.start(.untilStopped, power: acPower, policy: .init())
        c.handle(SafetyPolicy.evaluate(PowerSnapshot(onExternalPower: true, hasBattery: true, batteryPercent: 90, thermal: .critical), policy: .init()))
        #expect(c.lastEnd == .safety(.criticalHeat))
        #expect(!hold.isHeld)
    }

    // MARK: Recovery

    @Test func malformedTimedRecordIsRecoveryError() {
        store.record = AvailabilityRecord(sessionID: UUID(), generation: 3, mode: .timed, since: clock.now, deadline: nil, bootSessionID: "boot-A")
        let c = make()
        c.recoverAtLaunch()
        guard case .restorationPending(let items) = c.state, case .recoveryError? = items.first else {
            Issue.record("expected recovery error, got \(c.state)"); return
        }
        #expect(!hold.isHeld, "nothing resumed")
        #expect(store.record == nil)
        c.dismissRecoveryErrors()
        #expect(c.state == .off)
    }

    @Test func unreadableRecordIsRecoveryError() {
        store.corrupt = true
        let c = make()
        c.recoverAtLaunch()
        guard case .restorationPending(let items) = c.state, case .recoveryError? = items.first else {
            Issue.record("expected recovery error"); return
        }
        #expect(!hold.isHeld)
    }

    @Test func staleBootRecordIsDroppedWithoutResuming() {
        store.record = AvailabilityRecord(sessionID: UUID(), generation: 1, mode: .untilStopped, since: clock.now, deadline: nil, bootSessionID: "boot-OLD")
        let c = make()
        c.recoverAtLaunch()
        #expect(c.state == .off)
        #expect(c.lastEnd == .staleAfterRestart)
        #expect(hold.acquires == 0)
    }

    @Test func sameBootRestartResumesIndefiniteHold() {
        let since = clock.now
        store.record = AvailabilityRecord(sessionID: UUID(), generation: 5, mode: .untilStopped, since: since, deadline: nil, bootSessionID: "boot-A")
        clock.advance(600)
        let c = make()
        c.recoverAtLaunch()
        #expect(c.state == .untilStopped(since: since))
        #expect(c.resumedAfterRestart)
        #expect(hold.isHeld)
        #expect((store.record?.generation ?? 0) > 5)
    }

    @Test func sameBootRestartAfterDeadlineEnds() {
        store.record = AvailabilityRecord(sessionID: UUID(), generation: 1, mode: .timed, since: clock.now,
                                          deadline: clock.now.addingTimeInterval(60), bootSessionID: "boot-A")
        clock.advance(120)
        let c = make()
        c.recoverAtLaunch()
        #expect(c.state == .off)
        #expect(c.lastEnd == .expired)
        #expect(hold.acquires == 0)
    }

    @Test func statusHeadlines() throws {
        let c = make()
        try c.start(.untilStopped, power: acPower, policy: .init())
        #expect(AvailabilityText.headline(c.state, now: clock.now, time: { _ in "14:05" }) == "∞ · Available since 14:05")
        try c.switchDuration(to: .minutes(30))
        clock.advance(7 * 60)
        #expect(AvailabilityText.headline(c.state, now: clock.now, time: { _ in "" }) == "Available · 23 min left")
        let remaining = try #require(c.timeRemaining())
        #expect(abs(remaining - 23 * 60) < 0.001)
    }
}

struct SafetyPolicyTests {
    @Test func acOnlyEndsOnUnplug() {
        #expect(SafetyPolicy.evaluate(batteryPower, policy: .init()) == .end(.unpluggedInACOnlyMode))
    }

    @Test func batteryReserveEndsHold() {
        let low = PowerSnapshot(onExternalPower: false, hasBattery: true, batteryPercent: 30, thermal: .nominal)
        #expect(SafetyPolicy.evaluate(low, policy: .init(allowBattery: true)) == .end(.batteryReserve(30)))
        let ok = PowerSnapshot(onExternalPower: false, hasBattery: true, batteryPercent: 31, thermal: .nominal)
        #expect(SafetyPolicy.evaluate(ok, policy: .init(allowBattery: true)) == .proceed)
    }

    @Test func seriousHeatReducesWorkCriticalEnds() {
        let serious = PowerSnapshot(onExternalPower: true, hasBattery: true, batteryPercent: 90, thermal: .serious)
        #expect(SafetyPolicy.evaluate(serious, policy: .init()) == .reduceWork)
        var critical = serious
        critical.thermal = .critical
        #expect(SafetyPolicy.evaluate(critical, policy: .init()) == .end(.criticalHeat))
    }

    @Test func reserveIsClamped() {
        #expect(PowerPolicy(allowBattery: true, batteryReserve: 1).batteryReserve == 5)
        #expect(PowerPolicy(allowBattery: true, batteryReserve: 99).batteryReserve == 90)
    }

    @Test func unknownBatteryWarns() {
        let unknown = PowerSnapshot(onExternalPower: false, hasBattery: true, batteryPercent: nil, thermal: .nominal)
        if case .warn = SafetyPolicy.evaluate(unknown, policy: .init(allowBattery: true)) {} else { Issue.record("expected warning") }
    }

    @Test func desktopWithoutBatteryIsFine() {
        let desktop = PowerSnapshot(onExternalPower: false, hasBattery: false, batteryPercent: nil, thermal: .nominal)
        #expect(SafetyPolicy.evaluate(desktop, policy: .init()) == .proceed)
    }
}
