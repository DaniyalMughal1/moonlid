import Foundation

// Skydive's prompt field ("composer"), as Moonlid identifies it through
// macOS Accessibility. These are the rules only; SkydivePanelWriter (Mac)
// does the bounded reads. Text a conversation could contain is never read:
// a field is described by its role, flags and character count, and buttons
// by a fixed table of short English labels.

/// One editable text element in Skydive's panel, described without its contents.
public struct ComposerCandidate: Equatable, Sendable {
    public var role: String
    public var secure: Bool
    public var enabled: Bool
    /// Its value can be set through Accessibility.
    public var valueSettable: Bool
    /// From AXNumberOfCharacters; nil when it couldn't be read.
    public var characterCount: Int?
    /// Its placeholder is Skydive's own prompt placeholder.
    public var placeholderMatches: Bool

    public init(role: String, secure: Bool, enabled: Bool, valueSettable: Bool, characterCount: Int?, placeholderMatches: Bool) {
        self.role = role
        self.secure = secure
        self.enabled = enabled
        self.valueSettable = valueSettable
        self.characterCount = characterCount
        self.placeholderMatches = placeholderMatches
    }

    public var editable: Bool { !secure && enabled && valueSettable }
}

public enum ComposerButtonKind: String, Equatable, Sendable {
    /// Skydive's own send control.
    case send
    /// A permission, usage-limit or sign-in prompt is showing: nothing is typed then.
    case prompt
    case other
}

public enum ComposerProblem: Error, Equatable, Sendable {
    case notRunning
    case noAccessibility
    case unsupportedLanguage
    case noPanel
    case noField
    case ambiguous
    case secure
    case notEditable
    /// Something is already typed there: Moonlid never edits an existing draft.
    case notEmpty
    case unreadable
    case promptShowing
    case timedOut
    /// Skydive relaunched, or the field changed between the check and the write.
    case changed

    public var message: String {
        switch self {
        case .notRunning: "Skydive isn't running"
        case .noAccessibility: "Moonlid needs Accessibility on the Mac"
        case .unsupportedLanguage: "Skydive runs in a language Moonlid can't check yet"
        case .noPanel: "Skydive's panel isn't open"
        case .noField: "Skydive's prompt field isn't showing"
        case .ambiguous: "More than one text field in Skydive's panel; Moonlid won't guess"
        case .secure: "That's a secure field"
        case .notEditable: "Skydive's prompt field can't be written to"
        case .notEmpty: "Something is already typed in Skydive's field; Moonlid won't change it"
        case .unreadable: "Skydive's prompt field can't be read back"
        case .promptShowing: "Skydive is showing a prompt, dialog or notice; answer or dismiss it on the Mac first"
        case .timedOut: "Skydive didn't answer in time"
        case .changed: "Skydive's panel changed; nothing was typed"
        }
    }
}

public enum SkydiveComposer {
    /// Skydive's prompt placeholder (26.1214, English). A hint: one editable field alone also qualifies.
    public static let placeholders: Set<String> = ["type to skydive while it controls your apps"]

    /// Exact labels only, case and surrounding space ignored.
    static let sendLabels: Set<String> = ["send", "send message", "send prompt", "submit", "send to skydive"]
    static let promptLabels: Set<String> = [
        "allow", "allow once", "always allow", "don't allow", "deny", "approve", "reject", "upgrade", "upgrade plan",
        "try again", "sign in", "log in", "continue", "ok", "not now",
        // Skydive 26.1214 shows a dismissible usage notice over its prompt (Check Panel, 2026-12-18).
        "dismiss usage notice", "dismiss notice",
    ]

    public static func normalized(_ label: String) -> String {
        label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
    }

    public static func placeholderMatches(_ placeholder: String?) -> Bool {
        guard let placeholder else { return false }
        let key = normalized(placeholder).trimmingCharacters(in: CharacterSet(charactersIn: ".…"))
        return placeholders.contains(key)
    }

    public static func kind(forLabel label: String) -> ComposerButtonKind {
        let key = normalized(label)
        if sendLabels.contains(key) { return .send }
        if promptLabels.contains(key) { return .prompt }
        return .other
    }

    /// A label short enough to be a control's name, not a message: shown in the
    /// owner's diagnostic only. Longer labels are counted, never shown.
    public static func isChromeLabel(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 24 && trimmed.split(separator: " ").count <= 3
    }

    /// The one field to write into, or why there's none. Prefers the field with
    /// Skydive's own placeholder; otherwise the only editable field.
    public static func choose(_ candidates: [ComposerCandidate]) -> Result<Int, ComposerProblem> {
        let editable = candidates.indices.filter { candidates[$0].editable }
        let named = editable.filter { candidates[$0].placeholderMatches }
        let index: Int
        if named.count == 1 {
            index = named[0]
        } else if named.count > 1 {
            return .failure(.ambiguous)
        } else if editable.count == 1 {
            index = editable[0]
        } else if editable.count > 1 {
            return .failure(.ambiguous)
        } else if candidates.contains(where: { $0.secure }) && candidates.allSatisfy({ $0.secure || !$0.enabled }) {
            return .failure(.secure)
        } else if !candidates.isEmpty {
            return .failure(.notEditable)
        } else {
            return .failure(.noField)
        }
        return .success(index)
    }

    /// Skydive drew its own placeholder text and hid it once the text arrived: its
    /// field took the text as a draft. nil when no placeholder was showing to begin with.
    public static func recognized(placeholderBefore: Bool, placeholderAfter: Bool) -> Bool? {
        placeholderBefore ? !placeholderAfter : nil
    }

    /// Skydive's launcher changed shape when the text arrived (a role count other than the
    /// field's own): its UI reacted to the draft. nil when nothing changed: can't tell.
    public static func recognized(launcherBefore: [String: Int], launcherAfter: [String: Int]) -> Bool? {
        launcherBefore == launcherAfter ? nil : true
    }

    /// Ready to type into: one empty, editable, non-secure field and no prompt.
    public static func readyField(_ candidates: [ComposerCandidate], buttons: [ComposerButtonKind]) -> Result<Int, ComposerProblem> {
        if buttons.contains(.prompt) { return .failure(.promptShowing) }
        switch choose(candidates) {
        case .failure(let problem): return .failure(problem)
        case .success(let index):
            guard let count = candidates[index].characterCount else { return .failure(.unreadable) }
            return count == 0 ? .success(index) : .failure(.notEmpty)
        }
    }

    /// Whether Skydive took the typed text as its own draft, from its Send
    /// control: off when empty and on after the write means yes. nil: can't tell.
    public static func recognized(sendBefore: Bool?, sendAfter: Bool?) -> Bool? {
        guard let after = sendAfter else { return nil }
        if after == false { return false }
        guard let before = sendBefore else { return nil }
        return before == false ? true : nil
    }
}
