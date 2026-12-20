#if os(iOS)
@preconcurrency import AVFoundation
import SkydiveAudioCodec
import SkydiveCore
import UIKit

enum MicPermission {
    @MainActor
    static func request(_ done: @escaping @MainActor (Bool) -> Void) {
        let finish: @Sendable (Bool) -> Void = { granted in Task { @MainActor in done(granted) } }
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: finish)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(finish)
        }
    }
}

/// AVAudioSession handling for live voice: playAndRecord + voiceChat with
/// Bluetooth HFP so AirPods can be the microphone, then the owner's chosen
/// input is preferred and the resulting route is read back and verified by
/// `PhoneMicPolicy` (no silent fallback to the iPhone microphone).
enum AudioSessionSetup {
    static let interruptionNotification = AVAudioSession.interruptionNotification
    static let routeChangeNotification = AVAudioSession.routeChangeNotification
    static let mediaServicesResetNotification = AVAudioSession.mediaServicesWereResetNotification
    static let didEnterBackgroundNotification = UIApplication.didEnterBackgroundNotification

    static func activateMicMode(preferredInputUID: String?) throws -> AudioRouteInfo {
        let session = AVAudioSession.sharedInstance()
        var options: AVAudioSession.CategoryOptions = []
        if #available(iOS 26.0, *) {
            options.insert(.allowBluetoothHFP)
        } else {
            options.insert(.allowBluetooth)
        }
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
        // One Opus frame per I/O cycle, so speech leaves the phone steadily. About the iOS
        // default for playback, so it is left in place after the press.
        try? session.setPreferredIOBufferDuration(MicCaptureEngine.ioBufferSeconds)
        try session.setActive(true)
        if let uid = preferredInputUID, let port = session.availableInputs?.first(where: { $0.uid == uid }) {
            try session.setPreferredInput(port)
        }
        return currentRoute()
    }

    /// Back to playback-only so the Mac's sound returns to full quality.
    static func deactivateMicMode() {
        let session = AVAudioSession.sharedInstance()
        try? session.setPreferredInput(nil)
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
    }

    static func availableInputs() -> [MicInputChoice] {
        (AVAudioSession.sharedInstance().availableInputs ?? []).map {
            MicInputChoice(uid: $0.uid, name: $0.portName, kind: PortKind($0.portType))
        }
    }

    static func currentRoute() -> AudioRouteInfo {
        let route = AVAudioSession.sharedInstance().currentRoute
        let input = route.inputs.first
        return AudioRouteInfo(inputUID: input?.uid, inputName: input?.portName, inputKind: input.map { PortKind($0.portType) },
                              outputName: route.outputs.first?.portName)
    }

    static func isInterruptionBegan(_ note: Notification) -> Bool {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return false }
        return type == .began
    }
}

extension PortKind {
    init(_ port: AVAudioSession.Port) {
        switch port {
        case .bluetoothHFP: self = .bluetoothHFP
        case .bluetoothLE: self = .bluetoothLE
        case .builtInMic: self = .builtInMic
        case .headsetMic: self = .headsetMic
        case .usbAudio: self = .usbAudio
        case .carAudio: self = .carAudio
        default: self = .other
        }
    }
}

/// Captures the microphone and sends one press's Opus frames.
///
/// A sink node takes the input each I/O cycle (about 20 ms). An input tap hands audio over in
/// 100 ms blocks, five frames at once, which the Mac's jitter buffer can't smooth over. The
/// realtime callback only copies samples into a preallocated ring and wakes the encode
/// queue; there they become 48 kHz mono 20 ms frames, are encoded and go to the send gate,
/// which sends them from this queue, never the main thread.
final class MicCaptureEngine: @unchecked Sendable {
    static let ioBufferSeconds: TimeInterval = 0.02
    /// The level meter is told every third frame (about 17 times a second), not every frame.
    static let levelEveryFrames = 3

    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "SkydiveRemote.mic.encode", qos: .userInteractive)
    /// A second at 48 kHz: the encode queue is far behind if this fills.
    private let ring = CaptureRing(capacity: 48_000)
    private let wake: DispatchSourceUserDataAdd
    private let accumulator = FrameAccumulator()
    private let encoder: OpusFrameEncoder?
    private let generation: UInt32
    private let gate: MicSendGate
    private let level: @Sendable (Float) -> Void
    private var format: AVAudioFormat?
    private var samples: [Float] = []
    private var sequence: UInt32 = 0
    private var timestamp: UInt64 = 0
    private var levelPeak: Float = 0
    private var levelFrames = 0

    init(generation: UInt32, gate: MicSendGate, level: @escaping @Sendable (Float) -> Void) {
        self.generation = generation
        self.gate = gate
        self.level = level
        encoder = try? OpusFrameEncoder()
        samples.reserveCapacity(ring.capacity)
        wake = DispatchSource.makeUserDataAddSource(queue: queue)
        wake.setEventHandler { [weak self] in self?.drain() }
        wake.activate()
    }

    deinit { wake.cancel() }

    func start() throws {
        guard encoder != nil else { throw OpusCodecError.codecUnavailable }
        let input = engine.inputNode
        let hardware = input.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0, hardware.commonFormat == .pcmFormatFloat32,
              let mono = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: 1) else {
            throw OpusCodecError.conversionFailed("The microphone has no usable audio format")
        }
        format = mono
        let ring = self.ring, wake = self.wake
        // Realtime thread: copy the first channel, wake the encode queue, nothing else.
        let sink = AVAudioSinkNode { _, frameCount, inputData in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            guard let first = buffers.first, let data = first.mData else { return noErr }
            ring.write(data.assumingMemoryBound(to: Float.self), frames: Int(frameCount),
                       stride: Int(max(first.mNumberChannels, 1)))
            wake.add(data: 1)
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: hardware)
        engine.prepare()
        try engine.start()
    }

    /// Stops at once: whatever is still on its way is dropped (the gate is closed too).
    func stop() {
        engine.stop()
        queue.async { [self] in
            ring.reset()
            accumulator.reset()
        }
    }

    /// Stops capturing, then encodes what is still waiting and the last partial frame
    /// (padded with silence), then calls `completion` on the main queue: after every frame
    /// this engine captured has been handed to the gate.
    func finish(_ completion: @escaping @Sendable @MainActor () -> Void) {
        engine.stop()
        queue.async { [self] in
            drain()
            if let last = accumulator.flush() { encode(last) }
            accumulator.reset()
            DispatchQueue.main.async { MainActor.assumeIsolated { completion() } }
        }
    }

    /// Encode queue: everything the realtime callback has copied so far.
    private func drain() {
        guard let format, ring.read(into: &samples) > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let frames = try? accumulator.append(buffer) else { return }
        frames.forEach(encode)
    }

    private func encode(_ frame: [Float]) {
        defer {
            sequence &+= 1
            timestamp &+= UInt64(OpusFormat.frameSamples)
        }
        levelPeak = max(levelPeak, peakLevel(frame))
        levelFrames += 1
        if levelFrames >= Self.levelEveryFrames {
            level(levelPeak)
            levelPeak = 0
            levelFrames = 0
        }
        guard let encoder, let payload = try? encoder.encode(frame),
              let data = try? MicPacket(generation: generation, sequence: sequence, timestamp: timestamp, payload: payload).encoded() else { return }
        gate.offer(data)
    }
}
#endif
