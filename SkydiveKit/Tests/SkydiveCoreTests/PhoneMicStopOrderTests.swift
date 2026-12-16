import Foundation
import Testing

/// On the devices, deactivating the iPhone's Bluetooth (HFP) audio session
/// on release blocked for about 0.6 s, and the phone told the Mac only
/// afterwards, so the Mac's 0.6 s watchdog ended every longer press itself.
/// The phone now sends end-of-stream and its stop before tearing down.
struct PhoneMicStopOrderTests {
    @Test func releaseTellsTheMacBeforeTearingDownTheAudioSession() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/SkydivePhone/PhoneMicStreamer.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "public func stop(_ reason: PhoneMicStop) {"))
        let body = source[start.upperBound...]
        let eos = try #require(body.range(of: "endOfStream: true"))
        let control = try #require(body.range(of: "sendControl(.stop("))
        let teardown = try #require(body.range(of: "AudioSessionSetup.deactivateMicMode()"))
        #expect(eos.lowerBound < control.lowerBound)
        #expect(control.lowerBound < teardown.lowerBound)
    }
}
