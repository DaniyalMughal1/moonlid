// Moonlid (GPL-3.0): OpenDive on this Mac. The Gemini key lives in one
// Keychain item of this app's own, the settings in this app's defaults, and
// the real engine only in the optional build that links the DiveKit bridge
// (project-opendive.yml). The standard build has no Gemini code, key use or
// network fetch for this provider.

import AgentPickerCore
import AgentPickerMac
import AppKit
import Foundation
import Security
import SkydiveCore
#if canImport(OpenDiveDiveKitBridge)
import OpenDiveDiveKitBridge
#endif

// MARK: Key

/// One Keychain item: presence, read, save, delete. The key is never logged.
@MainActor
protocol OpenDiveKeyStore: AnyObject {
    func exists() -> Bool
    func read() -> String?
    func save(_ secret: String) -> Bool
    @discardableResult func delete() -> Bool
}

/// A generic-password item scoped to this integration: this app's bundle ID
/// plus ".opendive", account "gemini-api-key", this device only, never synced.
@MainActor
final class SystemKeychainKeyStore: OpenDiveKeyStore {
    let service: String
    let account = "gemini-api-key"

    init(bundleID: String = Bundle.main.bundleIdentifier ?? "Moonlid") {
        service = bundleID + ".opendive"
    }

    private var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    func exists() -> Bool {
        var query = base
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    func read() -> String? {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func save(_ secret: String) -> Bool {
        guard let data = secret.data(using: .utf8), !data.isEmpty else { return false }
        delete()
        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrLabel as String] = "Moonlid OpenDive Gemini API key"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    func delete() -> Bool {
        let status = SecItemDelete(base as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// The engine's only key source. No fallback: no environment, no .env, no other item.
@MainActor
final class KeychainCredentialSource: OpenDiveCredentialSource {
    private let store: any OpenDiveKeyStore

    init(store: any OpenDiveKeyStore) { self.store = store }

    var hasCredential: Bool { store.exists() }
    func credential() -> OpenDiveCredential? { store.read().flatMap(OpenDiveCredential.init) }
}

// MARK: Settings

/// OpenDive's settings in this app's defaults (never the key).
struct OpenDiveSettingsStore {
    static let key = "moonlid.opendive.settings"
    static let demoTriedKey = "moonlid.opendive.demoTried"
    let defaults: UserDefaults

    func load() -> OpenDiveSettings {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(OpenDiveSettings.self, from: $0) } ?? OpenDiveSettings()
    }

    func save(_ settings: OpenDiveSettings) {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.key) }
    }

    var demoTried: Bool {
        get { defaults.bool(forKey: Self.demoTriedKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.demoTriedKey) }
    }
}

// MARK: What this build can do

/// What must be proven on this Mac, with a supervised run, before OpenDive's
/// real actions may be turned on. None is proven in this build, so the real
/// adapter stays off even where the bridge is linked.
enum OpenDiveVerification {
    struct Check: Equatable {
        let id: String
        let proves: String
        let verified: Bool
    }

    static let checks: [Check] = [
        Check(id: "focus", proves: "it acts only in the app and display you sent from, including Extend", verified: false),
        Check(id: "capture", proves: "its screenshots cover only what you chose to share", verified: false),
        Check(id: "events", proves: "its keyboard and mouse events stay inside what you authorized", verified: false),
        Check(id: "cancel", proves: "Stop cancels the run and every action still queued", verified: false),
        Check(id: "disclosure", proves: "what reaches Google matches what Moonlid tells you", verified: false),
        Check(id: "release", proves: "held keys and buttons are released when it stops", verified: false),
    ]

    static var unverified: [Check] { checks.filter { !$0.verified } }
}

enum OpenDiveBuild {
    #if canImport(OpenDiveDiveKitBridge)
    static let bridgeIncluded = true
    #else
    static let bridgeIncluded = false
    #endif

    static let model = "gemini-4-live"

    static var availability: OpenDiveSetupReport.Availability {
        guard bridgeIncluded else {
            return .demoOnly("This build doesn't include OpenDive. It's an optional Mac build (see the setup guide). The offline demo still works.")
        }
        let left = OpenDiveVerification.unverified
        guard left.isEmpty else {
            return .awaitingVerification("Real actions stay off until a supervised run on this Mac shows "
                + left.map(\.proves).joined(separator: "; ") + ". Until then nothing is sent to Google.")
        }
        return .available
    }

    /// The real engine, only in the optional build. nil otherwise: the adapter then can't be built.
    @MainActor
    static func makeEngine(credentials: any OpenDiveCredentialSource,
                           scope: @escaping @MainActor () -> OpenDiveSettings.ShareScope) -> (any OpenDiveEngine)? {
        #if canImport(OpenDiveDiveKitBridge)
        return DiveKitOpenDiveEngine(model: model, credentials: credentials, scope: scope)
        #else
        return nil
        #endif
    }
}

// MARK: Target

enum OpenDiveTargetReader {
    /// The app in front and the display under the pointer, at Send time. Moonlid itself is never a target.
    /// `phoneDisplays`: this Mac's displays streamed to a phone (Extend), so the target can say so.
    @MainActor
    static func current(phoneDisplays: Set<CGDirectDisplayID>) -> OpenDiveTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication, let bundleID = app.bundleIdentifier,
              bundleID != Bundle.main.bundleIdentifier else { return nil }
        let point = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }),
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        let display = CGDirectDisplayID(number.uint32Value)
        return OpenDiveTarget(bundleID: bundleID, pid: app.processIdentifier, displayID: display,
                              isExtendDisplay: phoneDisplays.contains(display))
    }
}
