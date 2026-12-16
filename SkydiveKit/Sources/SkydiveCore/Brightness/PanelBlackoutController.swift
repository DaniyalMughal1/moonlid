import Foundation

/// A built-in hardware backlight: the panel or the keyboard. Live versions
/// are in SkydiveMac (DisplayServices / CoreBrightness, version-gated).
@MainActor
public protocol BuiltInBacklight: AnyObject {
    var kind: OwnedChangeKind { get }
    /// Stable identity for the journal, e.g. "builtin-display:<id>".
    var identity: String { get }
    /// nil when the control may be used on this Mac.
    var refusal: String? { get }
    var isPresent: Bool { get }
    func read() throws -> Float
    func write(_ value: Float) throws
    /// A read taken now is the owner's own level.
    var readIsTrusted: Bool { get }
}

public enum BacklightStatus: Equatable, Sendable {
    case normal
    /// Set to 0 by this app and read back as 0.
    case darkVerified
    /// Left to macOS (offline or asleep). Physical darkness is not proven.
    case leftToMacOS(String)
    case unavailable(String)
    case notDarkened(String)
    /// Saved level waits for the lid to open.
    case restorePending
    case restoreFailed(String)

    public var message: String {
        switch self {
        case .normal: "Normal"
        case .darkVerified: "Dark (set by this app)"
        case .leftToMacOS(let why): "Left to macOS: \(why)"
        case .unavailable(let why): "Automatic dimming unavailable: \(why)"
        case .notDarkened(let why): "Not darkened: \(why)"
        case .restorePending: "Restores when the lid opens"
        case .restoreFailed(let why): "Not restored: \(why)"
        }
    }
}

/// Darkens the built-in panel and keyboard backlight on lid close and puts
/// them back on open, quit, disconnect or crash recovery. Every write is
/// journaled first; restores read the journal, never memory. Only this
/// app's own change is ever undone, and a newer manual level always wins.
@MainActor
public final class PanelBlackoutController {
    public typealias Delay = (TimeInterval, @escaping @MainActor () -> Void) -> Void

    public private(set) var status: [OwnedChangeKind: BacklightStatus] = [:]
    public var onStatusChange: (([OwnedChangeKind: BacklightStatus]) -> Void)?

    /// Seconds after a restore before checking that macOS kept it.
    public var recheckDelay: TimeInterval = 2
    /// "Dim now and close lid": restore automatically if the lid never closes.
    public var manualDimFallback: TimeInterval = 20

    private let devices: [any BuiltInBacklight]
    private let journal: OwnedChangeJournal
    private let now: () -> Date
    private let bootSessionID: () -> String
    private let delay: Delay
    private var samples: [OwnedChangeKind: Float] = [:]
    /// Bumped by every close/open/restore so a late recheck or fallback is ignored.
    private var epoch = 0
    private(set) public var manualDimActive = false

    public init(devices: [any BuiltInBacklight], journal: OwnedChangeJournal, now: @escaping () -> Date = Date.init,
                bootSessionID: @escaping () -> String, delay: @escaping Delay) {
        self.devices = devices
        self.journal = journal
        self.now = now
        self.bootSessionID = bootSessionID
        self.delay = delay
        for device in devices { status[device.kind] = .normal }
    }

    // MARK: Sampling (lid open)

    /// Call at session start, every ~30 s while the lid is open, and ~3 s
    /// after it opens. Takes only trusted, nonzero readings, and none while
    /// a saved level for that device is still journaled.
    public func sample() {
        for device in devices where device.isPresent && device.refusal == nil {
            guard journal.outstanding(device.kind).isEmpty, device.readIsTrusted,
                  let value = try? device.read(), value > BlackoutPlanner.tolerance else { continue }
            samples[device.kind] = value
        }
    }

    public func lastSample(_ kind: OwnedChangeKind) -> Float? { samples[kind] }

    // MARK: Close

    /// `panel` describes the built-in display at the close. Returns the new status.
    @discardableResult
    public func lidClosed(panel: PanelContext, sessionID: UUID) -> [OwnedChangeKind: BacklightStatus] {
        epoch += 1
        manualDimActive = false
        for device in devices {
            darken(device, panel: device.kind == .displayBrightness ? panel : nil, sessionID: sessionID)
        }
        publish()
        return status
    }

    private func darken(_ device: any BuiltInBacklight, panel: PanelContext?, sessionID: UUID) {
        let existing = journal.outstanding(device.kind).first { $0.deviceIdentity == device.identity }
        let alreadySaved: Float? = { if case .level(let v)? = existing?.original { return v } else { return nil } }()
        let reading = BacklightReading(
            current: device.refusal == nil && device.isPresent ? try? device.read() : nil,
            trusted: device.readIsTrusted,
            sample: samples[device.kind],
            refusal: device.refusal,
            present: device.isPresent
        )
        switch BlackoutPlanner.onClose(reading, panel: panel, alreadySaved: alreadySaved) {
        case .leaveAlone(let why):
            status[device.kind] = panel != nil && why.contains("macOS") ? .leftToMacOS(why) : .notDarkened(why)
        case .unavailable(let why):
            status[device.kind] = .unavailable(why)
        case .cannotSave(let why):
            status[device.kind] = .notDarkened(why)
        case .darken(let save):
            let change = OwnedChange(kind: device.kind, deviceIdentity: device.identity, original: .level(save),
                                     target: .level(0), sessionID: sessionID, bootSessionID: bootSessionID(), createdAt: now())
            let id: UUID
            do {
                id = try journal.recordIntent(change)
            } catch {
                status[device.kind] = .notDarkened("could not journal the saved level")
                return
            }
            do {
                try device.write(0)
                let back = try device.read()
                guard back <= BlackoutPlanner.tolerance else {
                    status[device.kind] = .notDarkened("wrote 0 but it reads \(back)")
                    // Nothing of ours stuck; keep the entry only if it already existed.
                    if existing == nil { try? journal.remove(id) }
                    return
                }
                try journal.markApplied(id)
                status[device.kind] = .darkVerified
            } catch {
                status[device.kind] = .notDarkened("write refused: \(error.localizedDescription)")
                // The write may have landed; the journal keeps the intent so launch reconciliation can tell.
            }
        }
    }

    // MARK: "Dim now and close lid"

    /// Manual darkening for when lid detection is unreliable. Requires the
    /// phone to be showing a live virtual display. Restores by itself if the
    /// lid does not close within `manualDimFallback`. Returns nil on success.
    public func dimNow(virtualDisplayLive: Bool, sessionID: UUID, lidIsClosed: @escaping @MainActor () -> Bool) -> BlackoutRefusal? {
        guard virtualDisplayLive else { return .noLiveVirtualDisplay }
        if devices.first(where: { $0.kind == .displayBrightness })?.refusal != nil { return .controlUnavailable }
        epoch += 1
        let armed = epoch
        for device in devices {
            darken(device, panel: device.kind == .displayBrightness ? PanelContext(builtInOnline: true, builtInAsleep: false) : nil,
                   sessionID: sessionID)
        }
        manualDimActive = true
        publish()
        delay(manualDimFallback) { [weak self] in
            guard let self, self.epoch == armed, self.manualDimActive, !lidIsClosed() else { return }
            self.restoreAll(reason: "lid did not close")
        }
        return nil
    }

    public enum BlackoutRefusal: Error, Equatable, Sendable {
        case noLiveVirtualDisplay
        case controlUnavailable
    }

    // MARK: Open, restore

    /// Lid opened (or a restore was requested from the phone, a Mac shortcut,
    /// quit, or a disconnect while the lid is open). `addressable` is false
    /// while the built-in display is not yet back in the layout.
    public func lidOpened(addressable: Bool) {
        restoreAll(reason: "lid opened", addressable: addressable)
    }

    public func restoreAll(reason: String, addressable: Bool = true) {
        epoch += 1
        manualDimActive = false
        let armed = epoch
        for device in devices {
            for entry in journal.outstanding(device.kind) where entry.deviceIdentity == device.identity {
                restore(entry, on: device, addressable: addressable, epoch: armed)
            }
        }
        publish()
    }

    private func restore(_ entry: OwnedChange, on device: any BuiltInBacklight, addressable: Bool, epoch armed: Int) {
        guard addressable || device.kind == .keyboardBacklight else {
            status[device.kind] = .restorePending
            return
        }
        let current: OwnedValue? = (try? device.read()).map { .level($0) }
        switch Reconciler.decide(entry, current: current, lidClosed: false) {
        case .keep:
            status[device.kind] = .restorePending
        case .drop:
            try? journal.remove(entry.id)
            status[device.kind] = .normal
        case .restore(let original):
            guard case .level(let level) = original else { return }
            do {
                try device.write(level)
            } catch {
                try? journal.markRestoreFailed(entry.id, reason: error.localizedDescription)
                status[device.kind] = .restoreFailed("write refused; use the brightness keys")
                return
            }
            status[device.kind] = .normal
            scheduleRecheck(entry, level: level, device: device, retriesUsed: 0, epoch: armed)
        }
    }

    private func scheduleRecheck(_ entry: OwnedChange, level: Float, device: any BuiltInBacklight, retriesUsed: Int, epoch armed: Int) {
        delay(recheckDelay) { [weak self] in
            guard let self, self.epoch == armed else { return }
            switch BlackoutPlanner.recheck(restored: level, current: try? device.read(), retriesUsed: retriesUsed) {
            case .settled:
                try? self.journal.remove(entry.id)
                self.status[device.kind] = .normal
            case .retry:
                try? device.write(level)
                self.scheduleRecheck(entry, level: level, device: device, retriesUsed: retriesUsed + 1, epoch: armed)
            case .giveUp(let why):
                try? self.journal.markRestoreFailed(entry.id, reason: why)
                self.status[device.kind] = .restoreFailed(why)
            }
            self.publish()
        }
    }

    // MARK: Launch

    /// Reconciles entries left by a crash or quit. Keeps them while the lid is closed.
    public func reconcileAtLaunch(lidClosed: Bool) {
        if lidClosed {
            for device in devices where !journal.outstanding(device.kind).isEmpty { status[device.kind] = .restorePending }
            publish()
            return
        }
        restoreAll(reason: "launch reconciliation")
    }

    /// Outstanding items for the availability controller.
    public func pendingRestorations() -> [PendingRestoration] {
        var items: [PendingRestoration] = []
        for entry in journal.entries where entry.kind != .defaultInputDevice {
            if case .restoreFailed(let why) = entry.phase {
                items.append(.brightnessRestoreFailed(why))
            } else if !items.contains(.brightnessAwaitingLidOpen) {
                items.append(.brightnessAwaitingLidOpen)
            }
        }
        return items
    }

    private func publish() { onStatusChange?(status) }
}
