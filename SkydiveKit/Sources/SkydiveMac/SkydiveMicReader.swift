// Moonlid (GPL-3.0): Skydive's microphone control through macOS
// Accessibility, for the Skydive Talk profile only. The search is limited to
// the running com.openai.sky.dive process and its windows, bounded in
// elements, depth and time. Only button roles and their accessibility labels
// are compared with Skydive's known English labels: values, text and anything
// a conversation could contain are never read, kept or logged.

import AppKit
import ApplicationServices
import SkydiveCore

@MainActor
public final class SkydiveMicReader: SkydiveMicProbing {
    /// Elements examined per read, depth below a window, and the read's own deadline.
    public static let elementBudget = 300
    public static let depthLimit = 16
    public static let readDeadline: TimeInterval = 0.25
    /// One Accessibility message may block this long (a busy Skydive must not stall Talk).
    static let messagingTimeout: Float = 0.05

    public init() {}

    private var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: SkydiveApp.bundleID).first { !$0.isTerminated }
    }

    public func target() -> SkydiveTarget? {
        running.map { SkydiveTarget(pid: $0.processIdentifier, launchedAt: $0.launchDate) }
    }

    public func read() -> SkydiveMicReading {
        guard let app = running else { return .notRunning }
        return scan(app).reading
    }

    /// Idle, but with a muted voice connection still open ("Unmute microphone"), which
    /// resumes on whatever microphone it started with. false: idle with only "Speak to
    /// Skydive" (no connection). nil: not idle, or it can't be read.
    public func mutedConnectionOpen() -> Bool? {
        guard let app = running else { return false }
        let found = scan(app)
        guard found.reading == .idle else { return nil }
        return found.buttons.contains { $0.label.lowercased().contains("unmute") }
    }

    public func press(_ control: SkydiveMicControl, in target: SkydiveTarget) -> Bool {
        guard let app = running, app.processIdentifier == target.pid, app.launchDate == target.launchedAt else { return false }
        let found = scan(app)
        // Only the state that control belongs to, and exactly one such button.
        let expected: SkydiveMicReading = switch control {
        case .start: .idle
        case .cancel: .connecting
        case .mute: .live
        }
        guard found.reading == expected else { return false }
        let matches = found.buttons.filter { $0.control == control }
        guard let element = (control == .start ? Self.preferredStart(matches) : matches.count == 1 ? matches.first : nil)?.element
        else { return false }
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// Unhides Skydive if it was hidden, then asks it to reopen its window in the background
    /// (what `open -g` does: Launch Services, so no Automation permission). Never launches it:
    /// only the running process it was asked about.
    public func reveal(_ target: SkydiveTarget) {
        guard let app = running, app.processIdentifier == target.pid, app.launchDate == target.launchedAt else { return }
        if app.isHidden { app.unhide() }
        guard let url = app.bundleURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in }
    }

    public func capturing(_ target: SkydiveTarget) -> AppMicState {
        AppAudioInputReader.state(bundleID: SkydiveApp.bundleID, pid: target.pid)
    }

    // MARK: Scan

    struct Button {
        var control: SkydiveMicControl
        var label: String
        var element: AXUIElement
    }

    /// "Unmute microphone" resumes a muted connection; "Speak to Skydive" opens one. One of each at most.
    static func preferredStart(_ buttons: [Button]) -> Button? {
        if buttons.count == 1 { return buttons.first }
        let unmute = buttons.filter { $0.label.lowercased().contains("unmute") }
        return unmute.count == 1 ? unmute.first : nil
    }

    private func scan(_ app: NSRunningApplication) -> (reading: SkydiveMicReading, buttons: [Button]) {
        guard AXIsProcessTrusted() else { return (.unknown(.noAccessibility), []) }
        guard Self.englishUI(app) else { return (.unknown(.unsupportedLanguage), []) }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, Self.messagingTimeout)
        guard let windows = SkydiveAX.elements(root, kAXWindowsAttribute), !windows.isEmpty else { return (.unknown(.noPanel), []) }
        // Only the launcher panel when it's there (titles are compared, never kept); Skydive's
        // other windows only when it isn't, and then still buttons only.
        let launcher = windows.filter { SkydiveAX.string($0, kAXTitleAttribute) == SkydiveApp.launcherTitle }
        let ordered = launcher.isEmpty ? windows : launcher
        let deadline = Date().addingTimeInterval(Self.readDeadline)
        var budget = Self.elementBudget
        var buttons: [Button] = []
        var stack: [(AXUIElement, Int)] = ordered.map { ($0, 0) }.reversed()
        while let (element, depth) = stack.popLast() {
            if budget <= 0 || Date() > deadline { return (.unknown(.timedOut), []) }
            budget -= 1
            AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
            let role = SkydiveAX.string(element, kAXRoleAttribute)
            if role == kAXButtonRole as String {
                // The first label attribute Skydive sets; compared with the table only.
                for attribute in [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute] {
                    guard let label = SkydiveAX.string(element, attribute), !label.isEmpty else { continue }
                    if let control = SkydiveMicLabels.control(forLabel: label) {
                        buttons.append(Button(control: control, label: label, element: element))
                    }
                    break
                }
                continue
            }
            // Text and web content are where a conversation lives: never descended into.
            if let role, Self.skippedRoles.contains(role) { continue }
            guard depth < Self.depthLimit, let children = SkydiveAX.elements(element, kAXChildrenAttribute) else { continue }
            for child in children.reversed() { stack.append((child, depth + 1)) }
        }
        return (SkydiveMicLabels.reading(for: buttons.map(\.control)), buttons)
    }

    static let skippedRoles: Set<String> = [
        kAXStaticTextRole as String, kAXTextFieldRole as String, kAXTextAreaRole as String,
        "AXWebArea", kAXTableRole as String, kAXOutlineRole as String, kAXListRole as String,
    ]

    /// Labels are English hints: an app that ships other languages and runs in one of them is unknown.
    static func englishUI(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL, let bundle = Bundle(url: url) else { return true }
        let shipped = bundle.localizations.filter { $0.lowercased() != "base" }
        guard !shipped.isEmpty else { return true } // one language only (Skydive 26.1214 ships none)
        let chosen = Bundle.preferredLocalizations(from: shipped, forPreferences: Locale.preferredLanguages).first
        return SkydiveMicLabels.supports(appLocalization: chosen)
    }
}
