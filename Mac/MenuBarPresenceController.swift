import AppKit
import Combine

/// Owns the single `NSStatusItem` for Moonlid's menu-bar presence.
///
/// Root cause of the bug this replaces: the menu-bar icon was previously a
/// SwiftUI `MenuBarExtra(isInserted:)` scene, whose insertion is supposed to
/// track a binding read from `SenderController.presentation`. In practice
/// toggling that binding after launch does not reliably insert/remove the
/// status item — the extra's lifecycle is owned by SwiftUI's scene graph,
/// not by this controller, so there is no deterministic point where "the
/// setting changed" is guaranteed to translate into "the item now exists".
/// Driving a single, explicitly-owned `NSStatusItem` here instead means the
/// item is created/removed at exactly the moments this controller decides,
/// nothing else can leave it half-updated, and only one instance can ever
/// exist (`statusItem` is the sole owner — `apply` always tears down any
/// existing item before deciding whether to create a fresh one).
@MainActor
final class MenuBarPresenceController: NSObject {
    static let shared = MenuBarPresenceController()

    private var statusItem: NSStatusItem?
    /// The item's menu (keep-awake session first, then devices and the app), made once.
    private var keepAwakeMenu: KeepAwakeMenuController?
    private var observation: AnyCancellable?
    private var skydiveObservation: AnyCancellable?
    private weak var observedController: SenderController?
    private var lastPresentation: AppPresentation?
    private var iconActive = false

    /// Idempotent: safe to call on every presentation change (live switch)
    /// and once at cold launch. Never creates a second status item — if one
    /// already exists and menu-bar presence is still wanted, it's left
    /// alone (only its icon/content may refresh via the state observation).
    func apply(_ presentation: AppPresentation, controller: SenderController) {
        lastPresentation = presentation
        observeIfNeeded(controller: controller)
        // While the Mac is kept awake, or something Moonlid changed still needs putting back
        // (a restoration, sleep turned off for the whole Mac), the menu stays one click away in
        // the menu bar, whatever the presentation setting.
        if presentation.showsMenuBarIcon || Self.needsMenu(controller) {
            if statusItem == nil {
                createStatusItem(controller: controller)
            } else {
                refreshIcon(controller: controller)
            }
        } else {
            tearDown()
        }
    }

    static func needsMenu(_ controller: SenderController) -> Bool {
        if controller.keepMacAvailableActive || controller.closedLidState == .onByMEOW { return true }
        if case .restorationPending = controller.skydive.availability { return true }
        return false
    }

    private func createStatusItem(controller: SenderController) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = keepAwakeMenu ?? KeepAwakeMenuController(controller: controller)
        keepAwakeMenu = menu
        // AppKit opens it on click, with keyboard navigation, Escape and VoiceOver.
        item.menu = menu.menu
        statusItem = item
        refreshIcon(controller: controller)
    }

    private func tearDown() {
        keepAwakeMenu?.menu.cancelTracking()
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        statusItem = nil
        // The observation stays: availability starting later brings the item back.
    }

    private func observeIfNeeded(controller: SenderController) {
        guard observedController !== controller else { return }
        observedController = controller
        let changed: () -> Void = { [weak self, weak controller] in
            guard let self, let controller else { return }
            // objectWillChange fires before the value updates — hop one
            // runloop turn so the icon (and Skydive's availability) reflects the new state.
            DispatchQueue.main.async {
                if let presentation = self.lastPresentation {
                    self.apply(presentation, controller: controller)
                } else {
                    self.refreshIcon(controller: controller)
                }
            }
        }
        observation = controller.objectWillChange.sink { _ in changed() }
        // A restoration left after a session ends is Skydive's state, not the controller's.
        skydiveObservation = controller.skydive.$availability.removeDuplicates().sink { _ in changed() }
    }

    private func refreshIcon(controller: SenderController) {
        // A distinct, monochrome/template status icon — never the full-color
        // app logo — per the menu-bar status-item convention. Template mode
        // lets AppKit render it correctly in both light and dark menu bars.
        let active = controller.hasActiveDisplay
        guard statusItem?.button?.image == nil || active != iconActive else { return }
        iconActive = active
        statusItem?.button?.image = MenuBarIcon.image(active: active)
    }
}
