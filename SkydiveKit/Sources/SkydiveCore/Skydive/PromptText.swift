import Foundation

/// Text the owner reviewed on the phone and wants inserted into Skydive's
/// field. Single line, Unicode preserved exactly, no characters that could
/// act as keys (Return would submit, Tab would move focus).
public struct ReviewedPrompt: Equatable, Sendable {
    public let text: String
    /// Identifies this exact reviewed text; an insert is sent at most once per revision.
    public let revision: UInt64

    fileprivate init(text: String, revision: UInt64) {
        self.text = text
        self.revision = revision
    }
}

public enum PromptRejection: Error, Equatable, Sendable, CustomStringConvertible {
    case empty
    case tooLong(limit: Int)
    case lineBreak
    case tab
    case controlCharacter(UInt32)

    public var description: String {
        switch self {
        case .empty: "Type something first."
        case .tooLong(let limit): "Keep it under \(limit) characters."
        case .lineBreak: "Line breaks aren't sent; Return would submit. Keep it on one line."
        case .tab: "Tabs aren't sent; Tab would move focus."
        case .controlCharacter(let v): String(format: "Contains a control character (U+%04X).", v)
        }
    }
}

public enum PromptText {
    public static let maxLength = 4000

    /// Validates without altering the text: no trimming, no normalization.
    public static func review(_ text: String, revision: UInt64) -> Result<ReviewedPrompt, PromptRejection> {
        if text.unicodeScalars.allSatisfy({ CharacterSet.whitespaces.contains($0) }) { return .failure(.empty) }
        if text.count > maxLength { return .failure(.tooLong(limit: maxLength)) }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x0D, 0x0B, 0x0C, 0x85, 0x2028, 0x2029:
                return .failure(.lineBreak)
            case 0x09:
                return .failure(.tab)
            case 0x00...0x1F, 0x7F, 0x80...0x9F:
                return .failure(.controlCharacter(scalar.value))
            default:
                continue
            }
        }
        return .success(ReviewedPrompt(text: text, revision: revision))
    }
}
