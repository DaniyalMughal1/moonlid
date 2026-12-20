import LocalAuthentication
import SwiftUI
import UIKit

/// The optional app lock (`AppLockState`), with the system's own Face ID,
/// Touch ID or passcode prompt (`LocalOwnerAuthenticator`). Nothing is
/// stored but the on/off setting.
@MainActor
final class AppLockController: ObservableObject {
    static let shared = AppLockController()

    @Published private(set) var state = AppLockState(enabled: AppLockState.storedEnabled())
    @Published private(set) var authenticating = false
    private let authenticator = LocalOwnerAuthenticator()

    var enabled: Bool { state.enabled }
    var isLocked: Bool { state.isLocked }

    /// What the device asks for: Face ID, Touch ID, Optic ID or the passcode.
    static var methodName: String {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            return String(localized: "Passcode")
        }
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return String(localized: "Passcode")
        }
    }

    /// A passcode is set (the lock can't work without one).
    static var available: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }

    @discardableResult
    func unlock() async -> Bool {
        guard state.isLocked else { return true }
        guard !authenticating else { return false }
        authenticating = true
        defer { authenticating = false }
        let ok = await authenticator.authenticate(reason: String(localized: "Unlock Moonlid to see your Mac.")) == .success
        if ok { state.approved(now: Date()) }
        return ok
    }

    /// Turning it on or off asks first, both ways.
    func setEnabled(_ on: Bool) async {
        guard on != state.enabled, !authenticating else { return }
        authenticating = true
        defer { authenticating = false }
        let reason = on ? String(localized: "Turn on App Lock for Moonlid.") : String(localized: "Turn off App Lock for Moonlid.")
        guard await authenticator.authenticate(reason: reason) == .success else { return }
        if on { state.turnOn(now: Date()) } else { state.turnOff() }
        UserDefaults.standard.set(on, forKey: AppLockState.enabledKey)
    }

    /// Before switching to another Mac: a recent approval, or a fresh one.
    func confirmSwitch(to macName: String) async -> Bool {
        if state.approvalFresh(now: Date()) { return true }
        guard !authenticating else { return false }
        authenticating = true
        defer { authenticating = false }
        let ok = await authenticator.authenticate(reason: String(localized: "Switch to \(macName).")) == .success
        if ok { state.approved(now: Date()) }
        return ok
    }

    /// Always asks, whether or not App Lock is on (Sleep Mac from Siri or Shortcuts).
    func authenticateNow(reason: String) async -> Bool {
        guard !authenticating else { return false }
        authenticating = true
        defer { authenticating = false }
        let ok = await authenticator.authenticate(reason: reason) == .success
        if ok, state.enabled { state.approved(now: Date()) }
        return ok
    }

    #if DEBUG
    /// UI tests only: locked as if App Lock were on, without saving the setting.
    func lockForUITest() { state = AppLockState(enabled: true) }
    #endif

    func leftApp(pictureInPicture: Bool) { state.leftApp(now: Date(), pictureInPicture: pictureInPicture) }
    func returned() { state.returned(now: Date()) }
    func deviceLocked() { state.deviceLocked() }
    func pictureInPictureEnded(appActive: Bool) { state.pictureInPictureEnded(now: Date(), appActive: appActive) }
}

/// The cover: opaque, over every sheet (its own window), taking every touch.
struct AppLockCover: View {
    @ObservedObject var lock: AppLockController
    /// False in the app switcher snapshot: just the cover.
    let showsUnlock: Bool

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Moonlid is locked")
                    .font(.title2.weight(.semibold))
                if showsUnlock {
                    Button {
                        Task { await lock.unlock() }
                    } label: {
                        Text("Unlock with \(AppLockController.methodName)")
                            .frame(minWidth: 200, minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(lock.authenticating)
                    .accessibilityIdentifier("appLockUnlock")
                }
            }
            .padding(24)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("appLockCover")
    }
}

/// Shows the cover in a window above everything the app presents (sheets included).
@MainActor
final class AppLockWindow {
    static let shared = AppLockWindow()
    private var window: UIWindow?

    func update(show: Bool, showsUnlock: Bool) {
        guard show else {
            window?.isHidden = true
            window = nil
            return
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let host = UIHostingController(rootView: AppLockCover(lock: .shared, showsUnlock: showsUnlock))
        host.view.backgroundColor = .systemBackground
        if let window, window.windowScene === scene {
            window.rootViewController = host
        } else {
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 1
            window.rootViewController = host
            self.window = window
        }
        window?.isHidden = false
    }
}

/// Settings ▸ App Lock (top of Settings): off by default; asks to turn on or off.
struct AppLockSettingsSection: View {
    @ObservedObject var lock = AppLockController.shared

    var body: some View {
        Section {
            Toggle("Require \(AppLockController.methodName)", isOn: Binding(
                get: { lock.enabled },
                set: { on in Task { await lock.setEnabled(on) } }))
                .disabled(lock.authenticating || (!lock.enabled && !AppLockController.available))
                .accessibilityIdentifier("appLockToggle")
                .settingsAnchor("appLock")
        } footer: {
            Text(AppLockController.available
                 ? "Moonlid asks before showing or resuming your Mac, after the iPhone locks or you've been away, and before switching Macs. The Mac's own password is separate: Moonlid never stores or types it."
                 : "Set a passcode on this device to use App Lock.")
        }
    }
}
