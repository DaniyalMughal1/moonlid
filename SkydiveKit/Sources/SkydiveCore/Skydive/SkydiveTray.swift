import Foundation

/// A key plus modifiers, in macOS virtual key codes (Carbon `kVK_*`).
public struct KeyCombo: Codable, Equatable, Hashable, Sendable {
    public struct Modifiers: OptionSet, Codable, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let control = Modifiers(rawValue: 1 << 0)
        public static let option = Modifiers(rawValue: 1 << 1)
        public static let shift = Modifiers(rawValue: 1 << 2)
        public static let command = Modifiers(rawValue: 1 << 3)
    }

    public var keyCode: UInt16
    public var modifiers: Modifiers
    public var keyLabel: String

    public init(keyCode: UInt16, modifiers: Modifiers, keyLabel: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyLabel = keyLabel
    }

    /// Skydive's usual shortcut. The owner sets the actual one in the tray settings.
    public static let controlSpace = KeyCombo(keyCode: 0x31, modifiers: [.control], keyLabel: "Space")
    public static let returnKey = KeyCombo(keyCode: 0x24, modifiers: [], keyLabel: "Return")
    public static let escape = KeyCombo(keyCode: 0x35, modifiers: [], keyLabel: "Esc")

    public var label: String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("Control") }
        if modifiers.contains(.option) { parts.append("Option") }
        if modifiers.contains(.shift) { parts.append("Shift") }
        if modifiers.contains(.command) { parts.append("Command") }
        parts.append(keyLabel)
        return parts.joined(separator: "–")
    }
}

extension KeyCombo {
    /// USB HID keyboard-page usage MeowDisplay's `keyboard` message carries.
    /// An exact table of macOS virtual key codes (US ANSI positions); nil for
    /// any key not in it: never guessed.
    public var hidUsage: Int? { Self.hidUsageByKeyCode[keyCode] }

    /// macOS virtual key code (kVK_*) → USB HID usage (page 0x07).
    public static let hidUsageByKeyCode: [UInt16: Int] = [
        0x00: 0x04, 0x0B: 0x05, 0x08: 0x06, 0x02: 0x07, 0x0E: 0x08, 0x03: 0x09, 0x05: 0x0A, 0x04: 0x0B, // A B C D E F G H
        0x22: 0x0C, 0x26: 0x0D, 0x28: 0x0E, 0x25: 0x0F, 0x2E: 0x10, 0x2D: 0x11, 0x1F: 0x12, 0x23: 0x13, // I J K L M N O P
        0x0C: 0x14, 0x0F: 0x15, 0x01: 0x16, 0x11: 0x17, 0x20: 0x18, 0x09: 0x19, 0x0D: 0x1A, 0x07: 0x1B, // Q R S T U V W X
        0x10: 0x1C, 0x06: 0x1D,                                                                         // Y Z
        0x12: 0x1E, 0x13: 0x1F, 0x14: 0x20, 0x15: 0x21, 0x17: 0x22, 0x16: 0x23, 0x1A: 0x24, 0x1C: 0x25, // 1 2 3 4 5 6 7 8
        0x19: 0x26, 0x1D: 0x27,                                                                         // 9 0
        0x24: 0x28, 0x35: 0x29, 0x33: 0x2A, 0x30: 0x2B, 0x31: 0x2C,                                     // Return Esc Delete Tab Space
        0x1B: 0x2D, 0x18: 0x2E, 0x21: 0x2F, 0x1E: 0x30, 0x2A: 0x31, 0x29: 0x33, 0x27: 0x34, 0x32: 0x35, // - = [ ] \ ; ' `
        0x2B: 0x36, 0x2F: 0x37, 0x2C: 0x38,                                                             // , . /
        0x7A: 0x3A, 0x78: 0x3B, 0x63: 0x3C, 0x76: 0x3D, 0x60: 0x3E, 0x61: 0x3F,                         // F1-F6
        0x62: 0x40, 0x64: 0x41, 0x65: 0x42, 0x6D: 0x43, 0x67: 0x44, 0x6F: 0x45,                         // F7-F12
        0x7C: 0x4F, 0x7B: 0x50, 0x7D: 0x51, 0x7E: 0x52,                                                 // Right Left Down Up
    ]

    /// Compact form for status lines: "⌘D", "⌃Space".
    public var symbolLabel: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + keyLabel
    }

    /// Command–D: Skydive's and Claude Desktop's dictation toggle (verify per install).
    public static let commandD = KeyCombo(keyCode: 0x02, modifiers: [.command], keyLabel: "D")

    /// Modifier names as the wire spells them.
    public var wireModifiers: [String] {
        var names: [String] = []
        if modifiers.contains(.control) { names.append("control") }
        if modifiers.contains(.option) { names.append("option") }
        if modifiers.contains(.shift) { names.append("shift") }
        if modifiers.contains(.command) { names.append("command") }
        return names
    }
}

/// The submission gesture the owner proved works in the §1 interaction test.
/// nil in settings until recorded: Submit stays unavailable until then.
public enum SubmitGesture: String, Codable, Sendable, CaseIterable {
    case returnKey

    public var combo: KeyCombo {
        switch self {
        case .returnKey: .returnKey
        }
    }
}

public struct SkydiveTraySettings: Codable, Equatable, Sendable {
    public var shortcut: KeyCombo
    public var submitGesture: SubmitGesture?

    public init(shortcut: KeyCombo = .controlSpace, submitGesture: SubmitGesture? = nil) {
        self.shortcut = shortcut
        self.submitGesture = submitGesture
    }
}

public enum TrayMode: String, Codable, Sendable { case observe, control }

/// What the tray asks the transport to send. Each maps to an existing
/// upstream input message (key event, text insertion); nothing new on the wire.
public enum TrayCommand: Equatable, Sendable {
    case sendKey(KeyCombo)
    case insertText(revision: UInt64, text: String)
    /// OpenAI's documented fallback: Esc twice within one second. May clear a draft.
    case escapeTwice
}

public enum TrayEvent: Equatable, Sendable {
    case setMode(TrayMode)
    /// The Mac granted or revoked input for this phone.
    case controlAuthorized(Bool)
    case draftEdited(String)
    /// A tap was forwarded to the Mac in Control mode (e.g. into Skydive's field).
    case tapForwarded
    case tapShortcut
    case tapInsert
    /// The transport's report for an insert. nil = unknown (sent, no confirmation).
    case insertReported(revision: UInt64, delivered: Bool?)
    case tapSubmit
    case tapEscapeTwice
    /// Focus, screen, geometry or session changed under the user.
    case contextChanged
    case connectionLost
    case connectionRestored
}

/// The Skydive tray's rules, independent of UI and transport.
///
/// - Starts in Observe. Input goes out only in Control, with the Mac's
///   authorization and a live picture.
/// - Insert sends reviewed text once per draft revision, never retried.
/// - Submit is a separate tap, available only after that text was inserted,
///   with the gesture the owner proved, and is cancelled by any context change.
/// - Losing the picture disables input and says Skydive's state is unknown.
public struct SkydiveTrayState: Equatable, Sendable {
    public enum InsertState: Equatable, Sendable {
        case idle
        case sending(UInt64)
        case sent(UInt64)
        case failed(UInt64, String)
        /// Possibly delivered: never resent automatically.
        case uncertain(UInt64)
    }

    public private(set) var mode: TrayMode = .observe
    public private(set) var connectionLive = true
    public private(set) var controlAuthorized = false
    public private(set) var draft = ""
    public private(set) var draftRevision: UInt64 = 0
    public private(set) var insert: InsertState = .idle
    /// The revision Submit may follow, once.
    public private(set) var submitArmedFor: UInt64?
    /// A tap went to the Mac since the last context change (the field was focused).
    public private(set) var focusTapSinceChange = false
    public private(set) var note: String?
    public var settings: SkydiveTraySettings
    private var lastShortcutAt: Date?
    /// Pressing the shortcut again quickly may minimize the panel.
    public static let shortcutCooldown: TimeInterval = 1.5

    public init(settings: SkydiveTraySettings = .init()) {
        self.settings = settings
    }

    public var canSendInput: Bool { mode == .control && connectionLive && controlAuthorized }

    public var statusLine: String {
        if !connectionLive { return "Connection lost · Skydive status unknown" }
        if mode == .observe { return "Observe · taps stay on this phone" }
        if !controlAuthorized { return "Control requested · waiting for the Mac to allow input" }
        return "Control · taps go to the Mac"
    }

    public var insertEnabled: Bool {
        guard canSendInput, focusTapSinceChange, case .success = PromptText.review(draft, revision: draftRevision) else { return false }
        switch insert {
        case .idle: return true
        case .sending(let r), .sent(let r), .failed(let r, _), .uncertain(let r): return r != draftRevision
        }
    }

    public var submitEnabled: Bool {
        canSendInput && settings.submitGesture != nil && submitArmedFor == draftRevision && submitArmedFor != nil
    }

    public var insertDisabledReason: String? {
        if !connectionLive { return "No live picture." }
        if mode == .observe { return "Switch to Control first." }
        if !controlAuthorized { return "The Mac hasn't allowed input from this phone." }
        if !focusTapSinceChange { return "Tap Skydive's text field in the picture first." }
        if case .failure(let why) = PromptText.review(draft, revision: draftRevision) { return why.description }
        if !insertEnabled { return "Already sent this text. Edit it to send again." }
        return nil
    }

    public var submitDisabledReason: String? {
        if settings.submitGesture == nil { return "Record the submit gesture that worked in the setup test (Settings)." }
        if submitArmedFor != draftRevision || submitArmedFor == nil { return "Insert the text and check it in the picture first." }
        if !canSendInput { return insertDisabledReason }
        return nil
    }

    // MARK: Reducer

    public mutating func handle(_ event: TrayEvent, now: Date) -> [TrayCommand] {
        note = nil
        switch event {
        case .setMode(let newMode):
            mode = newMode
            if newMode == .observe { cancelPending() }
            return []

        case .controlAuthorized(let granted):
            controlAuthorized = granted
            if !granted { cancelPending() }
            return []

        case .draftEdited(let text):
            guard text != draft else { return [] }
            draft = text
            draftRevision &+= 1
            submitArmedFor = nil
            return []

        case .tapForwarded:
            if canSendInput { focusTapSinceChange = true }
            return []

        case .tapShortcut:
            guard canSendInput else { note = insertDisabledReason; return [] }
            if let last = lastShortcutAt, now.timeIntervalSince(last) < Self.shortcutCooldown {
                note = "Sent a moment ago. Pressing it again can minimize Skydive; check the picture."
                return []
            }
            lastShortcutAt = now
            // Opening or toggling Skydive moves focus.
            cancelPending()
            note = "Sent \(settings.shortcut.label) once. Check the picture for the result."
            return [.sendKey(settings.shortcut)]

        case .tapInsert:
            guard insertEnabled else { note = insertDisabledReason; return [] }
            guard case .success(let reviewed) = PromptText.review(draft, revision: draftRevision) else { return [] }
            insert = .sending(reviewed.revision)
            submitArmedFor = nil
            return [.insertText(revision: reviewed.revision, text: reviewed.text)]

        case .insertReported(let revision, let delivered):
            guard case .sending(let pending) = insert, pending == revision else { return [] }
            switch delivered {
            case true?:
                insert = .sent(revision)
                if revision == draftRevision { submitArmedFor = revision }
                note = "Inserted. Check the text in the picture before submitting."
            case false?:
                insert = .failed(revision, "not delivered")
                note = "Not delivered. Nothing was submitted."
            case nil:
                insert = .uncertain(revision)
                note = "Delivery unknown. Look at the field; it won't be resent automatically."
            }
            return []

        case .tapSubmit:
            guard submitEnabled, let gesture = settings.submitGesture else { note = submitDisabledReason; return [] }
            // One submit per inserted revision.
            submitArmedFor = nil
            note = "Submitted with \(gesture.combo.label). Watch Skydive in the picture."
            return [.sendKey(gesture.combo)]

        case .tapEscapeTwice:
            guard canSendInput else { note = insertDisabledReason; return [] }
            cancelPending()
            note = "Sent Esc twice. This can clear a draft. Check the picture to see whether Skydive stopped."
            return [.escapeTwice]

        case .contextChanged:
            cancelPending()
            return []

        case .connectionLost:
            connectionLive = false
            mode = .observe
            cancelPending()
            return []

        case .connectionRestored:
            // Reconnect in Observe with a fresh picture; nothing pending survives.
            connectionLive = true
            mode = .observe
            cancelPending()
            return []
        }
    }

    private mutating func cancelPending() {
        submitArmedFor = nil
        focusTapSinceChange = false
        if case .sending(let r) = insert { insert = .uncertain(r) }
    }
}
