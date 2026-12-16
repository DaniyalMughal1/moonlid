import Foundation
import Testing
@testable import SkydiveCore

struct ReconcilerTests {
    func entry(original: Float = 0.6, target: Float = 0, kind: OwnedChangeKind = .displayBrightness, phase: OwnedChange.Phase = .applied) -> OwnedChange {
        OwnedChange(kind: kind, deviceIdentity: "d", original: .level(original), target: .level(target),
                    sessionID: UUID(), bootSessionID: "b", createdAt: Date(), phase: phase)
    }

    @Test func stillOursIsRestored() {
        #expect(Reconciler.decide(entry(), current: .level(0), lidClosed: false) == .restore(.level(0.6)))
    }

    @Test func partialWriteThatLandedIsRestored() {
        // Crashed between the write and markApplied.
        #expect(Reconciler.decide(entry(phase: .intended), current: .level(0.004), lidClosed: false) == .restore(.level(0.6)))
    }

    @Test func partialWriteThatNeverLandedIsDropped() {
        if case .drop = Reconciler.decide(entry(phase: .intended), current: .level(0.6), lidClosed: false) {} else { Issue.record("expected drop") }
    }

    @Test func manualAdjustmentWins() {
        if case .drop = Reconciler.decide(entry(), current: .level(0.3), lidClosed: false) {} else { Issue.record("expected drop") }
    }

    @Test func lidClosedKeepsBacklightPending() {
        if case .keep = Reconciler.decide(entry(), current: .level(0), lidClosed: true) {} else { Issue.record("expected keep") }
        // The default input is not under the lid.
        let input = OwnedChange(kind: .defaultInputDevice, deviceIdentity: "sys", original: .deviceUID("AirPods"), target: .deviceUID("BlackHole2ch_UID"),
                                sessionID: UUID(), bootSessionID: "b", createdAt: Date(), phase: .applied)
        #expect(Reconciler.decide(input, current: .deviceUID("BlackHole2ch_UID"), lidClosed: true) == .restore(.deviceUID("AirPods")))
    }

    @Test func unreadableIsKept() {
        if case .keep = Reconciler.decide(entry(), current: nil, lidClosed: false) {} else { Issue.record("expected keep") }
    }
}

@MainActor
struct JournalTests {
    @Test func journalPersistsAndMergesPerDevice() throws {
        let url = tempJournalURL()
        let journal = OwnedChangeJournal(fileURL: url)
        let session = UUID()
        let first = OwnedChange(kind: .displayBrightness, deviceIdentity: "panel", original: .level(0.7), target: .level(0),
                                sessionID: session, bootSessionID: "b", createdAt: Date())
        let id = try journal.recordIntent(first)
        try journal.markApplied(id)
        // A second close before any restore must keep the first original.
        let second = OwnedChange(kind: .displayBrightness, deviceIdentity: "panel", original: .level(0), target: .level(0),
                                 sessionID: session, bootSessionID: "b", createdAt: Date())
        let id2 = try journal.recordIntent(second)
        #expect(id2 == id)
        let reopened = OwnedChangeJournal(fileURL: url)
        #expect(reopened.entries.count == 1)
        #expect(reopened.entries[0].original == .level(0.7))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        try reopened.remove(id)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func unreadableJournalIsSetAside() throws {
        let url = tempJournalURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let journal = OwnedChangeJournal(fileURL: url)
        #expect(journal.entries.isEmpty)
        #expect(journal.loadError != nil)
    }
}

struct BlackoutPlannerTests {
    let awake = PanelContext(builtInOnline: true, builtInAsleep: false)

    @Test func prefersOpenLidSampleOverDimmedCloseReading() {
        let r = BacklightReading(current: 0.2, trusted: false, sample: 0.75)
        #expect(BlackoutPlanner.onClose(r, panel: awake, alreadySaved: nil) == .darken(save: 0.75))
    }

    @Test func journaledLevelBeatsAutomaticZero() {
        let r = BacklightReading(current: 0, trusted: true, sample: nil)
        #expect(BlackoutPlanner.onClose(r, panel: awake, alreadySaved: 0.6) == .darken(save: 0.6))
    }

    @Test func doesNotWakeASleepingPanel() {
        let r = BacklightReading(current: 0.5, trusted: false, sample: 0.5)
        if case .leaveAlone = BlackoutPlanner.onClose(r, panel: PanelContext(builtInOnline: true, builtInAsleep: true), alreadySaved: nil) {} else {
            Issue.record("expected leaveAlone")
        }
    }

    @Test func offlinePanelIsLeftToMacOSAndUnverified() {
        let r = BacklightReading(current: 0.5, trusted: true, sample: 0.5)
        guard case .leaveAlone(let why) = BlackoutPlanner.onClose(r, panel: PanelContext(builtInOnline: false, builtInAsleep: false), alreadySaved: nil) else {
            Issue.record("expected leaveAlone"); return
        }
        #expect(why.contains("unverified"))
    }

    @Test func refusedControlIsReportedUnavailable() {
        let r = BacklightReading(current: 0.5, trusted: true, sample: nil, refusal: "macOS 28 not measured")
        #expect(BlackoutPlanner.onClose(r, panel: awake, alreadySaved: nil) == .unavailable("macOS 28 not measured"))
    }

    @Test func neverWritesZeroWithoutARestorableLevel() {
        let unreadable = BacklightReading(current: nil, trusted: false, sample: nil)
        if case .cannotSave = BlackoutPlanner.onClose(unreadable, panel: awake, alreadySaved: nil) {} else { Issue.record("expected cannotSave") }
        let zero = BacklightReading(current: 0, trusted: true, sample: nil)
        if case .leaveAlone = BlackoutPlanner.onClose(zero, panel: awake, alreadySaved: nil) {} else { Issue.record("expected leaveAlone") }
    }

    @Test func recheckRetriesOnceThenGivesUp() {
        #expect(BlackoutPlanner.recheck(restored: 0.6, current: 0.6, retriesUsed: 0) == .settled)
        #expect(BlackoutPlanner.recheck(restored: 0.6, current: 0, retriesUsed: 0) == .retry)
        if case .giveUp = BlackoutPlanner.recheck(restored: 0.6, current: 0, retriesUsed: 1) {} else { Issue.record("expected giveUp") }
        // A manual change in between wins.
        #expect(BlackoutPlanner.recheck(restored: 0.6, current: 0.9, retriesUsed: 0) == .settled)
    }
}

@MainActor
struct PanelBlackoutControllerTests {
    let delays = DelayQueue()
    let panel = FakeBacklight(.displayBrightness, level: 0.65)
    let keys = FakeBacklight(.keyboardBacklight, level: 0.4)
    let journal = OwnedChangeJournal(fileURL: tempJournalURL())
    let session = UUID()

    func make() -> PanelBlackoutController {
        PanelBlackoutController(devices: [panel, keys], journal: journal, bootSessionID: { "boot" }, delay: delays.delay)
    }

    @Test func closeDarkensBothAndOpenRestoresBoth() {
        let c = make()
        c.sample()
        c.lidClosed(panel: PanelContext(builtInOnline: true, builtInAsleep: false), sessionID: session)
        #expect(panel.level == 0)
        #expect(keys.level == 0)
        #expect(c.status[.displayBrightness] == .darkVerified)
        #expect(c.status[.keyboardBacklight] == .darkVerified)
        #expect(journal.entries.count == 2)
        c.lidOpened(addressable: true)
        delays.runAll()
        #expect(panel.level == 0.65)
        #expect(keys.level == 0.4)
        #expect(journal.entries.isEmpty)
    }

    @Test func twoDifferentStartingLevels() {
        for start: Float in [0.3, 0.9] {
            panel.level = start
            let c = make()
            c.sample()
            c.lidClosed(panel: PanelContext(builtInOnline: true, builtInAsleep: false), sessionID: session)
            c.lidOpened(addressable: true)
            delays.runAll()
            #expect(panel.level == start)
        }
    }

    @Test func idleDimmedCloseReadingUsesSample() {
        let c = make()
        c.sample() // 0.65 while trusted
        panel.level = 0.1 // idle dim
        panel.readIsTrusted = false
        c.sample() // ignored: not trusted
        c.lidClosed(panel: PanelContext(builtInOnline: true, builtInAsleep: false), sessionID: session)
        c.lidOpened(addressable: true)
        delays.runAll()
        #expect(panel.level == 0.65)
    }

    @Test func manualAdjustmentWhileClosedIsRespected() {
        let c = make()
        c.sample()
        c.lidClosed(panel: PanelContext(builtInOnline: true, builtInAsleep: false), sessionID: session)
        panel.level = 0.2 // owner pressed brightness keys
        c.lidOpened(addressable: true)
        delays.runAll()
        #expect(panel.level == 0.2)
        #expect(journal.outstanding(.displayBrightness).isEmpty)
    }

    @Test func macOSOverwriteDuringWakeIsRetriedOnce() {
        let c = make()
        c.sample()
        c.lidClosed(panel: PanelContext(builtInOnline: true, builtInAsleep: false), sessionID: session)
        panel.overwriteNextRestoreWith = 0
        c.lidOpened(addressable: true)
        delays.runAll()
        #expect(panel.level == 0.65)
        #expect(panel.writes.filter { $0 > 0 }.count == 2)
    }

    @Test func restoreFailureStaysVisible() {
        let c = make()
        c.sample()
        c.lidClosed(panel: PanelContext(builtInOnline: true, builtInAsleep: false), sessionID: session)
        panel.writeFails = true
        c.lidOpened(addressable: true)
        guard case .restoreFailed = c.status[.displayBrightness] else { Issue.record("expected failure"); return }
        #expect(c.pendingRestorations().contains { if case .brightnessRestoreFailed = $0 { true } else { false } })
    }

    @Test func notAddressableYetKeepsPending() {
        let c = make()
        c.sample()
        c.lidClosed(panel: PanelContext(builtInOnline: true, builtInAsleep: false), sessionID: session)
        c.lidOpened(addressable: false)
        #expect(c.status[.displayBrightness] == .restorePending)
        #expect(panel.level == 0)
        c.lidOpened(addressable: true)
        delays.runAll()
        #expect(panel.level == 0.65)
    }

    @Test func crashWhileDarkIsRecoveredAtLaunch() {
        let c = make()
        c.sample()
        c.lidClosed(panel: PanelContext(builtInOnline: true, builtInAsleep: false), sessionID: session)
        // App dies. Relaunch with the lid still closed: nothing touched yet.
        let relaunched = PanelBlackoutController(devices: [panel, keys], journal: OwnedChangeJournal(fileURL: journal.fileURL),
                                                 bootSessionID: { "boot" }, delay: delays.delay)
        relaunched.reconcileAtLaunch(lidClosed: true)
        #expect(panel.level == 0)
        #expect(relaunched.status[.displayBrightness] == .restorePending)
        relaunched.reconcileAtLaunch(lidClosed: false)
        delays.runAll()
        #expect(panel.level == 0.65)
        #expect(keys.level == 0.4)
    }

    @Test func refusedControlNeverWrites() {
        panel.refusal = "not measured on this macOS"
        let c = make()
        c.sample()
        c.lidClosed(panel: PanelContext(builtInOnline: true, builtInAsleep: false), sessionID: session)
        #expect(panel.writes.isEmpty)
        #expect(c.status[.displayBrightness] == .unavailable("not measured on this macOS"))
    }

    @Test func dimNowRequiresLiveVirtualDisplayAndFallsBack() {
        let c = make()
        c.sample()
        #expect(c.dimNow(virtualDisplayLive: false, sessionID: session, lidIsClosed: { false }) == .noLiveVirtualDisplay)
        #expect(panel.writes.isEmpty)
        #expect(c.dimNow(virtualDisplayLive: true, sessionID: session, lidIsClosed: { false }) == nil)
        #expect(panel.level == 0)
        delays.runAll() // lid never closed: fallback restores
        #expect(panel.level == 0.65)
        #expect(!c.manualDimActive)
    }

    @Test func dimNowStaysDarkOnceLidCloses() {
        let c = make()
        c.sample()
        _ = c.dimNow(virtualDisplayLive: true, sessionID: session, lidIsClosed: { true })
        delays.runAll()
        #expect(panel.level == 0)
    }

    @Test func keyboardAbsentIsLeftAlone() {
        keys.isPresent = false
        let c = make()
        c.sample()
        c.lidClosed(panel: PanelContext(builtInOnline: true, builtInAsleep: false), sessionID: session)
        #expect(keys.writes.isEmpty)
        #expect(panel.level == 0)
    }
}

struct HostHealthTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func healthyHostNeverExpires() {
        let beat = HostHeartbeat(pid: 42, bootSessionID: "b", sessionID: UUID(), beatAt: now.addingTimeInterval(-3))
        #expect(HostHealthPolicy.evaluate(beat, now: now.addingTimeInterval(0), currentBoot: "b", processAlive: { _ in true }, firstSeenDownAt: nil) == .healthy)
    }

    @Test func goneHostGetsGraceThenFails() {
        let beat = HostHeartbeat(pid: 42, bootSessionID: "b", sessionID: UUID(), beatAt: now)
        let first = now.addingTimeInterval(5)
        if case .restartGrace = HostHealthPolicy.evaluate(beat, now: first, currentBoot: "b", processAlive: { _ in false }, firstSeenDownAt: nil) {} else {
            Issue.record("expected grace")
        }
        #expect(HostHealthPolicy.evaluate(beat, now: first.addingTimeInterval(HostHealthPolicy.restartGrace + 1), currentBoot: "b",
                                          processAlive: { _ in false }, firstSeenDownAt: first) == .failed)
    }

    @Test func hungHostCountsAsDown() {
        let beat = HostHeartbeat(pid: 42, bootSessionID: "b", sessionID: nil, beatAt: now)
        if case .restartGrace = HostHealthPolicy.evaluate(beat, now: now.addingTimeInterval(60), currentBoot: "b", processAlive: { _ in true }, firstSeenDownAt: nil) {} else {
            Issue.record("expected grace")
        }
    }

    @Test func staleBootAndCleanExit() {
        let beat = HostHeartbeat(pid: 42, bootSessionID: "old", sessionID: nil, beatAt: now)
        #expect(HostHealthPolicy.evaluate(beat, now: now, currentBoot: "b", processAlive: { _ in false }, firstSeenDownAt: nil) == .staleBoot)
        let clean = HostHeartbeat(pid: 42, bootSessionID: "b", sessionID: nil, beatAt: now, cleanExit: true)
        #expect(HostHealthPolicy.evaluate(clean, now: now, currentBoot: "b", processAlive: { _ in false }, firstSeenDownAt: nil) == .idle)
    }
}
