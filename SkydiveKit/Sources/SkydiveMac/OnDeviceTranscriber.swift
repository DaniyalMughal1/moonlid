import AVFoundation
import Foundation
import Speech
import SkydiveAudioCodec
import SkydiveCore

/// Turns one finished hold-to-talk utterance into text on this Mac, with
/// Apple's speech recognizer in on-device mode only: if this Mac or language
/// can't recognize on-device, it refuses rather than sending audio anywhere.
/// The owner grants Speech Recognition once, when turning Freefall voice on.
@MainActor
public final class OnDeviceTranscriber {
    public enum Availability: Equatable, Sendable {
        case ready
        case needsPermission
        case denied
        case unsupported(String)

        public var message: String {
            switch self {
            case .ready: "Ready · on this Mac"
            case .needsPermission: "Allow Speech Recognition to transcribe on this Mac"
            case .denied: "Speech Recognition is off for this app (System Settings ▸ Privacy & Security)"
            case .unsupported(let why): why
            }
        }
    }

    public let locale: Locale
    private let recognizer: SFSpeechRecognizer?
    public var timeout: Duration = .seconds(30)

    public init(locale: Locale = .current) {
        self.locale = locale
        recognizer = SFSpeechRecognizer(locale: locale)
    }

    public func availability() -> Availability {
        guard let recognizer else { return .unsupported("No speech recognizer for \(locale.identifier)") }
        guard recognizer.supportsOnDeviceRecognition else {
            return .unsupported("\(locale.identifier) can't be transcribed on this Mac without a server; nothing will be sent")
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return recognizer.isAvailable ? .ready : .unsupported("Speech recognition is busy or unavailable right now")
        case .notDetermined: return .needsPermission
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    /// Shows the system prompt (only when the owner asks for it).
    public func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in continuation.resume(returning: status == .authorized) }
        }
    }

    /// Decodes Opus frames (nil = lost, concealed as silence) to 48 kHz mono samples.
    public nonisolated static func decode(_ frames: [Data?]) throws -> [Float] {
        let decoder = try OpusFrameDecoder()
        var samples: [Float] = []
        samples.reserveCapacity(frames.count * OpusFormat.frameSamples)
        for frame in frames {
            if let frame { samples += (try? decoder.decode(frame)) ?? decoder.conceal() } else { samples += decoder.conceal() }
        }
        return samples
    }

    public func transcribe(frames: [Data?]) async throws -> String {
        try await transcribe(samples: Self.decode(frames))
    }

    public func transcribe(samples: [Float]) async throws -> String {
        guard availability() == .ready, let recognizer else { throw AgentError.notReady(availability().message) }
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: OpusFormat.pcm, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw AgentError.rejected("No audio")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.append(buffer)
        request.endAudio()

        let once = ResumeOnce()
        let timeout = self.timeout
        return try await withCheckedThrowingContinuation { continuation in
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    once.run { text.isEmpty ? continuation.resume(throwing: AgentError.rejected("Nothing was heard")) : continuation.resume(returning: text) }
                } else if let error {
                    once.run { continuation.resume(throwing: AgentError.rejected("Couldn't transcribe: \(error.localizedDescription)")) }
                }
            }
            Task {
                try? await Task.sleep(for: timeout)
                once.run {
                    task.cancel()
                    continuation.resume(throwing: AgentError.timeout("Transcription took too long"))
                }
            }
        }
    }
}

/// Runs its block at most once, from any thread.
final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ block: () -> Void) {
        let first = lock.withLock { () -> Bool in
            defer { done = true }
            return !done
        }
        if first { block() }
    }
}
