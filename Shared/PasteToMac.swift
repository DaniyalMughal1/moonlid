import Foundation

// Paste to Mac: the iPhone's own clipboard, typed into the Mac's focused
// field after a preview, only from a user-initiated paste (PasteButton,
// UIPasteControl or the system Paste command). One plain line may be typed
// as is; anything with a line break, tab or control character goes to
// review first (Make One Line, or the Mac's clipboard so the person pastes
// it there themselves). Nothing typed ever holds a Return, and nothing is
// pressed after it. Pure values, unit-tested on macOS (PasteToMacPolicyTests).

enum PasteToMacPolicy {
    /// Longer text belongs on the Mac's clipboard, not typed key by key.
    static let maxCharacters = 2_000

    enum Problem: Equatable, Sendable { case newline, tab, control }

    enum Verdict: Equatable, Sendable {
        /// One plain line: may be typed after the preview.
        case typeable(String)
        /// Review first; never typed as is.
        case review(String, [Problem])
        case empty
        case tooLong(count: Int)
    }

    static func check(_ text: String) -> Verdict {
        if text.unicodeScalars.allSatisfy({ isWhitespaceOrLineBreak($0) }) { return .empty }
        if text.count > maxCharacters { return .tooLong(count: text.count) }
        let found = problems(text)
        return found.isEmpty ? .typeable(text) : .review(text, found)
    }

    /// In a fixed order: newline, tab, control.
    static func problems(_ text: String) -> [Problem] {
        var newline = false, tab = false, control = false
        for scalar in text.unicodeScalars {
            if isLineBreak(scalar) { newline = true } else if scalar == "\t" { tab = true } else if isControl(scalar) { control = true }
        }
        return (newline ? [.newline] : []) + (tab ? [.tab] : []) + (control ? [.control] : [])
    }

    /// Lines joined with one space (blank ones dropped), tabs as spaces, control characters removed.
    static func oneLine(_ text: String) -> String {
        var lines: [String] = []
        var current = String.UnicodeScalarView()
        func flush() {
            let line = String(current)
            if !line.unicodeScalars.allSatisfy({ isWhitespaceOrLineBreak($0) }) { lines.append(line) }
            current = String.UnicodeScalarView()
        }
        for scalar in text.unicodeScalars {
            if isLineBreak(scalar) { flush(); continue }
            if scalar == "\t" { current.append(" "); continue }
            if isControl(scalar) { continue }
            current.append(scalar)
        }
        flush()
        return lines.joined(separator: " ")
    }

    static func isLineBreak(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029: return true
        default: return false
        }
    }

    /// C0/C1 controls and DEL (other than tab and line breaks), and the bidi
    /// overrides and isolates that make text read differently than it runs.
    static func isControl(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069: return true
        default: return false
        }
    }

    private static func isWhitespaceOrLineBreak(_ s: Unicode.Scalar) -> Bool {
        isLineBreak(s) || s.properties.isWhitespace
    }
}
