import Foundation
import Testing
@testable import SkydiveCore

/// A Core Audio stand-in: writes can land immediately, late, or never, and
/// notifications are delivered only when the test says so.
@MainActor
final class FakeInputBackend: DefaultInputBackend {
    var devices: [InputDeviceInfo]
    var current: String?
    var refuseWrites = false
    /// Writes queue here until `land()` when true.
    var delayWrites = false
    var pending: [String] = []
    var writes: [String] = []
    var onDefaultInputChanged: (@MainActor () -> Void)?

    init(current: String?, devices: [InputDeviceInfo]) {
        self.current = current
        self.devices = devices
    }

    func currentDefaultInputUID() -> String? { current }
    func inputDevices() -> [InputDeviceInfo] { devices }
    func requestDefaultInput(uid: String) -> Bool {
        guard !refuseWrites else { return false }
        writes.append(uid)
        if delayWrites { pending.append(uid) } else { current = uid; onDefaultInputChanged?() }
        return true
    }
    /// The oldest delayed write lands and macOS notifies.
    func land() {
        guard !pending.isEmpty else { return }
        current = pending.removeFirst()
        onDefaultInputChanged?()
    }
    /// The owner picks a device in Sound settings.
    func ownerPicks(_ uid: String) {
        current = uid
        onDefaultInputChanged?()
    }
}

@MainActor
final class FakeDelays: ShortDelayScheduling {
    struct Armed { let due: TimeInterval; let order: Int; let token: FakeTimerToken; let fire: @MainActor () -> Void }
    var armed: [Armed] = []
    /// Virtual seconds since the start of the test.
    private(set) var now: TimeInterval = 0
    private var counter = 0
    func after(_ seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> any AvailabilityTimerToken {
        let token = FakeTimerToken()
        counter += 1
        armed.append(Armed(due: now + seconds, order: counter, token: token, fire: fire))
        return token
    }
    /// Fires every timer armed so far, earliest first (time passes beyond all their deadlines).
    func fireAll() {
        let live = armed.filter { !$0.token.cancelled }.sorted { ($0.due, $0.order) < ($1.due, $1.order) }
        armed.removeAll()
        for item in live where !item.token.cancelled {
            now = max(now, item.due)
            item.fire()
        }
    }
    /// Lets `seconds` of virtual time pass: timers due by then fire in order, including ones armed meanwhile.
    func advance(_ seconds: TimeInterval) {
        let until = now + seconds
        for _ in 0..<10_000 {
            armed.removeAll { $0.token.cancelled }
            guard let next = armed.min(by: { ($0.due, $0.order) < ($1.due, $1.order) }), next.due <= until + 1e-9 else { break }
            armed.removeAll { $0.token === next.token }
            now = max(now, next.due)
            next.fire()
        }
        now = max(now, until)
    }
    /// Runs timers one at a time in deadline order, including ones armed meanwhile.
    func runUntilIdle(limit: Int = 500) {
        for _ in 0..<limit {
            armed.removeAll { $0.token.cancelled }
            guard let next = armed.min(by: { ($0.due, $0.order) < ($1.due, $1.order) }) else { return }
            armed.removeAll { $0.token === next.token }
            now = max(now, next.due)
            next.fire()
        }
    }
}

@MainActor
struct InputBorrowerTests {
    static let builtIn = InputDeviceInfo(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", isBuiltIn: true)
    static let usb = InputDeviceInfo(uid: "USB-Mic", name: "USB Microphone", isBuiltIn: false)
    static let airPods = InputDeviceInfo(uid: "AirPods-input", name: "AirPods", isBuiltIn: false)
    static let blackHole = InputDeviceInfo(uid: "BlackHole2ch_UID", name: "BlackHole 2ch", isBuiltIn: false)
    let loop = "BlackHole2ch_UID"

    func make(current: String? = "BuiltInMicrophoneDevice", devices: [InputDeviceInfo] = [builtIn, usb, airPods, blackHole],
              journalURL: URL = tempJournalURL()) -> (InputBorrower, FakeInputBackend, FakeDelays, OwnedChangeJournal) {
        let backend = FakeInputBackend(current: current, devices: devices)
        let delays = FakeDelays()
        let journal = OwnedChangeJournal(fileURL: journalURL)
        let borrower = InputBorrower(journal: journal, backend: backend, scheduler: delays, bootSessionID: { "boot" })
        return (borrower, backend, delays, journal)
    }

    func owner(_ press: UInt32 = 1, peer: String = "phone-a") -> InputBorrower.Owner {
        .init(peerID: peer, connectionGeneration: 7, press: press)
    }

    @discardableResult
    func begin(_ b: InputBorrower, _ o: InputBorrower.Owner) -> InputBorrower.BeginOutcome? {
        var result: InputBorrower.BeginOutcome?
        b.begin(o, loopbackUID: loop) { result = $0 }
        return result
    }

    @Test func eachStartingInputComesBackAfterEveryHold() {
        for start in [Self.builtIn, Self.usb, Self.airPods] {
            let (b, backend, _, journal) = make(current: start.uid)
            for press in 1...20 {
                guard case .ready(let token) = begin(b, owner(UInt32(press))) else { Issue.record("no ready"); return }
                #expect(backend.current == loop)
                #expect(journal.outstanding(.defaultInputDevice).first?.original == .deviceUID(start.uid))
                #expect(b.end(token: token) == .restored)
                #expect(backend.current == start.uid)
                #expect(journal.outstanding().isEmpty)
                #expect(b.status == .idle)
            }
        }
    }

    @Test func journalIsWrittenBeforeTheSwitch() {
        let (b, backend, _, journal) = make()
        backend.delayWrites = true
        var outcome: InputBorrower.BeginOutcome?
        b.begin(owner(), loopbackUID: loop) { outcome = $0 }
        #expect(outcome == nil)
        #expect(backend.writes == [loop])
        let entry = journal.outstanding(.defaultInputDevice).first
        #expect(entry?.phase == .intended)
        #expect(entry?.original == .deviceUID(Self.builtIn.uid))
        #expect(entry?.target == .deviceUID(loop))
        backend.land()
        guard case .ready = outcome else { Issue.record("expected ready"); return }
        #expect(journal.outstanding(.defaultInputDevice).first?.phase == .applied)
    }

    @Test func aJournalThatCantBeWrittenChangesNothing() {
        let folderFile = FileManager.default.temporaryDirectory.appendingPathComponent("not-a-folder-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: folderFile.path, contents: Data())
        let (b, backend, _, _) = make(journalURL: folderFile.appendingPathComponent("owned-changes.json"))
        guard case .failed = begin(b, owner()) else { Issue.record("expected failure"); return }
        #expect(backend.writes.isEmpty)
        #expect(backend.current == Self.builtIn.uid)
    }

    @Test func refusedWriteLeavesNoJournal() {
        let (b, backend, _, journal) = make()
        backend.refuseWrites = true
        guard case .failed = begin(b, owner()) else { Issue.record("expected failure"); return }
        #expect(journal.outstanding().isEmpty)
        #expect(backend.current == Self.builtIn.uid)
    }

    @Test func releaseDuringASlowSwitchUndoesTheLateWrite() {
        let (b, backend, delays, journal) = make()
        backend.delayWrites = true
        var outcomes: [InputBorrower.BeginOutcome] = []
        b.begin(owner(), loopbackUID: loop) { outcomes.append($0) }
        // Released before macOS applied the switch.
        b.endAny()
        guard case .failed = outcomes.first else { Issue.record("a canceled start must fail"); return }
        #expect(backend.current == Self.builtIn.uid)
        // The write lands after release: it must be undone, not left on BlackHole.
        backend.land()
        #expect(backend.writes.last == Self.builtIn.uid)
        backend.land() // the restore lands too
        #expect(backend.current == Self.builtIn.uid)
        delays.fireAll()
        #expect(journal.outstanding().isEmpty)
        #expect(outcomes.count == 1)
    }

    @Test func switchThatNeverReadsBackFailsAndIsWatched() {
        let (b, backend, delays, journal) = make()
        backend.delayWrites = true
        var outcome: InputBorrower.BeginOutcome?
        b.begin(owner(), loopbackUID: loop) { outcome = $0 }
        delays.fireAll() // verify deadline
        guard case .failed = outcome else { Issue.record("expected failed"); return }
        backend.land() // too late, inside the watch window
        backend.land() // the restore it triggers
        #expect(backend.current == Self.builtIn.uid)
        delays.fireAll()
        #expect(journal.outstanding().isEmpty)
    }

    @Test func ownerPickingAnotherMicWinsAndStopsThePress() {
        let (b, backend, _, journal) = make()
        var overridden: InputBorrower.Owner?
        b.onOwnerOverride = { overridden = $0 }
        guard case .ready(let token) = begin(b, owner()) else { Issue.record("no ready"); return }
        backend.ownerPicks(Self.usb.uid)
        #expect(overridden == owner())
        #expect(journal.outstanding().isEmpty)
        #expect(b.end(token: token) == .nothingToDo)
        #expect(backend.current == Self.usb.uid) // never switched back
    }

    /// The Mac host's sequence: a normal release ends the borrow after the
    /// last audio drains; a re-press inside that window takes the borrow over,
    /// so the older press's delayed end (owner-scoped) undoes nothing.
    @Test func olderPressDelayedEndLeavesTheNewerPressAlone() {
        let (b, backend, _, journal) = make()
        guard case .ready = begin(b, owner(1)) else { Issue.record("no ready"); return }
        // Press 2 arrives before press 1's drain finished.
        guard case .ready = begin(b, owner(2)) else { Issue.record("no ready"); return }
        #expect(b.end(owner: owner(1)) == .nothingToDo)
        #expect(backend.current == loop)
        #expect(b.end(owner: owner(2)) == .restored)
        #expect(backend.current == Self.builtIn.uid)
        #expect(journal.outstanding().isEmpty)
    }

    /// Every change of the Mac's input (by anyone) is reported, so settings
    /// can show the actual input.
    @Test func inputChangesAreReported() {
        let (b, backend, _, _) = make()
        var reports = 0
        b.onInputChanged = { reports += 1 }
        backend.ownerPicks(Self.usb.uid)
        guard case .ready = begin(b, owner()) else { Issue.record("no ready"); return }
        _ = b.end(owner: owner())
        #expect(reports == 3)   // owner's pick, the switch, the restore
        #expect(backend.current == Self.usb.uid)
    }

    @Test func staleStopCannotEndANewerPress() {
        let (b, backend, _, _) = make()
        guard case .ready(let first) = begin(b, owner(1)) else { Issue.record("no ready"); return }
        #expect(b.end(token: first) == .restored)
        guard case .ready(let second) = begin(b, owner(2)) else { Issue.record("no ready"); return }
        // A duplicate stop for press 1 arrives late.
        #expect(b.end(token: first) == .nothingToDo)
        #expect(backend.current == loop)
        #expect(b.end(token: second) == .restored)
        #expect(backend.current == Self.builtIn.uid)
    }

    @Test func rapidRePressKeepsTheTrueOriginal() {
        let (b, backend, _, journal) = make(current: Self.usb.uid)
        guard case .ready = begin(b, owner(1)) else { Issue.record("no ready"); return }
        // Press 2 arrives before press 1's end was processed.
        guard case .ready(let second) = begin(b, owner(2)) else { Issue.record("no ready"); return }
        #expect(journal.outstanding(.defaultInputDevice).count == 1)
        #expect(journal.outstanding(.defaultInputDevice).first?.original == .deviceUID(Self.usb.uid))
        #expect(b.end(token: second) == .restored)
        #expect(backend.current == Self.usb.uid)
    }

    @Test func intentionallySelectedLoopbackIsLeftAlone() {
        let (b, backend, _, journal) = make(current: loop)
        guard case .alreadySelected(let token) = begin(b, owner()) else { Issue.record("expected alreadySelected"); return }
        #expect(backend.writes.isEmpty)
        #expect(journal.outstanding().isEmpty)
        #expect(b.end(token: token) == .nothingToDo)
        #expect(backend.current == loop)
    }

    @Test func missingOriginalUsesApprovedFallbackOrStaysVisiblyPending() {
        let (b, backend, _, journal) = make(current: Self.airPods.uid)
        guard case .ready(let token) = begin(b, owner()) else { Issue.record("no ready"); return }
        backend.devices.removeAll { $0.uid == Self.airPods.uid } // AirPods left
        guard case .pending = b.end(token: token) else { Issue.record("expected pending"); return }
        #expect(backend.current == loop)
        #expect(journal.outstanding(.defaultInputDevice).count == 1)
        if case .pendingRestore = b.status {} else { Issue.record("pending must be visible") }
        // The owner approves the built-in mic once; the visible action restores it.
        b.approvedFallbackUID = Self.builtIn.uid
        #expect(b.restoreNow(loopbackUID: loop) == .restored)
        #expect(backend.current == Self.builtIn.uid)
        #expect(journal.outstanding().isEmpty)
    }

    @Test func launchRepairRestoresAProvenMoonlidSwitchWithNoPhone() {
        let url = tempJournalURL()
        do {
            let (b, _, _, _) = make(current: Self.builtIn.uid, journalURL: url)
            guard case .ready = begin(b, owner()) else { Issue.record("no ready"); return }
            // App killed here: nothing restored.
        }
        let (b2, backend2, _, journal2) = make(current: loop, journalURL: url)
        #expect(b2.reconcile(loopbackUID: loop) == .restored)
        #expect(backend2.current == Self.builtIn.uid)
        #expect(journal2.outstanding().isEmpty)
    }

    @Test func launchRepairAsksWhenOwnershipIsUnknown() {
        let (b, backend, _, _) = make(current: loop)
        #expect(b.reconcile(loopbackUID: loop) == .askForNormalMicrophone(suggested: Self.builtIn.uid))
        #expect(backend.writes.isEmpty) // never guesses
        #expect(b.chooseNormalMicrophone(uid: Self.builtIn.uid, loopbackUID: loop))
        #expect(backend.current == Self.builtIn.uid)
        // Owner said it's intentional: no more prompts at launch.
        let (b2, _, _, _) = make(current: loop)
        b2.loopbackIsIntentional = true
        #expect(b2.reconcile(loopbackUID: loop) == .clean)
    }

    @Test func launchRepairWaitsForALivePress() {
        let (b, backend, _, _) = make()
        guard case .ready = begin(b, owner()) else { Issue.record("no ready"); return }
        #expect(b.reconcile(loopbackUID: loop) == .clean)
        #expect(backend.current == loop)
    }

    @Test func ownerChangedInputWhileRestorePendingDropsTheOldOriginal() {
        let (b, backend, _, journal) = make(current: Self.airPods.uid)
        guard case .ready(let token) = begin(b, owner(1)) else { Issue.record("no ready"); return }
        backend.devices.removeAll { $0.uid == Self.airPods.uid }
        _ = b.end(token: token)
        #expect(journal.outstanding(.defaultInputDevice).count == 1)
        backend.ownerPicks(Self.usb.uid)
        guard case .ready(let t2) = begin(b, owner(2)) else { Issue.record("no ready"); return }
        #expect(journal.outstanding(.defaultInputDevice).first?.original == .deviceUID(Self.usb.uid))
        #expect(b.end(token: t2) == .restored)
        #expect(backend.current == Self.usb.uid)
    }

    @Test func slowRestoreIsConfirmedByNotification() {
        let (b, backend, delays, journal) = make()
        guard case .ready(let token) = begin(b, owner()) else { Issue.record("no ready"); return }
        backend.delayWrites = true
        #expect(b.end(token: token) == .restoring)
        #expect(b.status == .restoring)
        backend.land()
        #expect(backend.current == Self.builtIn.uid)
        #expect(journal.outstanding().isEmpty)
        #expect(b.status == .idle)
        delays.fireAll()
        #expect(b.status == .idle)
    }

    @Test func restoreThatNeverLandsBecomesVisiblyPending() {
        let (b, backend, delays, journal) = make()
        guard case .ready(let token) = begin(b, owner()) else { Issue.record("no ready"); return }
        backend.delayWrites = true
        _ = b.end(token: token)
        delays.fireAll()
        #expect(journal.outstanding(.defaultInputDevice).count == 1)
        if case .pendingRestore = b.status {} else { Issue.record("expected pendingRestore, got \(b.status)") }
    }
}
