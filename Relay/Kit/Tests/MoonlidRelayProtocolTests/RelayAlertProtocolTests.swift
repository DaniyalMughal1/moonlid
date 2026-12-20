import XCTest
@testable import MoonlidRelayProtocol

/// The agent alert push messages: versioned by optional fields, so older
/// clients and services read every message exactly as before.
final class RelayAlertProtocolTests: XCTestCase {
    private let pair = RelayPairID.derive(mac: RelaySoftwareSigner().publicKey, phone: RelaySoftwareSigner().publicKey)

    func testAlertMessagesRoundTrip() throws {
        var send = RelayControlMessage(.alert)
        send.pair = pair
        send.alert = RelayAlert(id: UUID(), reminder: 2, kind: .needsYou, sound: .customNeedsYou, expiresIn: 120)
        XCTAssertEqual(try RelayControlMessage.decode(send.encoded()), send)

        var result = RelayControlMessage(.alertResult)
        result.pair = pair
        result.alert = send.alert
        result.result = .noRegistration
        XCTAssertEqual(try RelayControlMessage.decode(result.encoded()), result)

        var register = RelayControlMessage(.pushRegister)
        register.pair = pair
        register.push = RelayPushDevice(token: RelayRandom.bytes(32), environment: .sandbox, tag: RelayPushDevice.makeTag())
        XCTAssertEqual(try RelayControlMessage.decode(register.encoded()), register)

        var answer = RelayControlMessage(.pushRegistration)
        answer.pair = pair
        answer.registration = .registered
        XCTAssertEqual(try RelayControlMessage.decode(answer.encoded()), answer)

        // The exact wire names the apps and the service agree on.
        let json = try XCTUnwrap(String(data: send.encoded(), encoding: .utf8))
        XCTAssertTrue(json.contains(#""t":"alert""#))
        XCTAssertTrue(json.contains(#""kind":"needsYou""#))
        XCTAssertTrue(json.contains(#""sound":"customNeedsYou""#))
        XCTAssertTrue(json.contains(#""reminder":2"#))
        XCTAssertTrue(json.contains(#""expiresIn":120"#))
    }

    func testOlderMessagesAreUnchanged() throws {
        // A message without the new fields encodes exactly as before.
        var ready = RelayControlMessage(.ready)
        ready.pairs = [RelayPairStatus(pair: pair, peerOnline: true)]
        ready.rejected = []
        let json = try XCTUnwrap(String(data: ready.encoded(), encoding: .utf8))
        XCTAssertEqual(json, #"{"pairs":[{"pair":"\#(pair.rawValue)","peerOnline":true}],"rejected":[],"t":"ready"}"#)
        // An older service's ready: no alerts.
        XCTAssertNil(try RelayControlMessage.decode(Data(#"{"t":"ready","pairs":[]}"#.utf8)).alerts)
        // A newer service's ready: alerts on.
        XCTAssertEqual(try RelayControlMessage.decode(Data(#"{"t":"ready","pairs":[],"alerts":true}"#.utf8)).alerts, true)
    }

    func testUnknownKindsSoundsAndResultsDecodeWithoutBreakingTheMessage() throws {
        let id = UUID()
        let future = try RelayControlMessage.decode(Data("""
            {"t":"alert","pair":"\(pair.rawValue)","alert":{"id":"\(id.uuidString)","reminder":0,"kind":"teleport","sound":"kazoo","expiresIn":60}}
            """.utf8))
        XCTAssertEqual(future.alert?.kind, .unknown)
        XCTAssertEqual(future.alert?.sound, .unknown)
        XCTAssertEqual(future.alert?.isValid, false)
        let result = try RelayControlMessage.decode(Data(#"{"t":"alertResult","result":"deferred","registration":"pending"}"#.utf8))
        XCTAssertEqual(result.result, .unavailable)
        XCTAssertEqual(result.registration, .unavailable)
    }

    func testAlertClampsExpiryAndReminder() {
        XCTAssertEqual(RelayAlert(id: UUID(), kind: .test, sound: .none, expiresIn: 1).expiresIn, RelayLimits.minAlertExpiry)
        XCTAssertEqual(RelayAlert(id: UUID(), kind: .test, sound: .none, expiresIn: 86_400).expiresIn, RelayLimits.maxAlertExpiry)
        XCTAssertEqual(RelayAlert(id: UUID(), kind: .test, sound: .none, expiresIn: 300).expiresIn, 300)
        XCTAssertEqual(RelayAlert(id: UUID(), reminder: 99, kind: .ready, sound: .ready).reminder, RelayLimits.maxAlertReminder)
        XCTAssertEqual(RelayAlert(id: UUID(), reminder: -3, kind: .ready, sound: .ready).reminder, 0)
        XCTAssertTrue(RelayAlert(id: UUID(), kind: .failed, sound: .none).isValid)
        var raw = RelayAlert(id: UUID(), kind: .failed, sound: .none)
        raw.reminder = RelayLimits.maxAlertReminder + 1
        XCTAssertFalse(raw.isValid)
    }

    func testSoundPresetsMapToFixedFiles() {
        XCTAssertEqual(RelayAlertSound.needsYou.fileName, "Moonlid-Needs-You.wav")
        XCTAssertEqual(RelayAlertSound.ready.fileName, "Moonlid-Ready.wav")
        XCTAssertEqual(RelayAlertSound.customNeedsYou.fileName, "Moonlid-Custom-Needs-You.wav")
        XCTAssertEqual(RelayAlertSound.customReady.fileName, "Moonlid-Custom-Ready.wav")
        XCTAssertNil(RelayAlertSound.none.fileName)
        XCTAssertNil(RelayAlertSound.unknown.fileName)
    }

    func testPushDeviceTokenAndTagValidation() {
        let bytes = Data([0x00, 0x1f, 0xa0, 0xff] + Array(repeating: 0xab, count: 28))
        let device = RelayPushDevice(token: bytes, environment: .production)
        XCTAssertEqual(device.token, "001fa0ff" + String(repeating: "ab", count: 28))
        XCTAssertTrue(device.isValid)
        XCTAssertEqual(RelayPushDevice(tokenHex: "AB" + String(repeating: "CD", count: 31), environment: .sandbox).token,
                       "ab" + String(repeating: "cd", count: 31))
        // Raw from the wire: lowercase hex, even, 8…100 bytes.
        func raw(_ token: String) -> RelayPushDevice {
            var device = RelayPushDevice(tokenHex: "00", environment: .sandbox)
            device.token = token
            return device
        }
        XCTAssertFalse(raw(String(repeating: "AB", count: 32)).isValid)
        XCTAssertFalse(raw(String(repeating: "a", count: 63)).isValid)
        XCTAssertFalse(raw(String(repeating: "ab", count: 7)).isValid)
        XCTAssertTrue(raw(String(repeating: "ab", count: 8)).isValid)
        XCTAssertTrue(raw(String(repeating: "ab", count: 100)).isValid)
        XCTAssertFalse(raw(String(repeating: "ab", count: 101)).isValid)
        XCTAssertFalse(raw(String(repeating: "zz", count: 32)).isValid)

        // Tags: at most 32 of [A-Za-z0-9_-], nothing else.
        XCTAssertTrue(RelayPushDevice.isValidTag("Mac_1-abcXYZ09"))
        XCTAssertTrue(RelayPushDevice.isValidTag(String(repeating: "a", count: 32)))
        XCTAssertFalse(RelayPushDevice.isValidTag(String(repeating: "a", count: 33)))
        XCTAssertFalse(RelayPushDevice.isValidTag(""))
        for bad in ["a b", "a/b", "a.b", "Mac's", "ü", "a\n", "<b>", "a=b"] {
            XCTAssertFalse(RelayPushDevice.isValidTag(bad), bad)
        }
        let tag = RelayPushDevice.makeTag()
        XCTAssertTrue(RelayPushDevice.isValidTag(tag))
        XCTAssertNotEqual(tag, RelayPushDevice.makeTag())
        var tagged = device
        tagged.tag = "has space"
        XCTAssertFalse(tagged.isValid)
        tagged.tag = tag
        XCTAssertTrue(tagged.isValid)
    }

    func testSignerReadsAndWritesPEM() throws {
        let signer = RelaySoftwareSigner()
        let pem = signer.pemRepresentation
        XCTAssertTrue(pem.hasPrefix("-----BEGIN PRIVATE KEY-----"), "PKCS#8, like an APNs .p8")
        let restored = try RelaySoftwareSigner(pemRepresentation: pem)
        XCTAssertEqual(restored.publicKey, signer.publicKey)
        let message = Data("es256".utf8)
        XCTAssertTrue(signer.publicKey.isValidSignature(try restored.signature(for: message), for: message))
        XCTAssertThrowsError(try RelaySoftwareSigner(pemRepresentation: "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----"))
    }
}
