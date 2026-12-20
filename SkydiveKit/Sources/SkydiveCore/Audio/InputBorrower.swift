import Foundation

// MARK: Backend

/// One audio input as Core Audio describes it. Names are shown to the owner
/// on the Mac only, never logged or sent to a phone.
public struct InputDeviceInfo: Equatable, Sendable, Identifiable {
    public var id: String { uid }
    public var uid: String
    public var name: String
    public var isBuiltIn: Bool

    public init(uid: String, name: String, isBuiltIn: Bool) {
        self.uid = uid
        self.name = name
        self.isBuiltIn = isBuiltIn
    }
}

/// The Mac's system default input, as the borrower needs it. The live one is
/// Core Audio (`SkydiveMac.CoreAudioInputBackend`); tests use a fake with
/// delayed writes and notifications.
@MainActor
public protocol DefaultInputBackend: AnyObject {
    /// The current default input, read fresh. nil when it can't be read.
    func currentDefaultInputUID() -> String?
    /// Devices that offer input now.
    func inputDevices() -> [InputDeviceInfo]
    /// Asks for the change. false when refused outright; true means asked:
    /// the change may land later, and is confirmed only by reading back.
    func requestDefaultInput(uid: String) -> Bool
    /// Called on the main actor whenever macOS reports a new default input.
    var onDefaultInputChanged: (@MainActor () -> Void)? { get set }
}

/// Short one-shot delays (verification deadlines).
@MainActor
public protocol ShortDelayScheduling: AnyObject {
    func after(_ seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> any AvailabilityTimerToken
}

// MARK: Borrower

/// Makes the loopback device (BlackHole) the Mac's default input only while
/// one phone press or hands-free interval is live, then puts the previous
/// input back. Nothing happens on pairing, connecting, idle viewing or the
/// tray opening: only `begin` switches, and every `begin` is matched by an
/// `end` on any terminal path.
///
/// Safety rules, in order:
/// - The previous input is read fresh on every press and journaled (with the
///   intended loopback UID) before anything is written; a failed journal
///   write changes nothing.
/// - Only a change still owned by this operation is undone, and only while
///   the live input still matches the override. A mic the owner picks wins:
///   the phone's route stops and nothing switches back.
/// - A rapid re-press or a duplicate stop never overwrites the original or
///   undoes a newer press: an operation is identified by a token.
/// - A write that lands late (after release, after a failed start) is
///   reconciled: if the input became the loopback while nothing owns it, the
///   original goes back.
/// - A restore that can't happen now stays journaled and visible
///   (`pendingRestore`), never silently dropped.
@MainActor
public final class InputBorrower {
    /// Who a borrow belongs to: one phone, one admitted connection, one press.
    public struct Owner: Equatable, Hashable, Sendable {
        public var peerID: String
        public var connectionGeneration: UInt64
        public var press: UInt32
        public init(peerID: String, connectionGeneration: UInt64, press: UInt32) {
            self.peerID = peerID
            self.connectionGeneration = connectionGeneration
            self.press = press
        }
    }

    public enum Status: Equatable, Sendable {
        /// Nothing borrowed, nothing pending.
        case idle
        case switching(Owner)
        case borrowed(Owner)
        case restoring
        /// A restore is owed but couldn't happen (previous mic gone, macOS refused).
        case pendingRestore(String)
    }

    public enum BeginOutcome: Equatable, Sendable {
        /// The loopback is the default input now, and this operation owns that.
        case ready(token: UUID)
        /// The loopback was already the default input by the owner's choice: nothing to undo at the end.
        case alreadySelected(token: UUID)
        case failed(String)
    }

    public enum EndOutcome: Equatable, Sendable {
        case restored
        /// Asked macOS to put it back; confirmed by notification or deadline.
        case restoring
        /// The owner (or another app) picked another input meanwhile: left alone.
        case changedByOwner
        case nothingToDo
        case pending(String)
    }

    /// What launch (or turning the mode on) found.
    public enum Repair: Equatable, Sendable {
        case clean
        /// A Moonlid-owned switch was put back.
        case restored
        /// A restore is owed but can't happen now.
        case pending(String)
        /// The loopback is the default input and nothing proves who chose it:
        /// ask the owner once for their normal microphone.
        case askForNormalMicrophone(suggested: String?)
    }

    public static let verifyTimeout: TimeInterval = 1.0
    /// How long a write that missed its deadline is still watched for.
    public static let lateWriteWindow: TimeInterval = 5.0

    public private(set) var status: Status = .idle {
        didSet { if status != oldValue { onStatusChange?(status) } }
    }
    public var onStatusChange: ((Status) -> Void)?
    /// The owner picked another microphone during a borrow: stop that press.
    public var onOwnerOverride: ((Owner) -> Void)?
    /// The Mac's default input changed (by anyone): for showing the actual input.
    public var onInputChanged: (() -> Void)?
    /// The normal microphone the owner approved in the one-time picker, used
    /// only when the journaled original is no longer connected.
    public var approvedFallbackUID: String?
    /// The owner said they chose the loopback as their input on purpose.
    public var loopbackIsIntentional = false

    private struct Operation {
        var token: UUID
        var owner: Owner
        var loopbackUID: String
        /// nil when the loopback was already the owner's own choice.
        var journalID: UUID?
        var verified: Bool
        var completion: ((BeginOutcome) -> Void)?
        var timer: (any AvailabilityTimerToken)?
    }

    private let journal: OwnedChangeJournal
    private let backend: any DefaultInputBackend
    private let scheduler: any ShortDelayScheduling
    private let bootSessionID: () -> String
    private let now: () -> Date
    private var operation: Operation?
    private var restoreTimer: (any AvailabilityTimerToken)?
    private var lateWatchUntil: Date?
    private var lateWatchTimer: (any AvailabilityTimerToken)?

    public static let identity = "system-default-input"

    public init(journal: OwnedChangeJournal, backend: any DefaultInputBackend, scheduler: any ShortDelayScheduling,
                bootSessionID: @escaping () -> String, now: @escaping () -> Date = Date.init) {
        self.journal = journal
        self.backend = backend
        self.scheduler = scheduler
        self.bootSessionID = bootSessionID
        self.now = now
        backend.onDefaultInputChanged = { [weak self] in self?.defaultInputChanged() }
        refreshIdleStatus()
    }

    /// The current borrow's owner, if any.
    public var owner: Owner? { operation?.owner }
    public var outstandingChange: OwnedChange? { journal.outstanding(.defaultInputDevice).first }
    public var currentInputUID: String? { backend.currentDefaultInputUID() }
    public var devices: [InputDeviceInfo] { backend.inputDevices() }

    // MARK: Begin

    /// Switches the default input to `loopbackUID` for this press. `completion`
    /// is called once: ready, already selected, or failed. A failed start
    /// leaves no unjournaled change.
    public func begin(_ owner: Owner, loopbackUID: String, completion: @escaping (BeginOutcome) -> Void) {
        if var current = operation {
            if current.owner == owner {
                // Duplicate start for the same press: report what it already is.
                if current.verified { completion(current.journalID == nil ? .alreadySelected(token: current.token) : .ready(token: current.token)) }
                else { let earlier = current.completion; current.completion = { earlier?($0); completion($0) }; operation = current }
                return
            }
            // A newer press while the last one is still borrowed (rapid
            // re-press, or a stop that hasn't been processed): the newer press
            // takes over the same borrow, so the original is never re-read
            // from the loopback and never overwritten.
            current.timer?.cancel()
            current.timer = nil
            let earlier = current.completion
            current.completion = nil
            current.token = UUID()
            current.owner = owner
            operation = current
            earlier?(.failed("A newer press took over"))
            if current.verified {
                status = .borrowed(owner)
                completion(current.journalID == nil ? .alreadySelected(token: current.token) : .ready(token: current.token))
            } else {
                operation?.completion = completion
                status = .switching(owner)
                armVerify()
            }
            return
        }
        restoreTimer?.cancel()
        restoreTimer = nil
        guard backend.inputDevices().contains(where: { $0.uid == loopbackUID }) else {
            return completion(.failed("The loopback device (BlackHole 2ch) isn't available"))
        }
        guard let current = backend.currentDefaultInputUID() else {
            return completion(.failed("The Mac's current input can't be read, so it couldn't be put back"))
        }
        // An owed restore the owner has since overtaken (they picked another
        // input): theirs wins, so it can't leak an old original into this press.
        for stale in journal.outstanding(.defaultInputDevice) where current != loopbackUID {
            if !OwnedValue.deviceUID(current).matches(stale.target) { try? journal.remove(stale.id) }
        }
        let token = UUID()
        if current == loopbackUID {
            if let owed = journal.outstanding(.defaultInputDevice).first {
                // Still switched from an earlier press whose restore is pending: adopt it, keep its original.
                operation = Operation(token: token, owner: owner, loopbackUID: loopbackUID, journalID: owed.id, verified: true)
                status = .borrowed(owner)
                return completion(.ready(token: token))
            }
            // The owner's own choice: nothing to restore afterwards.
            operation = Operation(token: token, owner: owner, loopbackUID: loopbackUID, journalID: nil, verified: true)
            status = .borrowed(owner)
            return completion(.alreadySelected(token: token))
        }
        let change = OwnedChange(kind: .defaultInputDevice, deviceIdentity: Self.identity, original: .deviceUID(current),
                                 target: .deviceUID(loopbackUID), sessionID: token, bootSessionID: bootSessionID(), createdAt: now())
        let journalID: UUID
        do { journalID = try journal.recordIntent(change) } catch {
            return completion(.failed("Couldn't record the Mac's current input, so nothing was changed"))
        }
        guard backend.requestDefaultInput(uid: loopbackUID) else {
            // Refused outright: nothing changed. Drop the intent unless the input somehow moved.
            dropIntentIfUnchanged(journalID, loopbackUID: loopbackUID)
            return completion(.failed("macOS refused to switch the input"))
        }
        operation = Operation(token: token, owner: owner, loopbackUID: loopbackUID, journalID: journalID, verified: false,
                              completion: completion)
        status = .switching(owner)
        if backend.currentDefaultInputUID() == loopbackUID { switchLanded() } else { armVerify() }
    }

    private func armVerify() {
        guard let token = operation?.token else { return }
        operation?.timer = scheduler.after(Self.verifyTimeout) { [weak self] in
            guard let self, let op = self.operation, op.token == token, !op.verified else { return }
            // Didn't read back in time: fail this press, watch for a late landing.
            self.operation = nil
            op.completion?(.failed("The Mac's input didn't switch in time"))
            if let id = op.journalID { self.watchLateWrite(id, loopbackUID: op.loopbackUID) }
            self.refreshIdleStatus()
        }
    }

    private func switchLanded() {
        guard var op = operation, !op.verified else { return }
        op.timer?.cancel()
        op.timer = nil
        op.verified = true
        let completion = op.completion
        op.completion = nil
        operation = op
        if let id = op.journalID { try? journal.markApplied(id) }
        status = .borrowed(op.owner)
        completion?(.ready(token: op.token))
    }

    // MARK: End

    /// Ends the borrow for `token` and restores the previous input if it is
    /// still ours. A stale token (an earlier press) does nothing.
    @discardableResult
    public func end(token: UUID?) -> EndOutcome {
        guard let op = operation, token == nil || op.token == token else { return .nothingToDo }
        op.timer?.cancel()
        operation = nil
        if !op.verified { op.completion?(.failed("Ended before the input switched")) }
        guard let journalID = op.journalID else {
            refreshIdleStatus()
            return .nothingToDo
        }
        if !op.verified {
            // The switch may still land: the watcher undoes it if it does.
            watchLateWrite(journalID, loopbackUID: op.loopbackUID)
            return .nothingToDo
        }
        return restoreOwed()
    }

    /// Ends this owner's borrow, confirmed or not (the press ended while switching).
    @discardableResult
    public func end(owner: Owner) -> EndOutcome {
        guard let op = operation, op.owner == owner else { return .nothingToDo }
        return end(token: op.token)
    }

    /// Ends whatever borrow is live (session gone, quit, sleep, revoked).
    @discardableResult
    public func endAny() -> EndOutcome {
        end(token: nil)
    }

    /// The visible "Restore Mac microphone now" action. Ends a live borrow,
    /// restores anything owed. When nothing proves who picked the loopback,
    /// asks for the normal microphone instead of guessing.
    public func restoreNow(loopbackUID: String) -> Repair {
        if let owner = operation?.owner {
            _ = end(token: nil)
            onOwnerOverride?(owner)
        }
        return repair(loopbackUID: loopbackUID, askEvenIfIntentional: true)
    }

    /// Launch and turning the mode on: put back a journaled Moonlid switch
    /// (even with no phone connected); ask once when ownership is unknown.
    /// Does nothing while a live press owns the borrow.
    public func reconcile(loopbackUID: String) -> Repair {
        guard operation == nil else { return .clean }
        return repair(loopbackUID: loopbackUID, askEvenIfIntentional: false)
    }

    private func repair(loopbackUID: String, askEvenIfIntentional: Bool) -> Repair {
        if !journal.outstanding(.defaultInputDevice).isEmpty {
            if case .pending(let why) = restoreOwed() { return .pending(why) }
            return .restored
        }
        guard backend.currentDefaultInputUID() == loopbackUID else { return .clean }
        if loopbackIsIntentional && !askEvenIfIntentional { return .clean }
        let devices = backend.inputDevices().filter { $0.uid != loopbackUID }
        let suggested = devices.first(where: { $0.uid == approvedFallbackUID })?.uid
            ?? devices.first(where: \.isBuiltIn)?.uid
        return .askForNormalMicrophone(suggested: suggested)
    }

    /// The owner picked their normal microphone in the one-time picker.
    /// Remembered as the fallback; selected now if the loopback is the input
    /// and no press owns it.
    @discardableResult
    public func chooseNormalMicrophone(uid: String, loopbackUID: String) -> Bool {
        guard uid != loopbackUID, backend.inputDevices().contains(where: { $0.uid == uid }) else { return false }
        approvedFallbackUID = uid
        loopbackIsIntentional = false
        guard operation == nil, backend.currentDefaultInputUID() == loopbackUID else { return true }
        return backend.requestDefaultInput(uid: uid)
    }

    /// Restores every owed entry that is still ours. Verifies by reading back;
    /// a write that hasn't landed yet is confirmed by notification or deadline.
    private func restoreOwed() -> EndOutcome {
        var outcome: EndOutcome = .nothingToDo
        for entry in journal.outstanding(.defaultInputDevice) {
            let current = backend.currentDefaultInputUID().map(OwnedValue.deviceUID)
            switch Reconciler.decide(entry, current: current, lidClosed: false) {
            case .drop:
                try? journal.remove(entry.id)
                if let current, !current.matches(entry.original) { outcome = .changedByOwner }
            case .keep(let why):
                outcome = .pending(why)
            case .restore(let original):
                guard case .deviceUID(let uid) = original else { continue }
                let available = backend.inputDevices()
                let target = available.contains(where: { $0.uid == uid }) ? uid
                    : approvedFallbackUID.flatMap { fb in available.contains(where: { $0.uid == fb }) ? fb : nil }
                guard let target else {
                    try? journal.markRestoreFailed(entry.id, reason: "previous microphone not connected")
                    outcome = .pending("Your previous microphone isn't connected. Choose your normal microphone on the Mac.")
                    continue
                }
                guard backend.requestDefaultInput(uid: target) else {
                    try? journal.markRestoreFailed(entry.id, reason: "macOS refused")
                    outcome = .pending("macOS refused to put the microphone back. Use Restore Mac microphone now.")
                    continue
                }
                if backend.currentDefaultInputUID() == target {
                    try? journal.remove(entry.id)
                    outcome = .restored
                } else {
                    status = .restoring
                    outcome = .restoring
                    restoreTimer?.cancel()
                    restoreTimer = scheduler.after(Self.verifyTimeout) { [weak self] in
                        guard let self else { return }
                        self.restoreTimer = nil
                        if self.backend.currentDefaultInputUID() == target {
                            try? self.journal.remove(entry.id)
                        } else if self.journal.outstanding(.defaultInputDevice).contains(where: { $0.id == entry.id }) {
                            try? self.journal.markRestoreFailed(entry.id, reason: "didn't read back")
                        }
                        self.refreshIdleStatus()
                    }
                }
            }
        }
        refreshIdleStatus()
        return outcome
    }

    // MARK: Notifications

    private func defaultInputChanged() {
        defer { onInputChanged?() }
        let current = backend.currentDefaultInputUID()
        if let op = operation {
            if !op.verified {
                if current == op.loopbackUID { switchLanded() }
                return
            }
            if current != op.loopbackUID {
                // The owner (or another app) chose another input mid-press: theirs wins.
                operation = nil
                if let id = op.journalID { try? journal.remove(id) }
                refreshIdleStatus()
                onOwnerOverride?(op.owner)
            }
            return
        }
        if case .restoring = status, let entry = journal.outstanding(.defaultInputDevice).first {
            if current.map(OwnedValue.deviceUID) != entry.target {
                restoreTimer?.cancel()
                restoreTimer = nil
                try? journal.remove(entry.id)
                refreshIdleStatus()
            }
            return
        }
        if let until = lateWatchUntil, now() <= until, let entry = journal.outstanding(.defaultInputDevice).first,
           current.map(OwnedValue.deviceUID) == entry.target {
            // A switch requested for a press that already ended has landed: undo it.
            _ = restoreOwed()
        }
    }

    private func watchLateWrite(_ journalID: UUID, loopbackUID: String) {
        lateWatchUntil = now().addingTimeInterval(Self.lateWriteWindow)
        lateWatchTimer?.cancel()
        lateWatchTimer = scheduler.after(Self.lateWriteWindow) { [weak self] in
            guard let self else { return }
            self.lateWatchUntil = nil
            self.lateWatchTimer = nil
            guard self.operation == nil else { return }
            // Window over: anything still owed is restored or dropped by the usual rule.
            if !self.journal.outstanding(.defaultInputDevice).isEmpty { _ = self.restoreOwed() }
        }
        dropIntentIfUnchanged(journalID, loopbackUID: loopbackUID, keepWatching: true)
    }

    /// An intent whose write never landed: drop it once the input reads as the original.
    private func dropIntentIfUnchanged(_ journalID: UUID, loopbackUID: String, keepWatching: Bool = false) {
        guard let entry = journal.outstanding(.defaultInputDevice).first(where: { $0.id == journalID }) else { return }
        let current = backend.currentDefaultInputUID()
        if current == loopbackUID {
            // It landed already: undo it now.
            _ = restoreOwed()
            return
        }
        if !keepWatching, current.map(OwnedValue.deviceUID) == entry.original { try? journal.remove(journalID) }
        refreshIdleStatus()
    }

    private func refreshIdleStatus() {
        if let op = operation {
            status = op.verified ? .borrowed(op.owner) : .switching(op.owner)
            return
        }
        if restoreTimer != nil { status = .restoring; return }
        if let entry = journal.outstanding(.defaultInputDevice).first {
            if case .restoreFailed(let why) = entry.phase { status = .pendingRestore(why) }
            else if lateWatchUntil != nil { status = .idle }
            else { status = .pendingRestore("not yet restored") }
        } else {
            status = .idle
        }
    }
}
