import AppKit
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import os
import SkydiveCore

public enum SkydiveLog {
    public static let power = Logger(subsystem: "SkydiveRemote", category: "power")
    public static let audio = Logger(subsystem: "SkydiveRemote", category: "audio")
    public static let lid = Logger(subsystem: "SkydiveRemote", category: "lid")
}

// MARK: Boot session

public enum BootSession {
    /// `kern.bootsessionuuid`, the same key upstream's closed-lid ownership uses.
    public static func current() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

// MARK: Wall-clock timer

@MainActor
final class DispatchTimerToken: AvailabilityTimerToken {
    let source: DispatchSourceTimer
    init(_ source: DispatchSourceTimer) { self.source = source }
    func cancel() { source.cancel() }
}

/// A wall-clock deadline, so time asleep counts toward a timed hold.
@MainActor
public final class WallClockScheduler: AvailabilityTimerScheduling {
    public init() {}

    public func schedule(at deadline: Date, _ fire: @escaping @MainActor () -> Void) -> any AvailabilityTimerToken {
        let source = DispatchSource.makeTimerSource(queue: .main)
        let wall = DispatchWallTime(timespec: timespec(tv_sec: Int(deadline.timeIntervalSince1970), tv_nsec: 0))
        source.schedule(wallDeadline: wall, leeway: .seconds(1))
        source.setEventHandler { MainActor.assumeIsolated { fire() } }
        source.resume()
        return DispatchTimerToken(source)
    }
}

// MARK: Record store

@MainActor
public final class DefaultsAvailabilityRecordStore: AvailabilityRecordStoring {
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "skydive.availability.activeRecord") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> Result<AvailabilityRecord?, any Error> {
        guard let data = defaults.data(forKey: key) else { return .success(nil) }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return .success(try decoder.decode(AvailabilityRecord.self, from: data))
        } catch {
            return .failure(error)
        }
    }

    public func save(_ record: AvailabilityRecord?) throws {
        guard let record else {
            defaults.removeObject(forKey: key)
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        defaults.set(try encoder.encode(record), forKey: key)
    }
}

// MARK: Power and thermal

public enum PowerSources {
    /// Reads the internal battery and current source (public IOKit power sources API).
    public static func snapshot(thermal: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState) -> PowerSnapshot {
        let level = ThermalLevel(thermal)
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return PowerSnapshot(onExternalPower: nil, hasBattery: false, batteryPercent: nil, thermal: level)
        }
        let providing = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
        let onAC: Bool? = providing.map { $0 == kIOPMACPowerKey }
        var hasBattery = false
        var percent: Int?
        if let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for source in list {
                guard let info = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                      (info[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
                hasBattery = true
                if let current = info[kIOPSCurrentCapacityKey] as? Int, let max = info[kIOPSMaxCapacityKey] as? Int, max > 0 {
                    percent = Int((Double(current) / Double(max) * 100).rounded())
                }
            }
        }
        return PowerSnapshot(onExternalPower: onAC, hasBattery: hasBattery, batteryPercent: percent, thermal: level)
    }
}

extension ThermalLevel {
    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }
}

/// Calls `onChange` on the main actor when the power source, battery level
/// or thermal state changes.
@MainActor
public final class PowerMonitor {
    public var onChange: ((PowerSnapshot) -> Void)?
    public private(set) var snapshot: PowerSnapshot
    private var runLoopSource: CFRunLoopSource?
    private var thermalObserver: NSObjectProtocol?

    public init() {
        snapshot = PowerSources.snapshot()
    }

    public func start() {
        guard runLoopSource == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.refresh() }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            runLoopSource = source
        }
        thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    public func stop() {
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .defaultMode) }
        runLoopSource = nil
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        thermalObserver = nil
    }

    public func refresh() {
        let next = PowerSources.snapshot()
        guard next != snapshot else { return }
        snapshot = next
        onChange?(next)
    }
}

// MARK: Lid

/// The lid as IOPMrootDomain reports it (`AppleClamshellState`), plus
/// whether a real external display is attached. This app's own virtual
/// displays never count as external: a live virtual screen must not stop
/// the physical panel from going dark. Display list changes alone never
/// count as a lid move.
public enum LidReading: Equatable, Sendable {
    case open
    case closed
    case closedAtDesk
    case unavailable
}

@MainActor
public final class LidMonitor {
    public static let debounce: TimeInterval = 2
    public var onChange: ((LidReading) -> Void)?
    /// IDs of this app's virtual displays (excluded from "external").
    public var ownVirtualDisplays: () -> Set<CGDirectDisplayID> = { [] }
    public private(set) var lastDelivered: LidReading = .unavailable

    private var port: IONotificationPortRef?
    private var service: io_service_t = 0
    private var notification: io_object_t = 0
    private var screensObserver: NSObjectProtocol?
    private var pending: DispatchWorkItem?

    public init() {}

    public nonisolated static func readClamshellClosed() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return (value as? Bool) ?? (value as? NSNumber)?.boolValue
    }

    /// A display other than the built-in panel, this app's virtual displays and
    /// macOS's lid-closed stand-in (vendor `kDisplayVendorIDUnknown`).
    public static func externalDisplayAttached(excluding own: Set<CGDirectDisplayID>) -> Bool? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).contains { id in
            CGDisplayIsBuiltin(id) == 0 && !own.contains(id) && CGDisplayVendorNumber(id) != 0x756E_6B6E /* 'unkn' */
        }
    }

    public func read() -> LidReading {
        guard let closed = Self.readClamshellClosed() else { return .unavailable }
        guard closed else { return .open }
        return Self.externalDisplayAttached(excluding: ownVirtualDisplays()) == true ? .closedAtDesk : .closed
    }

    public var isClosed: Bool {
        switch read() {
        case .closed, .closedAtDesk: true
        case .open, .unavailable: false
        }
    }

    public func start() {
        guard port == nil else { return }
        lastDelivered = read()
        service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0, let p = IONotificationPortCreate(kIOMainPortDefault) else {
            SkydiveLog.lid.error("lid monitor: IOPMrootDomain unavailable")
            return
        }
        port = p
        IONotificationPortSetDispatchQueue(p, .main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let kr = IOServiceAddInterestNotification(p, service, kIOGeneralInterest, { context, _, _, _ in
            guard let context else { return }
            let monitor = Unmanaged<LidMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.scheduleCheck() }
        }, context, &notification)
        if kr != KERN_SUCCESS { SkydiveLog.lid.error("lid monitor: interest notification failed \(kr)") }
        // Displays coming and going can change closed vs closed-at-desk; the
        // registry still decides whether the lid moved.
        screensObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleCheck() }
        }
    }

    public func stop() {
        pending?.cancel()
        if notification != 0 { IOObjectRelease(notification) }
        if service != 0 { IOObjectRelease(service) }
        if let port { IONotificationPortDestroy(port) }
        if let screensObserver { NotificationCenter.default.removeObserver(screensObserver) }
        notification = 0
        service = 0
        port = nil
        screensObserver = nil
    }

    /// Delivers a change only if it is still the same after the debounce.
    private func scheduleCheck() {
        pending?.cancel()
        let first = read()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = self.read()
                guard now == first, now != self.lastDelivered else { return }
                self.lastDelivered = now
                self.onChange?(now)
            }
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounce, execute: item)
    }
}

// MARK: Heartbeat

/// Writes a heartbeat for the independent recovery agent while it runs (`start`, `pause`).
@MainActor
public final class HostHeartbeatWriter {
    public struct Details: Sendable {
        public var availability: HeartbeatAvailability?
        public var sleepDisabledByHost: Bool?
        public var relaunchAfterCrash: Bool?
        public init(availability: HeartbeatAvailability?, sleepDisabledByHost: Bool?, relaunchAfterCrash: Bool? = nil) {
            self.availability = availability
            self.sleepDisabledByHost = sleepDisabledByHost
            self.relaunchAfterCrash = relaunchAfterCrash
        }
    }

    public let fileURL: URL
    private var timer: Timer?
    private var paused = false
    private let sessionID: () -> UUID?
    private let details: () -> Details

    public init(fileURL: URL = HostHeartbeatWriter.defaultURL(), sessionID: @escaping () -> UUID?,
                details: @escaping () -> Details = { Details(availability: nil, sleepDisabledByHost: nil) }) {
        self.fileURL = fileURL
        self.sessionID = sessionID
        self.details = details
    }

    /// Write now (after a change the agent should see before the next beat).
    public func beatNow() {
        guard timer != nil else { return }
        beat(cleanExit: false)
    }

    public static func defaultURL() -> URL {
        OwnedChangeJournal.defaultURL().deletingLastPathComponent().appendingPathComponent("host-heartbeat.json")
    }

    public func start() {
        guard timer == nil else { return }
        paused = false
        beat(cleanExit: false)
        timer = Timer.scheduledTimer(withTimeInterval: HostHealthPolicy.beatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.beat(cleanExit: false) }
        }
    }

    /// Nothing is watching (the recovery helper is off): one beat that reads like a clean quit,
    /// so a helper switched on later leaves this running app alone, then no more writes.
    /// `start` resumes.
    public func pause() {
        timer?.invalidate()
        timer = nil
        guard !paused else { return }
        paused = true
        beat(cleanExit: true)
    }

    /// Clean quit after everything owned was restored.
    public func stopClean() {
        timer?.invalidate()
        timer = nil
        beat(cleanExit: true)
    }

    private func beat(cleanExit: Bool) {
        let details = details()
        let beat = HostHeartbeat(pid: ProcessInfo.processInfo.processIdentifier, bootSessionID: BootSession.current(),
                                 sessionID: sessionID(), beatAt: Date(), cleanExit: cleanExit,
                                 hostPath: Bundle.main.executablePath,
                                 availability: details.availability, sleepDisabledByHost: details.sleepDisabledByHost,
                                 relaunchAfterCrash: details.relaunchAfterCrash)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(beat) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? data.write(to: fileURL, options: .atomic)
    }
}
