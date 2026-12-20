@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import SkydiveAudioCodec
@testable import SkydiveCore

/// The personal-sound option: import, invalid files, replacement, deletion,
/// reset and fallback, in a throwaway Library/Sounds. Inputs are generated here.
struct AlertSoundLibraryTests {
    private let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("alert-sounds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private var library: AlertSoundLibrary { AlertSoundLibrary(directory: root.appendingPathComponent("Library/Sounds")) }

    /// A tone file in any format AVFoundation writes.
    private func tone(_ name: String, seconds: Double, rate: Double = 48_000, channels: AVAudioChannelCount = 2,
                      amplitude: Float = 0.4, settings extra: [String: Any] = [:]) throws -> URL {
        let url = root.appendingPathComponent(name)
        var settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                       AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 32,
                                       AVLinearPCMIsFloatKey: true]
        for (key, value) in extra { settings[key] = value }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false)!
        let frames = AVAudioFrameCount(seconds * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<Int(channels) {
            let data = buffer.floatChannelData![channel]
            for index in 0..<Int(frames) { data[index] = amplitude * sinf(Float(index) * 2 * .pi * 880 / Float(rate)) }
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
        }
        return url
    }

    private func readBack(_ url: URL) throws -> (format: AVAudioFormat, seconds: Double, settings: [String: Any]) {
        let file = try AVAudioFile(forReading: url)
        return (file.fileFormat, Double(file.length) / file.fileFormat.sampleRate, file.fileFormat.settings)
    }

    @Test func importConvertsToNotificationPCM() throws {
        let source = try tone("stereo48k.wav", seconds: 0.6)
        let result = try library.importSound(from: source, for: .needsYou)
        #expect(!result.trimmed)
        #expect(abs(result.seconds - 0.6) < 0.01)
        let back = try readBack(library.customURL(.needsYou))
        #expect(back.format.sampleRate == 44_100)
        #expect(back.format.channelCount == 1)
        #expect(back.settings[AVLinearPCMBitDepthKey] as? Int == 16)
        #expect(back.settings[AVLinearPCMIsFloatKey] as? Bool == false)
        #expect(library.customURL(.needsYou).lastPathComponent == "Moonlid-Custom-Needs-You.wav")
        #expect(library.fileName(for: .needsYou, preferCustom: true) == "Moonlid-Custom-Needs-You.wav")
        #expect(library.fileName(for: .ready, preferCustom: true) == "Moonlid-Ready.wav", "no custom ready yet")
    }

    @Test func compressedAndOtherRatesImport() throws {
        let aac = try tone("clip.m4a", seconds: 1.0, rate: 44_100, channels: 1,
                           settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: 96_000])
        let result = try library.importSound(from: aac, for: .ready)
        #expect(result.seconds > 0.9 && result.seconds < 1.1)
        let low = try tone("low.aiff", seconds: 0.5, rate: 22_050, channels: 1)
        #expect(try library.importSound(from: low, for: .needsYou).seconds > 0.45)
    }

    @Test func longClipsAreTrimmedWithAFadeAndVeryLongOnesRefused() throws {
        let long = try tone("long.wav", seconds: 8)
        let result = try library.importSound(from: long, for: .needsYou)
        #expect(result.trimmed)
        #expect(abs(result.seconds - AlertSoundLibrary.maxSeconds) < 0.001)
        let file = try AVAudioFile(forReading: library.customURL(.needsYou))
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let last = buffer.floatChannelData![0][Int(buffer.frameLength) - 1]
        #expect(abs(last) < 0.01, "faded out, no click")

        let tooLong = try tone("tooLong.wav", seconds: 31, rate: 8_000, channels: 1)
        #expect(throws: AlertSoundLibrary.Failure.self) { try library.importSound(from: tooLong, for: .ready) }
    }

    @Test func invalidFilesAreRefusedAndKeepThePreviousSound() throws {
        let good = try tone("good.wav", seconds: 0.5)
        try library.importSound(from: good, for: .needsYou)
        let before = try Data(contentsOf: library.customURL(.needsYou))

        let text = root.appendingPathComponent("notes.wav")
        try Data("this is not audio".utf8).write(to: text)
        #expect(throws: AlertSoundLibrary.Failure.unreadable) { try library.importSound(from: text, for: .needsYou) }
        let empty = root.appendingPathComponent("empty.wav")
        try Data().write(to: empty)
        #expect(throws: AlertSoundLibrary.Failure.unreadable) { try library.importSound(from: empty, for: .needsYou) }
        let silent = try tone("silent.wav", seconds: 0.5, amplitude: 0)
        #expect(throws: AlertSoundLibrary.Failure.silent) { try library.importSound(from: silent, for: .needsYou) }
        let blip = try tone("blip.wav", seconds: 0.01)
        #expect(throws: AlertSoundLibrary.Failure.tooShort) { try library.importSound(from: blip, for: .needsYou) }

        #expect(try Data(contentsOf: library.customURL(.needsYou)) == before)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: library.directory.path).filter { $0.hasPrefix(".import") }
        #expect(leftovers.isEmpty)
    }

    @Test func replacementDeletionResetAndFallback() throws {
        try library.importSound(from: try tone("a.wav", seconds: 0.4), for: .ready)
        let first = try Data(contentsOf: library.customURL(.ready))
        try library.importSound(from: try tone("b.wav", seconds: 0.9), for: .ready)
        #expect(try Data(contentsOf: library.customURL(.ready)) != first, "replaced in place")
        #expect(library.fileName(for: .ready, preferCustom: false) == "Moonlid-Ready.wav", "custom off: original")

        // Deleted behind the app's back (or damaged): the original plays.
        try FileManager.default.removeItem(at: library.customURL(.ready))
        #expect(!library.hasCustom(.ready))
        #expect(library.fileName(for: .ready, preferCustom: true) == "Moonlid-Ready.wav")
        try Data("garbage".utf8).write(to: library.customURL(.ready))
        #expect(library.fileName(for: .ready, preferCustom: true) == "Moonlid-Ready.wav")

        try library.importSound(from: try tone("c.wav", seconds: 0.4), for: .ready)
        library.reset(.ready)
        #expect(!FileManager.default.fileExists(atPath: library.customURL(.ready).path))
        #expect(library.fileName(for: .ready, preferCustom: true) == "Moonlid-Ready.wav")
    }
}
