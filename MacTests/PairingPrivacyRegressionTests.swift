import CryptoKit
import Network
import XCTest

/// Shared Wi-Fi: someone else running Moonlid on the same network listed this
/// Mac by its computer name, and the Mac answered any pairing request with a
/// code on its owner's screen. These pin what a stranger's copy can read from
/// the network and what it can make happen: no names, no permanent install
/// ids, no unsolicited pairing.
final class PairingPrivacyRegressionTests: XCTestCase {
    // MARK: What the network sees

    func testDeviceMediaAdvertisementNamesNobody() {
        let state = ReceiverAdvertisementState(serviceName: "Sam's iPhone")
        let service = state.mediaService(discoveryTokens: "", protocolVersion: 7)
        XCTAssertNotEqual(service.name, "Sam's iPhone")
        XCTAssertFalse(service.name?.contains("Sam") ?? false)
        XCTAssertNil(service.txtRecordObject?["id"])
    }

    func testDeviceQUICHintNamesNobody() {
        let fields = QUICDiscoveryHint.txtFields(discoveryTokens: "", protocolVersion: 7)
        XCTAssertNil(fields["id"])
    }

    func testMacPairingWindowNamesNobody() {
        let service = MacDiscoveryAdvertisement.pairingWindow(label: "Moonlid 7K3P", wireVersion: 30, pairingVersion: 13,
                                                              localNetworkDenied: false)
        XCTAssertEqual(service.name, "Moonlid 7K3P")
        XCTAssertEqual(service.type, "_opendisplay-mac-pair._tcp")
        let txt = service.txtRecordObject?.dictionary ?? [:]
        XCTAssertNil(txt["id"], "a permanent install id would let anyone track this Mac")
        XCTAssertEqual(txt["pw"], "1")
        // No same-Mac session hints: they carry the computer's and people's names.
        for key in ["hg", "hn", "sl"] { XCTAssertNil(txt[key]) }
        XCTAssertEqual(Set(txt.keys), ["pv", "pp", "pw"])
    }

    func testMacPresenceNamesNobodyAndIsNotAPairingService() {
        let service = MacDiscoveryAdvertisement.presence(name: "Moonlid 4QXR", tokens: "0123456789ab", wireVersion: 30,
                                                         localNetworkDenied: true, switchedOut: true)
        XCTAssertEqual(service.name, "Moonlid 4QXR")
        // Older devices list every pairing service they see; presence is another type.
        XCTAssertEqual(service.type, "_moonlid-mac._tcp")
        XCTAssertNotEqual(service.type, MacDiscoveryAdvertisement.pairingServiceType)
        let txt = service.txtRecordObject?.dictionary ?? [:]
        XCTAssertNil(txt["id"])
        XCTAssertNil(txt["pw"])
        XCTAssertEqual(Set(txt.keys), ["pv", "t", "lnd", "ss"])
    }

    func testRandomLabelsAreShortAndUnambiguous() {
        var labels = Set<String>()
        for _ in 0..<200 {
            let label = PrivateDiscovery.randomLabel()
            XCTAssertTrue(label.hasPrefix("Moonlid "))
            let code = label.dropFirst("Moonlid ".count)
            XCTAssertEqual(code.count, 4)
            XCTAssertTrue(code.allSatisfy { "23456789ABCDEFGHJKMNPQRSTUVWXYZ".contains($0) })
            labels.insert(label)
        }
        XCTAssertGreaterThan(labels.count, 150, "two Macs opening Pair New Device get different labels")
    }

    // MARK: Private tokens

    private let mac = P256.Signing.PrivateKey().publicKey.derRepresentation
    private let phone = P256.Signing.PrivateKey().publicKey.derRepresentation
    private let stranger = P256.Signing.PrivateKey().publicKey.derRepresentation
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testOnlyThePairedPeerRecognisesAnAdvertisement() {
        let advertised = PrivateDiscovery.tokensValue(ownSPKI: mac, peerSPKIs: [phone], advertiser: .mac, at: now)
        XCTAssertEqual(PrivateDiscovery.resolve(tokensValue: advertised, ownSPKI: phone, pins: [("mac-id", mac)],
                                                advertiser: .mac, at: now), "mac-id")
        // A stranger who even knows the Mac's public key can't tell it apart.
        XCTAssertNil(PrivateDiscovery.resolve(tokensValue: advertised, ownSPKI: stranger, pins: [("mac-id", mac)],
                                              advertiser: .mac, at: now))
        // Nor can anyone with no pins at all.
        XCTAssertNil(PrivateDiscovery.resolve(tokensValue: advertised, ownSPKI: phone, pins: [], advertiser: .mac, at: now))
    }

    func testTokensRotateEveryEpochAndTolerateClockSkew() {
        let advertised = PrivateDiscovery.tokensValue(ownSPKI: mac, peerSPKIs: [phone], advertiser: .mac, at: now)
        let later = now.addingTimeInterval(PrivateDiscovery.epochLength * 3)
        XCTAssertNotEqual(advertised, PrivateDiscovery.tokensValue(ownSPKI: mac, peerSPKIs: [phone], advertiser: .mac, at: later))
        for skew in [-PrivateDiscovery.epochLength, 0, PrivateDiscovery.epochLength] {
            XCTAssertEqual(PrivateDiscovery.resolve(tokensValue: advertised, ownSPKI: phone, pins: [("mac-id", mac)],
                                                    advertiser: .mac, at: now.addingTimeInterval(skew)), "mac-id")
        }
        XCTAssertNil(PrivateDiscovery.resolve(tokensValue: advertised, ownSPKI: phone, pins: [("mac-id", mac)],
                                              advertiser: .mac, at: later))
    }

    func testAMacTokenIsNotADeviceToken() {
        let advertised = PrivateDiscovery.tokensValue(ownSPKI: mac, peerSPKIs: [phone], advertiser: .mac, at: now)
        XCTAssertNil(PrivateDiscovery.resolve(tokensValue: advertised, ownSPKI: phone, pins: [("mac-id", mac)],
                                              advertiser: .device, at: now))
    }

    func testTokenListIsBoundedSortedAndFitsOneTXTString() {
        let peers = (0..<40).map { _ in P256.Signing.PrivateKey().publicKey.derRepresentation }
        let value = PrivateDiscovery.tokensValue(ownSPKI: mac, peerSPKIs: peers, advertiser: .mac, at: now)
        let tokens = value.split(separator: ",").map(String.init)
        XCTAssertEqual(tokens.count, PrivateDiscovery.maximumTokens)
        XCTAssertEqual(tokens, tokens.sorted())
        XCTAssertLessThanOrEqual(value.utf8.count + 2, 255)
        XCTAssertEqual(PrivateDiscovery.tokensValue(ownSPKI: mac, peerSPKIs: [], advertiser: .mac, at: now), "")
        XCTAssertEqual(PrivateDiscovery.tokensValue(ownSPKI: nil, peerSPKIs: peers, advertiser: .mac, at: now), "")
        XCTAssertEqual(PrivateDiscovery.tokens(in: "zz,0123456789ab,short,0123456789AB"), ["0123456789ab"])
    }

    func testDirectoryForgetsAForgottenPeer() {
        final class Pins: @unchecked Sendable { var value: [(peerID: String, spki: Data)] = [] }
        let pins = Pins()
        pins.value = [("mac-id", mac)]
        let phoneKey = phone
        let directory = PrivateDiscoveryDirectory(reading: .mac, ownKey: { phoneKey }, pins: { pins.value })
        let advertised = PrivateDiscovery.tokensValue(ownSPKI: mac, peerSPKIs: [phone], advertiser: .mac, at: now)
        XCTAssertEqual(directory.peerID(tokensValue: advertised, at: now), "mac-id")
        pins.value = []
        XCTAssertNil(directory.peerID(tokensValue: advertised, at: now))
        XCTAssertNil(directory.peerID(tokensValue: nil, at: now))
    }

    // MARK: Who can start pairing

    func testDevicePairingPortAnswersTheCableOnly() {
        func endpoint(_ host: NWEndpoint.Host) -> NWEndpoint { .hostPort(host: host, port: 4545) }
        XCTAssertTrue(DevicePairingAdmission.admits(endpoint("127.0.0.1")))
        XCTAssertTrue(DevicePairingAdmission.admits(endpoint("::1")))
        XCTAssertTrue(DevicePairingAdmission.admits(endpoint("::ffff:127.0.0.1")))
        XCTAssertFalse(DevicePairingAdmission.admits(endpoint("192.168.1.23")))
        XCTAssertFalse(DevicePairingAdmission.admits(endpoint("10.0.0.4")))
        XCTAssertFalse(DevicePairingAdmission.admits(endpoint("172.20.10.2")))
        XCTAssertFalse(DevicePairingAdmission.admits(endpoint("fe80::1c2b:3a4d:5e6f:7081")))
        XCTAssertFalse(DevicePairingAdmission.admits(endpoint("100.101.102.103")))
        XCTAssertFalse(DevicePairingAdmission.admits(.service(name: "x", type: "_t._tcp", domain: "local", interface: nil)))
    }

    func testMacPairingWindowAdmitsOnlyWhileOpenAndOneAtATime() {
        let start = Date(timeIntervalSince1970: 1_000)
        var window = RemotePairingWindow()
        XCTAssertEqual(window.admit(now: start), .notOpen, "closed by default: no unsolicited pairing")
        window.open(now: start, duration: 120)
        XCTAssertEqual(window.admit(now: start.addingTimeInterval(1)), .admitted)
        XCTAssertEqual(window.admit(now: start.addingTimeInterval(2)), .busy, "a third device can't join an attempt")
        window.finishAttempt(success: false, now: start.addingTimeInterval(3))
        XCTAssertEqual(window.admit(now: start.addingTimeInterval(121)), .notOpen, "expired")
        window.open(now: start, duration: 120)
        _ = window.admit(now: start.addingTimeInterval(5))
        window.finishAttempt(success: true, now: start.addingTimeInterval(6))
        XCTAssertEqual(window.admit(now: start.addingTimeInterval(7)), .notOpen, "a success closes the window")
        window.open(now: start, duration: 120)
        window.close()
        XCTAssertEqual(window.admit(now: start.addingTimeInterval(8)), .notOpen, "Cancel closes it")
    }

    func testOwnWindowIsNeverListedToThisMacsDisplayRole() {
        XCTAssertFalse(LocalPairingWindowRegistry.isOwn(serviceName: "Moonlid ZZ99"))
        LocalPairingWindowRegistry.opened("Moonlid ZZ99")
        XCTAssertTrue(LocalPairingWindowRegistry.isOwn(serviceName: "Moonlid ZZ99"))
        LocalPairingWindowRegistry.closed("Moonlid ZZ99")
        XCTAssertFalse(LocalPairingWindowRegistry.isOwn(serviceName: "Moonlid ZZ99"))
    }

    // MARK: What Home lists

    func testHomeListsPairedMacsOnlyByName() {
        let rows = PairedMacList.rows(pinned: [("b", "Studio"), ("a", "attic Mac"), ("b", "Studio")])
        XCTAssertEqual(rows, [.init(peerID: "a", name: "attic Mac"), .init(peerID: "b", name: "Studio")])
        XCTAssertEqual(PairedMacList.rows(pinned: []), [], "a fresh install lists nothing and offers Add Mac")
    }
}
