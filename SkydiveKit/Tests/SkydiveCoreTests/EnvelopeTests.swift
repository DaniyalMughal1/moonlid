import Foundation
import Testing
@testable import SkydiveCore

/// The JSON that actually crosses MeowDisplay's control channel: it goes
/// through JSONSerialization on both ends, so round-trip through it here.
private func overTheWire(_ message: [String: Any]) throws -> [String: Any] {
    let data = try JSONSerialization.data(withJSONObject: message)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

struct EnvelopeTests {
    @Test func controlRoundTripsThroughJSONSerialization() throws {
        let since = Date(timeIntervalSince1970: 1_765_800_000.123)
        let status = PowerStatusMessage(
            mode: .timed, since: since, deadline: since.addingTimeInterval(1800), pending: [],
            power: PowerSnapshot(onExternalPower: true, hasBattery: true, batteryPercent: 80, thermal: .nominal),
            sleep: SleepStateReport(idleHoldActive: true, closedLid: .disabledByThisApp, lidClosed: true),
            panel: "Dark (set by this app)", keyboard: "Normal", display: "Virtual display live",
            streaming: "Connected: iPhone", mic: "Ready", lastEnd: nil)
        for control: SkydiveControl in [
            .hello(SkydiveHello(features: .all)),
            .powerStatus(status),
            .availability(.endAvailability(requestID: UUID())),
            .availability(.statusRefresh),
            .micControl(.start(generation: 7, mode: .holdToTalk)),
            .micControl(.stop(generation: 7, reason: .routeChanged)),
            .micStatus(MacMicStatusMessage(ready: true, live: false, detail: "Ready", level: 0.25)),
            .requestResult(requestID: UUID(), ok: false, detail: "Availability is not on."),
        ] {
            let message = try #require(SkydiveEnvelope.wrap(control))
            #expect(message["type"] as? String == "skydive")
            #expect(SkydiveEnvelope.unwrap(try overTheWire(message)) == control)
        }
    }

    @Test func unwrapRejectsOtherTypesAndJunk() {
        #expect(SkydiveEnvelope.unwrap(["type": "keyboard", "m": ["hello": [:]]]) == nil)
        #expect(SkydiveEnvelope.unwrap(["type": "skydive"]) == nil)
        #expect(SkydiveEnvelope.unwrap(["type": "skydive", "m": "not an object"]) == nil)
        #expect(SkydiveEnvelope.unwrap(["type": "skydive", "m": ["unknownCase": [:]]]) == nil)
    }

    @Test func micPacketRoundTrips() throws {
        let packet = MicPacket(generation: 3, sequence: 41, timestamp: 123_456, payload: Data(repeating: 0xAB, count: 89))
        let message = try #require(SkydiveEnvelope.micMessage(packet))
        #expect(SkydiveEnvelope.micPacket(try overTheWire(message)) == packet)
        let encoded = try packet.encoded()
        #expect(SkydiveEnvelope.micPacket(SkydiveEnvelope.micMessage(encoded: encoded)) == packet)
    }

    @Test func micPacketRejectsOversizedAndInvalidFields() {
        let huge = String(repeating: "A", count: SkydiveEnvelope.maxMicField + 4)
        #expect(SkydiveEnvelope.micPacket(["type": "skydiveMic", "p": huge]) == nil)
        #expect(SkydiveEnvelope.micPacket(["type": "skydiveMic", "p": "%%%"]) == nil)
        #expect(SkydiveEnvelope.micPacket(["type": "skydive", "p": "AAAA"]) == nil)
        #expect(SkydiveEnvelope.micPacket(["type": "skydiveMic", "p": Data([1, 2, 3]).base64EncodedString()]) == nil)
    }

    @Test func largestLegalPacketFitsTheFieldLimit() throws {
        let packet = MicPacket(generation: 1, sequence: 1, timestamp: 1, payload: Data(repeating: 1, count: MicPacket.maxPayload))
        let message = try #require(SkydiveEnvelope.micMessage(packet))
        #expect(SkydiveEnvelope.micPacket(message) == packet)
    }
}

struct KeyComboWireTests {
    @Test func trayKeysMapToHIDUsages() {
        #expect(KeyCombo.controlSpace.hidUsage == 44)
        #expect(KeyCombo.returnKey.hidUsage == 40)
        #expect(KeyCombo.escape.hidUsage == 41)
        #expect(KeyCombo(keyCode: 0x00, modifiers: [], keyLabel: "A").hidUsage == 0x04)
        // ⌘D must really be D (usage 7) and survive a settings round trip, not just look like "⌘D".
        let decoded = try! JSONDecoder().decode(KeyCombo.self, from: JSONEncoder().encode(KeyCombo.commandD))
        #expect(decoded == .commandD && decoded.hidUsage == 0x07 && decoded.wireModifiers == ["command"])
        #expect(decoded.symbolLabel == "⌘D")
        // Keys outside the table are refused, never guessed (keypad Clear).
        #expect(KeyCombo(keyCode: 0x47, modifiers: [], keyLabel: "Clear").hidUsage == nil)
    }

    @Test func modifiersUseWireNames() {
        #expect(KeyCombo.controlSpace.wireModifiers == ["control"])
        let all = KeyCombo(keyCode: 0x31, modifiers: [.command, .shift, .option, .control], keyLabel: "Space")
        #expect(all.wireModifiers == ["control", "option", "shift", "command"])
        #expect(KeyCombo.returnKey.wireModifiers.isEmpty)
    }

    @Test func macRefusalCarriesItsReason() {
        #expect(MacMicBlock.refused("Another device is using the Mac microphone").message == "Another device is using the Mac microphone")
    }
}
