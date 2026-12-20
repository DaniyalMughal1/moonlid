@preconcurrency import AVFoundation
import Foundation
import SkydiveCore

/// The owner's own alert sounds (the "personal" option in the iPhone's sound
/// settings): one fixed, app-owned file per cue in the app's Library/Sounds,
/// where notification sounds are looked up. A chosen file is decoded and
/// checked by what it actually contains, not its name; long clips are trimmed
/// with a short fade (or refused when very long); the result is always a
/// 44.1 kHz mono 16-bit PCM WAV. Missing or damaged files fall back to the
/// bundled originals. Nothing here accepts a path from a peer or uploads audio.
public struct AlertSoundLibrary: Sendable {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case unreadable
        case tooLarge
        case tooLong(seconds: Double)
        case tooShort
        case silent
        case writeFailed

        public var description: String {
            switch self {
            case .unreadable: "That file isn't audio Moonlid can read."
            case .tooLarge: "That file is too large (10 MB at most)."
            case .tooLong(let seconds): "That clip is \(Int(seconds.rounded())) seconds long. Choose one under \(Int(AlertSoundLibrary.maxSourceSeconds)) seconds."
            case .tooShort: "That clip is too short to hear."
            case .silent: "That clip is silent."
            case .writeFailed: "The sound couldn't be saved."
            }
        }
    }

    public struct Imported: Equatable, Sendable {
        public var seconds: Double
        public var trimmed: Bool
        public var bytes: Int
    }

    public static let maxInputBytes = 10 << 20
    /// Longer sources are refused rather than cut down to an unrelated first few seconds.
    public static let maxSourceSeconds = 30.0
    /// What's kept: an alert cue, not a ringtone (iOS allows up to 30 s).
    public static let maxSeconds = 3.0
    public static let fadeSeconds = 0.03
    public static let sampleRate = 44_100.0

    /// The app's Library/Sounds.
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func customURL(_ cue: AlertCue) -> URL { directory.appendingPathComponent(cue.customFileName) }

    /// A custom sound exists and still reads as the WAV this library wrote.
    public func hasCustom(_ cue: AlertCue) -> Bool {
        let url = customURL(cue)
        guard let file = try? AVAudioFile(forReading: url) else { return false }
        return file.length > 0 && file.fileFormat.sampleRate == Self.sampleRate && file.fileFormat.channelCount == 1
    }

    /// The file name to play or hand to `UNNotificationSound`: the owner's if
    /// chosen and intact, otherwise the bundled original.
    public func fileName(for cue: AlertCue, preferCustom: Bool) -> String {
        preferCustom && hasCustom(cue) ? cue.customFileName : cue.bundledFileName
    }

    /// Converts `source` (a copy the app holds, e.g. from the Files picker) into the cue's slot.
    /// A failed import leaves any previous custom sound as it was.
    @discardableResult
    public func importSound(from source: URL, for cue: AlertCue) throws -> Imported {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(".import-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: temp) }
        let result = try Self.convert(source, to: temp)
        let target = customURL(cue)
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: target)
        }
        return result
    }

    /// Back to the bundled original.
    public func reset(_ cue: AlertCue) {
        try? FileManager.default.removeItem(at: customURL(cue))
    }

    // MARK: Conversion

    public static func convert(_ input: URL, to output: URL) throws -> Imported {
        let size = (try? input.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else { throw Failure.unreadable }
        guard size <= maxInputBytes else { throw Failure.tooLarge }
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: input) } catch { throw Failure.unreadable }
        let source = file.processingFormat
        guard source.sampleRate >= 8_000, source.sampleRate <= 192_000,
              (1...8).contains(source.channelCount), file.length > 0 else { throw Failure.unreadable }
        let seconds = Double(file.length) / source.sampleRate
        guard seconds <= maxSourceSeconds else { throw Failure.tooLong(seconds: seconds) }
        guard seconds >= 0.05 else { throw Failure.tooShort }

        // Read only what's kept (plus a little for the resampler).
        let keepFrames = AVAudioFrameCount(min(Double(file.length), (maxSeconds + 0.1) * source.sampleRate))
        guard let raw = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: keepFrames) else { throw Failure.unreadable }
        do { try file.read(into: raw, frameCount: keepFrames) } catch { throw Failure.unreadable }

        // Mono float at 44.1 kHz.
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: mono) else { throw Failure.unreadable }
        // Several channels are mixed down rather than keeping only the first.
        converter.downmix = true
        let outCapacity = AVAudioFrameCount(Double(raw.frameLength) * sampleRate / source.sampleRate) + 1024
        guard let converted = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: outCapacity) else { throw Failure.unreadable }
        nonisolated(unsafe) var fed = false
        nonisolated(unsafe) let input = raw
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            if fed {
                outStatus.pointee = .endOfStream
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error, error == nil, converted.frameLength > 0, let samples = converted.floatChannelData?[0] else {
            throw Failure.unreadable
        }

        // Trim with a short fade-out; a short fade-in too, so the first sample never clicks.
        let maxFrames = AVAudioFrameCount(maxSeconds * sampleRate)
        let trimmed = seconds > maxSeconds
        if converted.frameLength > maxFrames { converted.frameLength = maxFrames }
        let count = Int(converted.frameLength)
        let fade = min(Int(fadeSeconds * sampleRate), count / 4)
        if fade > 0 {
            for index in 0..<fade {
                let gain = Float(index) / Float(fade)
                samples[index] *= gain
                if trimmed { samples[count - 1 - index] *= gain }
            }
        }
        var peak: Float = 0
        for index in 0..<count {
            samples[index] = max(-1, min(1, samples[index]))
            peak = max(peak, abs(samples[index]))
        }
        guard peak > 0.001 else { throw Failure.silent }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        do {
            try? FileManager.default.removeItem(at: output)
            // Scoped so the file is finished and closed before anyone moves it.
            try writeWAV(converted, to: output, settings: settings)
        } catch {
            throw Failure.writeFailed
        }
        let bytes = (try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Imported(seconds: Double(count) / sampleRate, trimmed: trimmed, bytes: bytes)
    }

    private static func writeWAV(_ buffer: AVAudioPCMBuffer, to url: URL, settings: [String: Any]) throws {
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }
}
