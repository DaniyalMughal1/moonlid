import Foundation
import XCTest

/// Skydive Remote: live speech showed Live and the meter moved, but Skydive
/// heard nothing. Starting the Mac's player as the press began made macOS
/// move the AirPods from the iPhone to the Mac; the player's engine then
/// followed the new default output away from BlackHole and stopped, while
/// the meter (read from decoded audio) kept moving. The player now writes to
/// BlackHole through its own output-only IOProc (SkydiveKit's
/// LoopbackOutputTests cover that); these check the host's side.
final class SkydiveLiveSpeechRoutingTests: XCTestCase {
    private func host() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Mac/SkydiveHost.swift"), encoding: .utf8)
    }

    /// AirPods switching to the Mac is noticed and explained, never prevented by changing a setting.
    func testHostWatchesForAirPodsSwitchingToTheMac() throws {
        let source = try host()
        XCTAssertTrue(source.contains("DefaultOutputWatcher {"))
        XCTAssertTrue(source.contains("AirPodsHandoff.tookAirPods(defaultOutputIsBluetooth: isBluetooth"))
        XCTAssertTrue(source.contains("problem = AirPodsHandoff.macMessage"))
        XCTAssertTrue(source.contains("airPodsHandoffNote = AirPodsHandoff.phoneMessage"))
        // Nothing here may change a system audio device on the owner's behalf for this.
        XCTAssertFalse(source.contains("kAudioHardwarePropertyDefaultOutputDevice"))
    }

    /// Each press leaves one line of counts (never audio or words) in the log.
    func testEachPressLogsCountsOnly() throws {
        let source = try host()
        XCTAssertTrue(source.contains("skydiveMic: press started generation="))
        // Logged when the gate leaves live by any path (the phone's stop, its
        // end-of-stream packet, the watchdog, a block), not only on the stop
        // message: on the devices the watchdog often ends the press first.
        XCTAssertTrue(source.contains("if let generation = pressGeneration, !gate.state.isLive {"))
        XCTAssertTrue(source.contains("logPressEnded(generation: generation, fallback: gateEndReason)"))
        guard let start = source.range(of: "private func logPressEnded"),
              let end = source.range(of: "private func defaultOutputChanged", range: start.upperBound..<source.endIndex) else {
            return XCTFail("logPressEnded is missing")
        }
        let body = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertFalse(body.contains("payload"))
        XCTAssertFalse(body.contains("transcript"))
    }

    /// The player starts with the first audio, not when the press is announced.
    func testPressStartPreparesButDoesNotPlay() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let player = try String(contentsOf: root.appendingPathComponent("SkydiveKit/Sources/SkydiveMac/LoopbackMicPlayer.swift"), encoding: .utf8)
        guard let start = player.range(of: "public func start() throws {"),
              let end = player.range(of: "public func stop()", range: start.upperBound..<player.endIndex) else {
            return XCTFail("LoopbackMicPlayer.start is missing")
        }
        let body = String(player[start.lowerBound..<end.lowerBound])
        XCTAssertFalse(body.contains("output.start()") || body.contains("prepared.start()"))
        XCTAssertTrue(player.contains("startIfNeeded(output)"))
    }
}
