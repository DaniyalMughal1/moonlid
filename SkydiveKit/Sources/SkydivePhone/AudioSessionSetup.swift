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

/// Taps the input node, converts to 48 kHz mono 20 ms frames, encodes Opus,
/// frames `MicPacket`s. Runs on its own serial queue.
final class MicCaptureEngine: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "SkydiveRemote.mic.encode", qos: .userInteractive)
    private let accumulator = FrameAccumulator()
    private let encoder: OpusFrameEncoder?
    private let generation: UInt32
    private var sequence: UInt32 = 0
    private var timestamp: UInt64 = 0
    private let emit: @Sendable (Data, Float) -> Void

    init(generation: UInt32, emit: @escaping @Sendable (Data, Float) -> Void) {
        self.generation = generation
        self.emit = emit
        encoder = try? OpusFrameEncoder()
    }

    func start() throws {
        guard encoder != nil else { throw OpusCodecError.codecUnavailable }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 960, format: format) { [weak self] buffer, _ in
            guard let self, let copy = buffer.copy() as? AVAudioPCMBuffer else { return }
            self.queue.async { self.process(copy) }
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        queue.async { [accumulator] in accumulator.reset() }
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard let encoder, let frames = try? accumulator.append(buffer) else { return }
        for frame in frames {
            defer {
                sequence &+= 1
                timestamp &+= UInt64(OpusFormat.frameSamples)
            }
            guard let payload = try? encoder.encode(frame),
                  let data = try? MicPacket(generation: generation, sequence: sequence, timestamp: timestamp, payload: payload).encoded() else { continue }
            emit(data, peakLevel(frame))
        }
    }
}
#endif
