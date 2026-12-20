// Moonlid (GPL-3.0): Dictate's delivery into Skydive's own prompt field,
// through public macOS Accessibility with the existing Control grant.
//
// The search is limited to the running com.openai.sky.dive process and its
// launcher panel, bounded in elements, depth and time (like SkydiveMicReader).
// Chat content is never read: static text, web content, lists, tables and
// outlines are not descended into; a text field is described by role, flags
// and character count; buttons only by a short-label table. The one value
// ever read is the prompt field's, right after Moonlid wrote it, to check the
// write (and in the owner's diagnostic, before clearing its own test text).
//
// It types only into one empty, editable, non-secure field it can identify
// uniquely, never presses Return, never pastes, never edits a draft that was
// already there and never presses Skydive's Send.

import AppKit
import ApplicationServices
import SkydiveCore

@MainActor
public final class SkydivePanelWriter {
    public static let elementBudget = 800
    public static let depthLimit = 24
    public static let readDeadline: TimeInterval = 0.6
    static let messagingTimeout: Float = 0.08

    public init() {}

    // MARK: Identity

    private var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: SkydiveApp.bundleID).first { !$0.isTerminated }
    }

    public func target() -> SkydiveTarget? {
        running.map { SkydiveTarget(pid: $0.processIdentifier, launchedAt: $0.launchDate) }
    }

    /// The running Skydive's build ("1002552"), the unit a delivery check is valid for.
    public func runningBuild() -> String? {
        guard let url = running?.bundleURL, let bundle = Bundle(url: url) else { return nil }
        return bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }

    public func runningVersion() -> String? {
        guard let url = running?.bundleURL, let bundle = Bundle(url: url) else { return nil }
        return bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    // MARK: Survey (the owner's diagnostic; reads only)

    /// What one bounded read found, without any content.
    public struct Survey: Equatable, Sendable {
        public var running = false
        public var version: String?
        public var build: String?
        public var accessibility = false
        public var english = true
        public var windows = 0
        public var launcherFound = false
        public var dialogs = 0
        public var candidates: [ComposerCandidate] = []
        public var sendButtons = 0
        public var sendEnabled: Bool?
        public var promptButtons = 0
        public var otherButtons = 0
        /// Short control names only (≤ 3 words), for the owner to see what Skydive calls its controls.
        public var controlNames: [String] = []
        public var longLabels = 0
        public var elements = 0
        public var truncated = false
        public var milliseconds = 0
        /// Per window: its subrole, whether it's the launcher, size and counts. Never a title or text.
        public var windowNotes: [String] = []
        public var placeholderShowing = false
        public var fieldActions: [String] = []
        public var pressables: [String] = []
        public var field: Result<Int, ComposerProblem> = .failure(.notRunning)

        public var fieldProblem: ComposerProblem? { if case .failure(let p) = field { p } else { nil } }

        /// One line for the log: counts and flags, never text.
        public var logLine: String {
            let fields = candidates.map { c in
                "\(c.role.replacingOccurrences(of: "AX", with: ""))[e=\(c.editable ? 1 : 0) s=\(c.secure ? 1 : 0) "
                    + "n=\(c.characterCount.map(String.init) ?? "?") ph=\(c.placeholderMatches ? 1 : 0)]"
            }.joined(separator: ",")
            let choice: String = switch field {
            case .success(let i): "field#\(i)"
            case .failure(let p): "\(p)"
            }
            return "skydivePanel: running=\(running) build=\(build ?? "?") ax=\(accessibility) en=\(english) "
                + "windows=\(windows) launcher=\(launcherFound) dialogs=\(dialogs) fields=[\(fields)] "
                + "send=\(sendButtons)/\(sendEnabled.map { $0 ? "on" : "off" } ?? "?") prompts=\(promptButtons) "
                + "other=\(otherButtons) long=\(longLabels) elements=\(elements) truncated=\(truncated) "
                + "ms=\(milliseconds) choice=\(choice) names=\(controlNames.joined(separator: "|")) "
                + "placeholderText=\(placeholderShowing) fieldActions=[\(fieldActions.joined(separator: ","))] "
                + "pressables=[\(pressables.joined(separator: "; "))] windowDetail=[\(windowNotes.joined(separator: "; "))]"
        }
    }

    public func survey() -> Survey {
        var survey = Survey()
        let started = Date()
        defer { survey.milliseconds = Int(Date().timeIntervalSince(started) * 1000) }
        guard let app = running else { return survey }
        survey.running = true
        survey.version = runningVersion()
        survey.build = runningBuild()
        survey.accessibility = AXIsProcessTrusted()
        guard survey.accessibility else { survey.field = .failure(.noAccessibility); return survey }
        survey.english = SkydiveMicReader.englishUI(app)
        let scan = scan(app, collectNames: true)
        survey.windows = scan.windows
        survey.launcherFound = scan.launcher != nil
        survey.dialogs = scan.dialogs
        survey.candidates = scan.fields.map(\.candidate)
        survey.sendButtons = scan.buttons.filter { $0.kind == .send }.count
        survey.sendEnabled = scan.sendButton?.enabled
        survey.promptButtons = scan.buttons.filter { $0.kind == .prompt }.count
        survey.otherButtons = scan.buttons.filter { $0.kind == .other }.count
        survey.controlNames = scan.names
        survey.longLabels = scan.longLabels
        survey.elements = scan.elements
        survey.truncated = scan.truncated
        survey.windowNotes = scan.windowNotes
        survey.placeholderShowing = scan.placeholderShowing
        survey.fieldActions = scan.fieldActions
        survey.pressables = scan.pressables
        if !survey.english {
            survey.field = .failure(.unsupportedLanguage)
        } else if let problem = scan.problem {
            survey.field = .failure(problem)
        } else {
            survey.field = SkydiveComposer.readyField(survey.candidates, buttons: scan.buttons.map(\.kind) + scan.dialogKinds)
        }
        return survey
    }

    // MARK: Insert

    public enum InsertOutcome: Equatable, Sendable {
        /// Read back exactly. `recognized`: Skydive reacted (its Send turned on, or it hid its
        /// placeholder); false: it didn't; nil: couldn't tell.
        case inserted(recognized: Bool?)
        /// Nothing was typed.
        case refused(ComposerProblem)
        /// The write ran but the field didn't read back as the text. `changed`: it
        /// isn't empty any more, so something may be there now.
        case mismatch(changed: Bool)
    }

    /// Content-free: which signals the last insert saw (for the log).
    public private(set) var lastInsertNote: String?

    static func shape(_ roles: [String: Int]) -> String {
        roles.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }

    /// Types `text` into Skydive's empty prompt field, once, and reads it back.
    public func insert(_ text: String, into target: SkydiveTarget) async -> InsertOutcome {
        guard let app = running, app.processIdentifier == target.pid, app.launchDate == target.launchedAt else {
            return .refused(.changed)
        }
        guard AXIsProcessTrusted() else { return .refused(.noAccessibility) }
        guard SkydiveMicReader.englishUI(app) else { return .refused(.unsupportedLanguage) }
        let before = scan(app, collectNames: false)
        if let problem = before.problem { return .refused(problem) }
        let ready = SkydiveComposer.readyField(before.fields.map(\.candidate), buttons: before.buttons.map(\.kind) + before.dialogKinds)
        guard case .success(let index) = ready else {
            if case .failure(let problem) = ready { return .refused(problem) }
            return .refused(.noField)
        }
        let field = before.fields[index].element
        AXUIElementSetMessagingTimeout(field, Self.messagingTimeout)

        // A targeted write: the selection (like typing at the caret) where the
        // field allows it, else its value. Never keys, Return or the pasteboard.
        var wrote = false
        if SkydiveAX.settable(field, kAXSelectedTextAttribute) {
            wrote = AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) == .success
        }
        if !wrote, SkydiveAX.settable(field, kAXValueAttribute) {
            wrote = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString) == .success
        }
        let readBack = SkydiveAX.string(field, kAXValueAttribute)
        guard wrote || readBack == text else {
            return (readBack?.isEmpty ?? true) ? .refused(.notEditable) : .mismatch(changed: true)
        }
        guard readBack == text else {
            return .mismatch(changed: !(readBack?.isEmpty ?? true))
        }
        // Skydive's UI updates on its own main thread: a moment before looking.
        try? await Task.sleep(for: .milliseconds(300))
        let after = scan(app, collectNames: false)
        let bySend = SkydiveComposer.recognized(sendBefore: before.sendButton?.enabled, sendAfter: after.sendButton?.enabled)
        let byPlaceholder = SkydiveComposer.recognized(placeholderBefore: before.placeholderShowing,
                                                       placeholderAfter: after.placeholderShowing)
        let byShape = SkydiveComposer.recognized(launcherBefore: before.launcherRoles, launcherAfter: after.launcherRoles)
        lastInsertNote = "send=\(bySend.map(String.init) ?? "?") placeholder=\(byPlaceholder.map(String.init) ?? "?") "
            + "shape=\(byShape.map(String.init) ?? "?") before=\(Self.shape(before.launcherRoles)) after=\(Self.shape(after.launcherRoles))"
        return .inserted(recognized: bySend ?? byPlaceholder ?? byShape)
    }

    // MARK: Key delivery probe (the owner's diagnostic; never Return)

    public enum KeyProbeOutcome: Equatable, Sendable {
        /// One harmless key sent to Skydive's process alone arrived in its field.
        case reached
        /// It didn't: Skydive ignores keys addressed to it while it isn't in front.
        case didNotReach
        /// The field changed some other way.
        case unclear
        case refused(ComposerProblem)
    }

    /// Types `text` into the empty field, sends one "." key to Skydive's process only (not
    /// the system, so no other app can get it), reads whether it arrived, then removes the
    /// line. Never Return, never a shortcut: nothing is submitted.
    public func keyDeliveryProbe(_ text: String, into target: SkydiveTarget) async -> (KeyProbeOutcome, cleared: Bool) {
        guard case .inserted = await insert(text, into: target), let app = running else {
            return (.refused(.noField), false)
        }
        let scan = scan(app, collectNames: false)
        guard case .success(let index) = SkydiveComposer.choose(scan.fields.map(\.candidate)) else {
            return (.refused(.changed), clearTestText(text, in: target))
        }
        let field = scan.fields[index].element
        guard SkydiveAX.string(field, kAXValueAttribute) == text else { return (.refused(.changed), false) }
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        Self.postKey(47, to: app.processIdentifier)          // kVK_ANSI_Period
        try? await Task.sleep(for: .milliseconds(400))
        let value = SkydiveAX.string(field, kAXValueAttribute)
        let outcome: KeyProbeOutcome = value == text + "." ? .reached : value == text ? .didNotReach : .unclear
        var cleared = false
        if value == text || value == text + ".", SkydiveAX.settable(field, kAXValueAttribute) {
            _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
            cleared = SkydiveAX.string(field, kAXValueAttribute)?.isEmpty ?? false
        }
        return (outcome, cleared)
    }

    /// One key, down and up, to one process only. A private event source, so the keys
    /// the owner is holding never mix in.
    static func postKey(_ keyCode: CGKeyCode, to pid: pid_t) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { continue }
            event.flags = []
            event.postToPid(pid)
        }
    }

    // MARK: Diagnostic cleanup

    /// Removes the owner's test text: only when the field holds exactly that text. True when the field reads empty after.
    public func clearTestText(_ text: String, in target: SkydiveTarget) -> Bool {
        guard let app = running, app.processIdentifier == target.pid, app.launchDate == target.launchedAt else { return false }
        let scan = scan(app, collectNames: false)
        guard case .success(let index) = SkydiveComposer.choose(scan.fields.map(\.candidate)) else { return false }
        let field = scan.fields[index].element
        guard SkydiveAX.string(field, kAXValueAttribute) == text, SkydiveAX.settable(field, kAXValueAttribute) else { return false }
        _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
        return SkydiveAX.string(field, kAXValueAttribute)?.isEmpty ?? false
    }

    // MARK: Scan

    struct Field {
        var candidate: ComposerCandidate
        var element: AXUIElement
    }

    struct Button {
        var kind: ComposerButtonKind
        var enabled: Bool?
        var element: AXUIElement
    }

    struct Scan {
        var windows = 0
        var launcher: AXUIElement?
        var dialogs = 0
        var dialogKinds: [ComposerButtonKind] = []
        var fields: [Field] = []
        var buttons: [Button] = []
        var names: [String] = []
        var longLabels = 0
        var elements = 0
        var truncated = false
        var problem: ComposerProblem?
        var windowNotes: [String] = []
        /// Skydive draws its prompt placeholder as text in the launcher.
        var placeholderShowing = false
        /// The launcher's role counts: its shape, without any text.
        var launcherRoles: [String: Int] = [:]
        var fieldActions: [String] = []
        var pressables: [String] = []

        var sendButton: Button? {
            let sends = buttons.filter { $0.kind == .send }
            return sends.count == 1 ? sends.first : nil
        }
    }

    /// Roles where a conversation lives: never descended into.
    static let skippedRoles: Set<String> = [
        kAXStaticTextRole as String, "AXWebArea", kAXTableRole as String, kAXOutlineRole as String,
        kAXListRole as String, kAXImageRole as String,
    ]
    static let fieldRoles: Set<String> = [kAXTextAreaRole as String, kAXTextFieldRole as String, "AXComboBox"]

    /// What a bounded walk of one window found.
    struct Walk {
        var fields: [Field] = []
        var buttons: [Button] = []
        var names: Set<String> = []
        var longLabels = 0
        var elements = 0
        var sheets = 0
        var roles: [String: Int] = [:]
        /// Static texts equal to Skydive's placeholder (compared only, never kept). Launcher only.
        var placeholderTexts = 0
        /// Launcher only: the prompt field's Accessibility actions, and other elements that
        /// can be pressed or confirmed (role, actions, enabled, a short label if any).
        var fieldActions: [String] = []
        var pressables: [String] = []
        var finished = true
    }

    private func scan(_ app: NSRunningApplication, collectNames: Bool) -> Scan {
        var result = Scan()
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, Self.messagingTimeout)
        guard let windows = SkydiveAX.elements(root, kAXWindowsAttribute), !windows.isEmpty else {
            result.problem = .noPanel
            return result
        }
        result.windows = windows.count
        let deadline = Date().addingTimeInterval(Self.readDeadline)
        var budget = Self.elementBudget
        // Only the launcher panel takes text (its title compared, never kept). Skydive's own
        // panels report themselves as dialogs, so a window counts as a blocking prompt only
        // when it offers a prompt's button (Allow, Upgrade, Sign in, ...), or a sheet shows.
        let isLauncher = windows.map { SkydiveAX.string($0, kAXTitleAttribute) == SkydiveApp.launcherTitle }
        let launcherIndexes = isLauncher.indices.filter { isLauncher[$0] }
        let order = launcherIndexes + windows.indices.filter { !isLauncher[$0] }
        var names: Set<String> = []
        for index in order {
            let window = windows[index]
            let walk = walk(window, launcher: isLauncher[index], collectNames: collectNames, budget: &budget, deadline: deadline)
            result.elements += walk.elements
            result.windowNotes.append(Self.note(window, walk, launcher: isLauncher[index]))
            if !walk.finished {
                result.truncated = true
                result.problem = .timedOut
                return result
            }
            let prompts = walk.buttons.filter { $0.kind == .prompt }.count
            if walk.sheets > 0 || (!isLauncher[index] && prompts > 0) {
                result.dialogs += 1
                result.dialogKinds.append(.prompt)
            }
            if isLauncher[index], launcherIndexes.count == 1 {
                result.launcher = window
                result.fields = walk.fields
                result.buttons = walk.buttons
                result.longLabels = walk.longLabels
                result.placeholderShowing = walk.placeholderTexts > 0
                result.launcherRoles = walk.roles
                result.fieldActions = walk.fieldActions
                result.pressables = walk.pressables
                names.formUnion(walk.names)
            }
        }
        result.names = names.sorted()
        if launcherIndexes.count != 1 { result.problem = launcherIndexes.isEmpty ? .noPanel : .ambiguous }
        return result
    }

    private func walk(_ window: AXUIElement, launcher: Bool, collectNames: Bool, budget: inout Int, deadline: Date) -> Walk {
        var walk = Walk()
        var stack: [(AXUIElement, Int)] = [(window, 0)]
        while let (element, depth) = stack.popLast() {
            if budget <= 0 || Date() > deadline {
                walk.finished = false
                return walk
            }
            budget -= 1
            walk.elements += 1
            AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
            let role = SkydiveAX.string(element, kAXRoleAttribute)
            if let role { walk.roles[role.replacingOccurrences(of: "AX", with: ""), default: 0] += 1 }
            if role == kAXSheetRole as String { walk.sheets += 1 }
            // Only in the launcher, and only compared with Skydive's own placeholder.
            if launcher, role == kAXStaticTextRole as String,
               SkydiveComposer.placeholderMatches(SkydiveAX.string(element, kAXValueAttribute)) {
                walk.placeholderTexts += 1
                continue
            }
            if let role, Self.fieldRoles.contains(role) {
                let subrole = SkydiveAX.string(element, kAXSubroleAttribute)
                let secure = subrole == kAXSecureTextFieldSubrole as String
                let candidate = ComposerCandidate(
                    role: role, secure: secure, enabled: SkydiveAX.bool(element, kAXEnabledAttribute) ?? true,
                    valueSettable: SkydiveAX.settable(element, kAXValueAttribute) || SkydiveAX.settable(element, kAXSelectedTextAttribute),
                    characterCount: secure ? nil : SkydiveAX.number(element, kAXNumberOfCharactersAttribute),
                    placeholderMatches: SkydiveComposer.placeholderMatches(SkydiveAX.string(element, kAXPlaceholderValueAttribute)))
                walk.fields.append(Field(candidate: candidate, element: element))
                if launcher { walk.fieldActions = Self.actionNames(element) }
                continue
            }
            if role == kAXButtonRole as String || role == "AXMenuButton" {
                for attribute in [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute] {
                    guard let label = SkydiveAX.string(element, attribute), !label.isEmpty else { continue }
                    let kind = SkydiveComposer.kind(forLabel: label)
                    walk.buttons.append(Button(kind: kind, enabled: SkydiveAX.bool(element, kAXEnabledAttribute), element: element))
                    if collectNames {
                        if SkydiveComposer.isChromeLabel(label) { walk.names.insert(label.trimmingCharacters(in: .whitespaces)) }
                        else { walk.longLabels += 1 }
                    }
                    break
                }
                continue
            }
            if launcher, let role, role != kAXWindowRole as String {
                let actions = Self.actionNames(element)
                if actions.contains(kAXPressAction as String) || actions.contains(kAXConfirmAction as String) {
                    walk.pressables.append(Self.pressableNote(element, role: role, actions: actions))
                }
            }
            if let role, Self.skippedRoles.contains(role) { continue }
            guard depth < Self.depthLimit, let children = SkydiveAX.elements(element, kAXChildrenAttribute) else { continue }
            for child in children.reversed() { stack.append((child, depth + 1)) }
        }
        return walk
    }

    static func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let list = names as? [String] else { return [] }
        return list.map { $0.replacingOccurrences(of: "AX", with: "") }
    }

    /// "Unknown[Press en=1 label=none]": a short control name only, never longer text.
    static func pressableNote(_ element: AXUIElement, role: String, actions: [String]) -> String {
        var label = "none"
        for attribute in [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute] {
            guard let text = SkydiveAX.string(element, attribute), !text.isEmpty else { continue }
            label = SkydiveComposer.isChromeLabel(text) ? text.trimmingCharacters(in: .whitespaces) : "long"
            break
        }
        let enabled = SkydiveAX.bool(element, kAXEnabledAttribute).map { $0 ? "1" : "0" } ?? "?"
        return "\(role.replacingOccurrences(of: "AX", with: ""))[\(actions.joined(separator: "+")) en=\(enabled) label=\(label)]"
    }

    /// "SystemDialog*[420x96 f=1 b=3 p=0 e=12 Group:4,Button:3]": no title, no text.
    static func note(_ window: AXUIElement, _ walk: Walk, launcher: Bool) -> String {
        let subrole = (SkydiveAX.string(window, kAXSubroleAttribute) ?? "none").replacingOccurrences(of: "AX", with: "")
        var size = CGSize.zero
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &value) == .success, let value,
           CFGetTypeID(value) == AXValueGetTypeID() {
            AXValueGetValue(value as! AXValue, .cgSize, &size)
        }
        let roles = walk.roles.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key):\($0.value)" }.joined(separator: ",")
        let prompts = walk.buttons.filter { $0.kind == .prompt }.count
        return "\(subrole)\(launcher ? "*" : "")[\(Int(size.width))x\(Int(size.height)) f=\(walk.fields.count) "
            + "b=\(walk.buttons.count) p=\(prompts) e=\(walk.elements) \(roles)]"
    }
}
