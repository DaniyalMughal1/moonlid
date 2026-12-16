@preconcurrency import AVFoundation
import Foundation

/// Plays a short spoken test phrase into the loopback driver's output, by
/// device UID, through the same output-only path as live speech, so Skydive
/// is checked against exactly what the phone's audio will use. System output
/// and the default input are never touched. The synthesized file is deleted
/// after playback.
public enum LoopbackPhrasePlayer {
    public static let defaultPhrase = "This is a microphone test from your iPhone. Please reply: I can hear you."

    public enum ProofError: Error, LocalizedError {
        case deviceMissing(String)
        case speech(Int32)
        case route(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .deviceMissing(let uid): "No usable loopback device with UID \(uid)."
            case .speech(let code): "Speech synthesis failed (\(code))."
            case .route(let status): "Couldn't route audio to the loopback device (\(status))."
            }
        }
    }

    /// Writes the phrase to a temporary 48 kHz float file with /usr/bin/say.
    public static func synthesize(_ phrase: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-mic-proof-\(UUID().uuidString).caf")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, "--data-format=LEF32@48000", phrase]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0 else { throw ProofError.speech(say.terminationStatus) }
        return url
    }

    /// Reads a file as 48 kHz mono samples (the first channel).
    public static func samples(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: LoopbackOutput.inputSampleRate, channels: 1, interleaved: false)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
        try file.read(into: buffer)
        if file.processingFormat.sampleRate == format.sampleRate, let data = buffer.floatChannelData {
            return Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
        }
        guard let resampler = MonoResampler(from: file.processingFormat.sampleRate, to: format.sampleRate),
              let data = buffer.floatChannelData else { return [] }
        return resampler.process(Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength))))
    }

    /// Plays once, off the main thread; `completion` runs on the main queue.
    public static func play(uid: String, phrase: String = defaultPhrase,
                            completion: @escaping @Sendable (Error?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Error?
            do { try playBlocking(uid: uid, phrase: phrase) ; result = nil } catch { result = error }
            DispatchQueue.main.async { completion(result) }
        }
    }

    public static func playBlocking(uid: String, phrase: String) throws {
        guard CoreAudioDevices.usableLoopback(uid: uid) != nil else { throw ProofError.deviceMissing(uid) }
        let url = try synthesize(phrase)
        defer { try? FileManager.default.removeItem(at: url) }
        try playBlocking(uid: uid, samples: samples(of: url))
    }

    /// Plays 48 kHz mono samples in real time, then waits for the device to take them all.
    public static func playBlocking(uid: String, samples: [Float]) throws {
        let output = try LoopbackOutput(uid: uid)
        defer { output.stop() }
        let chunk = Int(LoopbackOutput.inputSampleRate / 50)
        var index = 0
        try output.start()
        while index < samples.count {
            if output.bufferedSeconds < 0.1 {
                output.write(Array(samples[index..<min(index + chunk, samples.count)]))
                index += chunk
            } else {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        let deadline = Date().addingTimeInterval(2)
        while output.bufferedSeconds > 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        Thread.sleep(forTimeInterval: 0.2)
    }
}
