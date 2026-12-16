import AppKit
import ApplicationServices
import SystemConfiguration
import SkydiveCore

/// Windows and the iPhone's virtual display, for "Ready to close the lid?".
///
/// Counting reads the window server only. Moving happens only when the owner
/// picks a window in Moonlid's own Settings on this Mac: one window, moved
/// (and shrunk only if it can't fit) onto the iPhone's display with
/// Accessibility, never raised, resized to fill, or made full screen, and
/// never from the phone.
enum PhoneDisplayWindows {
    struct Candidate: Identifiable, Equatable {
        let windowID: CGWindowID
        let pid: pid_t
        let appName: String
        let title: String?
        let bounds: CGRect
        var id: CGWindowID { windowID }
        var label: String {
            guard let title, !title.trimmingCharacters(in: .whitespaces).isEmpty else { return appName }
            return "\(appName): \(title.count > 40 ? String(title.prefix(40)) + "…" : title)"
        }
    }

    /// On-screen, ordinary (layer 0) windows of other apps, front to back.
    static func onScreenWindows() -> [Candidate] {
        let own = ProcessInfo.processInfo.processIdentifier
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  let number = info[kCGWindowNumber as String] as? CGWindowID,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict),
                  bounds.width >= 120, bounds.height >= 80 else { return nil }
            let name = info[kCGWindowOwnerName as String] as? String
                ?? NSRunningApplication(processIdentifier: pid)?.localizedName ?? "App"
            return Candidate(windowID: number, pid: pid, appName: name,
                             title: info[kCGWindowName as String] as? String, bounds: bounds)
        }
    }

    /// Global bounds of these displays (the space window bounds use).
    static func bounds(of displays: Set<CGDirectDisplayID>) -> [CGRect] {
        displays.map { CGDisplayBounds($0) }.filter { !$0.isEmpty }
    }

    /// Windows whose centre lies on one of the displays.
    static func count(on displays: Set<CGDirectDisplayID>, windows: [Candidate] = onScreenWindows()) -> Int {
        let rects = bounds(of: displays)
        return windows.filter { w in rects.contains { $0.contains(CGPoint(x: w.bounds.midX, y: w.bounds.midY)) } }.count
    }

    /// Windows not yet on the displays, one per app (its frontmost), for the move menu.
    static func movable(to displays: Set<CGDirectDisplayID>, windows: [Candidate] = onScreenWindows()) -> [Candidate] {
        let rects = bounds(of: displays)
        var seen = Set<pid_t>()
        return windows.filter { w in
            guard !rects.contains(where: { $0.contains(CGPoint(x: w.bounds.midX, y: w.bounds.midY)) }) else { return false }
            return seen.insert(w.pid).inserted
        }
    }

    /// Where a window lands: its size kept if it fits (inset by a margin), shrunk if not,
    /// placed at the display's top-left below the menu bar band. Pure.
    static func target(for window: CGRect, on display: CGRect, topInset: CGFloat = 32, margin: CGFloat = 12) -> CGRect {
        let usable = CGRect(x: display.minX + margin, y: display.minY + topInset,
                            width: max(0, display.width - 2 * margin), height: max(0, display.height - topInset - margin))
        let size = CGSize(width: min(window.width, usable.width), height: min(window.height, usable.height))
        return CGRect(origin: usable.origin, size: size)
    }

    enum MoveResult: Equatable { case moved, needsAccessibility, windowGone, refused }

    /// Moves one window onto the display. Accessibility only; the result is read back.
    static func move(_ window: Candidate, to display: CGDirectDisplayID) -> MoveResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        let app = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let elements = value as? [AXUIElement] else { return .windowGone }
        guard let element = elements.first(where: { frame(of: $0).map { matches($0, window.bounds) } ?? false }) else {
            return .windowGone
        }
        let goal = target(for: window.bounds, on: CGDisplayBounds(display))
        var origin = goal.origin
        var size = goal.size
        if goal.size != window.bounds.size, let axSize = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, axSize)
        }
        guard let axOrigin = AXValueCreate(.cgPoint, &origin),
              AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, axOrigin) == .success else {
            return .refused
        }
        guard let after = frame(of: element) else { return .refused }
        return CGDisplayBounds(display).contains(CGPoint(x: after.midX, y: after.midY)) ? .moved : .refused
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?, sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }
}

/// The Mac's current IPv4 router, from the system's network state (read-only).
enum PrimaryNetwork {
    static func ipv4Router() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "Moonlid.readiness" as CFString, nil, nil),
              let state = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else { return nil }
        return state["Router"] as? String
    }
}
