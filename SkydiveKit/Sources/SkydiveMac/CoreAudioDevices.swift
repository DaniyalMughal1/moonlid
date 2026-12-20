import CoreAudio
import Foundation
import SkydiveCore

public struct AudioDevice: Equatable, Sendable, Identifiable {
    public var id: AudioDeviceID
    public var uid: String
    public var name: String
    public var inputChannels: Int
    public var outputChannels: Int

    public init(id: AudioDeviceID, uid: String, name: String, inputChannels: Int, outputChannels: Int) {
        self.id = id
        self.uid = uid
        self.name = name
        self.inputChannels = inputChannels
        self.outputChannels = outputChannels
    }
}

public enum CoreAudioDevices {
    /// BlackHole 2ch's device UID. The owner can pick another loopback device by UID.
    public static let blackHole2chUID = "BlackHole2ch_UID"

    public static func all() -> [AudioDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(device)
    }

    public static func device(_ id: AudioDeviceID) -> AudioDevice? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
        return AudioDevice(id: id, uid: uid, name: name, inputChannels: channels(id, scope: kAudioObjectPropertyScopeInput),
                           outputChannels: channels(id, scope: kAudioObjectPropertyScopeOutput))
    }

    public static func device(uid: String) -> AudioDevice? {
        all().first { $0.uid == uid }
    }

    /// A loopback device must both accept output (we play into it) and offer input (Skydive listens to it).
    public static func usableLoopback(uid: String) -> AudioDevice? {
        guard let device = device(uid: uid), device.inputChannels >= 1, device.outputChannels >= 1 else { return nil }
        return device
    }

    public static func defaultInput() -> AudioDevice? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return device(id)
    }

    public static func defaultOutput() -> AudioDevice? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return device(id)
    }

    /// Bluetooth or Bluetooth LE (AirPods and other headsets).
    public static func isBluetooth(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    public static func nominalSampleRate(_ id: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr, rate > 0 else { return nil }
        return rate
    }

    /// Frames per IO cycle (how much the device takes at once).
    public static func bufferFrameSize(_ id: AudioDeviceID) -> Int? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var frames = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &frames) == noErr, frames > 0 else { return nil }
        return Int(frames)
    }

    /// The format of the device's first output stream, as an IOProc sees it.
    public static func outputFormat(_ id: AudioDeviceID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioStreamID>.size) else { return nil }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &streams) == noErr, let first = streams.first else { return nil }
        var formatAddress = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                       mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(first, &formatAddress, 0, nil, &formatSize, &format) == noErr else { return nil }
        return format
    }

    /// Turns one IOProc's input or output streams off, so it only writes or only reads.
    public static func switchOffStreams(device id: AudioDeviceID, proc: AudioDeviceIOProcID, scope: AudioObjectPropertyScope) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyIOProcStreamUsage, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size)
        guard status == noErr else { return status }
        let headerSize = MemoryLayout<AudioHardwareIOProcStreamUsage>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: max(Int(size), headerSize),
                                                   alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw)
        guard status == noErr else { return status }
        let streams = Int(usage.pointee.mNumberStreams)
        guard streams > 0 else { return noErr }
        let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) ?? 8
        let flags = (raw + offset).bindMemory(to: UInt32.self, capacity: streams)
        for index in 0..<streams { flags[index] = 0 }
        return AudioObjectSetPropertyData(id, &address, 0, nil, size, raw)
    }

    @discardableResult
    static func setDefaultInput(_ id: AudioDeviceID) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &value)
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func channels(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// Temporarily makes the loopback device the Mac's default input, only on
/// the owner's explicit request, for when Skydive offers no input picker.
/// The previous default is journaled first and restored on demand, at quit
/// and at launch reconciliation. Any mic-enabled app that follows the
/// default input will hear the phone's audio while this is on.
@MainActor
public final class DefaultInputSwitcher {
    public static let identity = "system-default-input"
    public static let exposureWarning = "While the loopback device is the default input, any app that uses the default microphone hears what you say into the phone."

    private let journal: OwnedChangeJournal
    private let bootSessionID: () -> String

    public init(journal: OwnedChangeJournal, bootSessionID: @escaping () -> String = BootSession.current) {
        self.journal = journal
        self.bootSessionID = bootSessionID
    }

    public var isSwitchedByThisApp: Bool { !journal.outstanding(.defaultInputDevice).isEmpty }

    public enum SwitchError: Error, Equatable, LocalizedError {
        case loopbackMissing
        case noCurrentDefault
        case journalFailed
        case refused(OSStatus)
        case notVerified

        public var errorDescription: String? {
            switch self {
            case .loopbackMissing: "The loopback device isn't installed."
            case .noCurrentDefault: "The current default input can't be read, so it couldn't be put back."
            case .journalFailed: "Couldn't record the current default input; nothing was changed."
            case .refused(let status): "macOS refused the change (\(status))."
            case .notVerified: "The change didn't read back."
            }
        }
    }

    public func switchToLoopback(uid: String, sessionID: UUID) throws(SwitchError) {
        guard let loopback = CoreAudioDevices.usableLoopback(uid: uid) else { throw .loopbackMissing }
        guard let current = CoreAudioDevices.defaultInput() else { throw .noCurrentDefault }
        if current.uid == loopback.uid { return }
        let change = OwnedChange(kind: .defaultInputDevice, deviceIdentity: Self.identity, original: .deviceUID(current.uid),
                                 target: .deviceUID(loopback.uid), sessionID: sessionID, bootSessionID: bootSessionID(), createdAt: Date())
        let id: UUID
        do { id = try journal.recordIntent(change) } catch { throw .journalFailed }
        let status = CoreAudioDevices.setDefaultInput(loopback.id)
        guard status == noErr else { throw .refused(status) }
        guard CoreAudioDevices.defaultInput()?.uid == loopback.uid else { throw .notVerified }
        try? journal.markApplied(id)
    }

    /// Restores the previous default input if it is still ours to restore.
    /// Returns pending items for the availability controller.
    @discardableResult
    public func restore() -> [PendingRestoration] {
        var pending: [PendingRestoration] = []
        for entry in journal.outstanding(.defaultInputDevice) {
            let current = CoreAudioDevices.defaultInput().map { OwnedValue.deviceUID($0.uid) }
            switch Reconciler.decide(entry, current: current, lidClosed: false) {
            case .drop:
                try? journal.remove(entry.id)
            case .keep(let why):
                pending.append(.defaultInputNotRestored(why))
            case .restore(let original):
                guard case .deviceUID(let uid) = original else { continue }
                guard let device = CoreAudioDevices.device(uid: uid), device.inputChannels > 0 else {
                    // The original device is gone (AirPods away, USB unplugged). macOS picks a default itself.
                    try? journal.markRestoreFailed(entry.id, reason: "previous microphone not connected")
                    pending.append(.defaultInputNotRestored("previous microphone not connected; pick one in Sound settings"))
                    continue
                }
                if CoreAudioDevices.setDefaultInput(device.id) == noErr, CoreAudioDevices.defaultInput()?.uid == uid {
                    try? journal.remove(entry.id)
                } else {
                    try? journal.markRestoreFailed(entry.id, reason: "macOS refused")
                    pending.append(.defaultInputNotRestored("macOS refused; pick it in Sound settings"))
                }
            }
        }
        return pending
    }
}

// MARK: Scoped input borrowing (live backend)

extension CoreAudioDevices {
    public static func isBuiltIn(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBuiltIn
    }
}

/// Core Audio behind `InputBorrower`: reads and sets only
/// `kAudioHardwarePropertyDefaultInputDevice` (never the output), and
/// reports changes from a property listener registered before any write.
@MainActor
public final class CoreAudioInputBackend: DefaultInputBackend {
    public var onDefaultInputChanged: (@MainActor () -> Void)?
    private var listener: AudioObjectPropertyListenerBlock?
    private var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)

    public init() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.onDefaultInputChanged?() }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block) == noErr {
            listener = block
        }
    }

    isolated deinit {
        if let listener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener)
        }
    }

    public func currentDefaultInputUID() -> String? { CoreAudioDevices.defaultInput()?.uid }

    public func inputDevices() -> [InputDeviceInfo] {
        CoreAudioDevices.all().filter { $0.inputChannels > 0 }
            .map { InputDeviceInfo(uid: $0.uid, name: $0.name, isBuiltIn: CoreAudioDevices.isBuiltIn($0.id)) }
    }

    public func requestDefaultInput(uid: String) -> Bool {
        guard let device = CoreAudioDevices.device(uid: uid), device.inputChannels > 0 else { return false }
        return CoreAudioDevices.setDefaultInput(device.id) == noErr
    }
}

/// Sub-second one-shot timers on the main queue (monotonic: verification deadlines).
@MainActor
public final class MainQueueDelays: ShortDelayScheduling {
    public init() {}
    public func after(_ seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> any AvailabilityTimerToken {
        let token = MainQueueDelayToken()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated { if !token.cancelled { fire() } }
        }
        return token
    }
}

@MainActor
final class MainQueueDelayToken: AvailabilityTimerToken {
    var cancelled = false
    nonisolated func cancel() { MainActor.assumeIsolated { cancelled = true } }
}
