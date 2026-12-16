@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import os

/// What the device's IO thread consumed. Counts only: no audio is kept.
public struct LoopbackOutputStats: Equatable, Sendable {
    public var callbacks = 0
    /// Frames that carried queued audio.
    public var framesPlayed = 0
    /// Frames written as silence because nothing was queued.
    public var framesPadded = 0
    /// Queued frames dropped because the queue was full (stale speech is worse than a gap).
    public var framesDropped = 0

    public init() {}

    public static func - (lhs: Self, rhs: Self) -> Self {
        var out = Self()
        out.callbacks = lhs.callbacks - rhs.callbacks
        out.framesPlayed = lhs.framesPlayed - rhs.framesPlayed
        out.framesPadded = lhs.framesPadded - rhs.framesPadded
        out.framesDropped = lhs.framesDropped - rhs.framesDropped
        return out
    }
}

/// Mono Float32 samples waiting for the device's IO thread, in the device's
/// sample rate. Lock-protected; the IO thread only copies out of
/// preallocated storage.
final class LoopbackRing: @unchecked Sendable {
    private var storage: [Float]
    private var readIndex = 0
    private var count = 0
    private var peak: Float = 0
    private var stats = LoopbackOutputStats()
    private let lock = OSAllocatedUnfairLock()

    init(capacity: Int) { storage = [Float](repeating: 0, count: max(capacity, 1)) }

    var buffered: Int { lock.withLock { count } }

    func write(_ samples: [Float]) {
        lock.withLock {
            for sample in samples {
                if count == storage.count {
                    readIndex = (readIndex + 1) % storage.count
                    count -= 1
                    stats.framesDropped += 1
                }
                storage[(readIndex + count) % storage.count] = sample
                count += 1
            }
        }
    }

    /// Fills one IO cycle's buffers: each frame's sample goes to every channel
    /// of every buffer, interleaved or not; missing audio is silence.
    func fill(_ list: UnsafeMutableAudioBufferListPointer) {
        let frames = list.map { buffer -> Int in
            let channels = Int(max(buffer.mNumberChannels, 1))
            return Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
        }.max() ?? 0
        lock.withLockUnchecked {
            let available = min(frames, count)
            for buffer in list {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let channels = Int(max(buffer.mNumberChannels, 1))
                let bufferFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
                for frame in 0..<bufferFrames {
                    let sample = frame < available ? storage[(readIndex + frame) % storage.count] : 0
                    for channel in 0..<channels { data[frame * channels + channel] = sample }
                }
            }
            for frame in 0..<available { peak = max(peak, abs(storage[(readIndex + frame) % storage.count])) }
            readIndex = (readIndex + available) % storage.count
            count -= available
            stats.callbacks += 1
            stats.framesPlayed += available
            stats.framesPadded += frames - available
        }
    }

    /// The loudest sample the device consumed since the last call.
    func takePeak() -> Float {
        lock.withLock {
            defer { peak = 0 }
            return peak
        }
    }

    func snapshot() -> LoopbackOutputStats { lock.withLock { stats } }

    func clear() {
        lock.withLock {
            readIndex = 0
            count = 0
            peak = 0
        }
    }
}

/// Streaming sample-rate conversion of mono Float32, kept across calls.
public final class MonoResampler {
    private let converter: AVAudioConverter
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    public let ratio: Double

    public init?(from inputRate: Double, to outputRate: Double) {
        guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.input = input
        self.output = output
        self.converter = converter
        ratio = outputRate / inputRate
    }

    public func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty,
              let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)),
              let target = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(Double(samples.count) * ratio + 64))
        else { return [] }
        source.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = source
        var error: NSError?
        let status = converter.convert(to: target, error: &error) { _, outStatus in
            if let next = pending {
                pending = nil
                outStatus.pointee = .haveData
                return next
            }
            outStatus.pointee = .noDataNow
            return nil
        }
        guard status != .error else { return [] }
        return Array(UnsafeBufferPointer(start: target.floatChannelData![0], count: Int(target.frameLength)))
    }

    public func reset() { converter.reset() }
}

/// Writes mono audio into one Core Audio device's output, by device ID,
/// through its own HAL IOProc with the device's input switched off.
///
/// It never follows the system's default output: if macOS moves the default
/// output elsewhere (AirPods switching to this Mac, for example), this keeps
/// writing to the loopback device. Output only, so nothing is recorded and
/// macOS doesn't ask for microphone access. Samples arrive at 48 kHz and are
/// converted to the device's rate when it differs.
public final class LoopbackOutput: @unchecked Sendable {
    public enum OutputError: Error, Equatable, LocalizedError {
        case deviceMissing(String)
        case unsupportedFormat(String)
        case coreAudio(String, OSStatus)

        public var errorDescription: String? {
            switch self {
            case .deviceMissing(let uid): "Loopback device \(uid) isn't available."
            case .unsupportedFormat(let why): "The loopback device uses a format this app can't write (\(why))."
            case .coreAudio(let step, let status): "Couldn't \(step) on the loopback device (\(status))."
            }
        }
    }

    public static let inputSampleRate: Double = 48_000

    public let device: AudioDevice
    public let sampleRate: Double
    let ring: LoopbackRing
    private var procID: AudioDeviceIOProcID?
    private let resampler: MonoResampler?
    private let running = OSAllocatedUnfairLock(initialState: false)
    private let changed = OSAllocatedUnfairLock(initialState: false)
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    public init(uid: String, bufferSeconds: Double = 0.5) throws {
        guard let device = CoreAudioDevices.usableLoopback(uid: uid) else { throw OutputError.deviceMissing(uid) }
        guard let format = CoreAudioDevices.outputFormat(device.id) else { throw OutputError.unsupportedFormat("no output stream") }
        guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else {
            throw OutputError.unsupportedFormat("needs 32-bit float, has \(format.mBitsPerChannel)-bit flags \(format.mFormatFlags)")
        }
        let rate = format.mSampleRate > 0 ? format.mSampleRate : (CoreAudioDevices.nominalSampleRate(device.id) ?? Self.inputSampleRate)
        self.device = device
        sampleRate = rate
        resampler = rate == Self.inputSampleRate ? nil : MonoResampler(from: Self.inputSampleRate, to: rate)
        if rate != Self.inputSampleRate, resampler == nil { throw OutputError.unsupportedFormat("can't convert to \(Int(rate)) Hz") }
        let ring = LoopbackRing(capacity: Int(rate * bufferSeconds))
        self.ring = ring

        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device.id, nil) { _, _, _, outData, _ in
            ring.fill(UnsafeMutableAudioBufferListPointer(outData))
        }
        guard status == noErr, let proc else { throw OutputError.coreAudio("create an output", status) }
        procID = proc
        let usage = CoreAudioDevices.switchOffStreams(device: device.id, proc: proc, scope: kAudioObjectPropertyScopeInput)
        guard usage == noErr else {
            AudioDeviceDestroyIOProcID(device.id, proc)
            procID = nil
            throw OutputError.coreAudio("make the output output-only", usage)
        }
        watch(kAudioDevicePropertyNominalSampleRate)
        watch(kAudioDevicePropertyDeviceIsAlive)
        watch(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
    }

    deinit {
        stop()
        for (address, block) in listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(device.id, &address, nil, block)
        }
        if let procID { AudioDeviceDestroyIOProcID(device.id, procID) }
    }

    public var isRunning: Bool { running.withLock { $0 } }

    /// The device's rate, channel layout or presence changed: build a new output.
    public var needsRebuild: Bool { changed.withLock { $0 } }

    public func start() throws {
        try running.withLock { isRunning in
            guard !isRunning, let procID else { return }
            let status = AudioDeviceStart(device.id, procID)
            guard status == noErr else { throw OutputError.coreAudio("start playing", status) }
            isRunning = true
        }
    }

    public func stop() {
        running.withLock { isRunning in
            guard isRunning, let procID else { return }
            AudioDeviceStop(device.id, procID)
            isRunning = false
        }
    }

    /// Queues 48 kHz mono samples. Call from one queue.
    public func write(_ samples: [Float]) {
        ring.write(resampler?.process(samples) ?? samples)
    }

    public var bufferedSeconds: Double { Double(ring.buffered) / sampleRate }

    /// How long one IO cycle of the device lasts.
    public var cycleSeconds: Double { Double(CoreAudioDevices.bufferFrameSize(device.id) ?? 512) / sampleRate }

    public func takePeak() -> Float { ring.takePeak() }

    public func stats() -> LoopbackOutputStats { ring.snapshot() }

    /// Drops whatever is queued.
    public func clear() {
        ring.clear()
        resampler?.reset()
    }

    private func watch(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        let changed = self.changed
        let block: AudioObjectPropertyListenerBlock = { _, _ in changed.withLock { $0 = true } }
        if AudioObjectAddPropertyListenerBlock(device.id, &address, nil, block) == noErr {
            listeners.append((address, block))
        }
    }
}

/// Watches the Mac's default output device. Used to notice AirPods switching
/// to this Mac while the phone is talking.
public final class DefaultOutputWatcher: @unchecked Sendable {
    private var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private var block: AudioObjectPropertyListenerBlock?

    /// `onChange` runs on the main queue with whether the new default output is Bluetooth.
    public init(onChange: @escaping @Sendable (_ isBluetooth: Bool) -> Void) {
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            let isBluetooth = CoreAudioDevices.defaultOutput().map { CoreAudioDevices.isBluetooth($0.id) } ?? false
            onChange(isBluetooth)
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener) == noErr {
            block = listener
        }
    }

    deinit {
        if let block { AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block) }
    }
}
