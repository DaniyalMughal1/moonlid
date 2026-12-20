// Moonlid: OpenDive's Mac-side key source, settings and build gate. The
// Keychain here is a fake: these tests never read or write the real one.

import AgentPickerCore
import AgentPickerMac
import XCTest

@MainActor
private final class FakeKeyStore: OpenDiveKeyStore {
    var stored: String?
    var reads = 0
    var failSave = false

    func exists() -> Bool { stored != nil }
    func read() -> String? {
        reads += 1
        return stored
    }
    func save(_ secret: String) -> Bool {
        guard !failSave else { return false }
        stored = secret
        return true
    }
    func delete() -> Bool {
        stored = nil
        return true
    }
}

@MainActor
final class OpenDiveMacSupportTests: XCTestCase {
    func testPresenceNeverReadsTheKey() {
        let store = FakeKeyStore()
        let source = KeychainCredentialSource(store: store)
        XCTAssertFalse(source.hasCredential)
        XCTAssertNil(source.credential(), "no key, no credential: there is no fallback")
        store.stored = "  test-placeholder  "
        let before = store.reads
        XCTAssertTrue(source.hasCredential)
        XCTAssertEqual(store.reads, before, "checking for a key must not read it")
        let credential = source.credential()
        XCTAssertNotNil(credential)
        XCTAssertEqual(credential?.withSecret { $0 }, "test-placeholder")
        XCTAssertFalse(String(describing: credential!).contains("placeholder"), "the key never prints")
    }

    func testAnEmptyStoredValueIsNoKey() {
        let store = FakeKeyStore()
        store.stored = "   "
        XCTAssertNil(KeychainCredentialSource(store: store).credential())
    }

    func testTheKeychainItemIsScopedToThisIntegration() {
        let store = SystemKeychainKeyStore(bundleID: "com.example.moonlid.mac")
        XCTAssertEqual(store.service, "com.example.moonlid.mac.opendive")
        XCTAssertEqual(store.account, "gemini-api-key")
    }

    func testSettingsRoundTripAndNeverHoldTheKey() throws {
        let suite = "moonlid.tests.opendive.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = OpenDiveSettingsStore(defaults: defaults)
        XCTAssertEqual(store.load(), OpenDiveSettings(), "a fresh Mac starts with OpenDive off")
        XCTAssertFalse(store.load().enabled)
        var settings = OpenDiveSettings()
        settings.consent = OpenDiveConsent(model: OpenDiveBuild.model, scope: .startingAppAndDisplay, acceptedAt: Date(timeIntervalSince1970: 0))
        store.save(settings)
        XCTAssertEqual(store.load(), settings)
        let raw = try XCTUnwrap(defaults.data(forKey: OpenDiveSettingsStore.key))
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).lowercased().contains("key\""), "settings carry no key")
    }

    func testRealActionsStayOffUntilEveryCheckIsProven() {
        XCTAssertFalse(OpenDiveVerification.unverified.isEmpty)
        XCTAssertEqual(Set(OpenDiveVerification.checks.map(\.id)),
                       ["focus", "capture", "events", "cancel", "disclosure", "release"])
        switch OpenDiveBuild.availability {
        case .available:
            XCTFail("OpenDive must not be available while checks are unverified")
        case .demoOnly(let why):
            XCTAssertFalse(OpenDiveBuild.bridgeIncluded)
            XCTAssertTrue(why.contains("optional"))
        case .awaitingVerification(let why):
            XCTAssertTrue(OpenDiveBuild.bridgeIncluded)
            XCTAssertTrue(why.contains("nothing is sent to Google"))
        }
    }

    func testTheStandardBuildHasNoEngine() {
        guard !OpenDiveBuild.bridgeIncluded else { return }
        XCTAssertNil(OpenDiveBuild.makeEngine(credentials: KeychainCredentialSource(store: FakeKeyStore()),
                                              scope: { .startingAppAndDisplay }))
    }
}
