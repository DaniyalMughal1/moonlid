// OrderedJSON: a strict RFC 8259 JSON value that keeps a settings file the way
// it was written. Object members stay in their original order, numbers keep
// their original text (so `1.0`, `1e3` and 30-digit integers round-trip
// exactly), and the pretty printer writes the style Claude Code itself uses:
// 2-space indentation, `": "` between key and value, and a trailing newline.
//
// Duplicate keys: RFC 8259 only says names SHOULD be unique. By default the
// parser keeps every duplicate member, in order, so nothing the user wrote is
// lost when the document is printed again, and reports each one (as a JSON
// Pointer) in `OrderedJSONParseResult.duplicateKeys`. Lookups by key return the
// last member with that key, which is what JavaScript's `JSON.parse` (and so
// Claude Code) does. Pass `duplicateKeys: .reject` to fail on them instead.
//
// Strings compare by Unicode scalars, not by Swift's canonical equivalence, so
// "é" written precomposed and decomposed are different keys, as in JSON.

import Foundation

/// One JSON value. `Equatable` is exact: numbers compare by their text
/// (`1.0 != 1`), strings and keys by Unicode scalars, objects by member order.
public enum OrderedJSON: Sendable {
    case null
    case bool(Bool)
    case number(OrderedJSONNumber)
    case string(String)
    case array([OrderedJSON])
    case object([OrderedJSONMember])
}

/// One `"key": value` pair of a JSON object.
public struct OrderedJSONMember: Sendable, Equatable {
    public var key: String
    public var value: OrderedJSON

    public init(_ key: String, _ value: OrderedJSON) {
        self.key = key
        self.value = value
    }

    public static func == (lhs: OrderedJSONMember, rhs: OrderedJSONMember) -> Bool {
        OrderedJSON.sameText(lhs.key, rhs.key) && lhs.value == rhs.value
    }
}

/// A JSON number kept as its original, grammar-checked text.
public struct OrderedJSONNumber: Sendable, Hashable, CustomStringConvertible {
    /// The number exactly as written, e.g. `-0`, `1.50`, `1E+3`.
    public let text: String

    /// Accepts only text that matches the RFC 8259 number grammar.
    public init?(_ text: String) {
        let bytes = Array(text.utf8)
        guard OrderedJSONNumber.scan(bytes, from: 0) == bytes.count, !bytes.isEmpty else { return nil }
        self.text = text
    }

    public init(_ value: Int) {
        self.text = String(value)
    }

    init(validatedText: String) {
        self.text = validatedText
    }

    /// The value as an `Int` when the text is a plain integer that fits.
    public var intValue: Int? { Int(text) }

    /// The value as a `Double` (may round; the text itself is never changed).
    public var doubleValue: Double? { Double(text) }

    public var description: String { text }

    /// Returns the index just past a valid number starting at `start`, or nil.
    static func scan(_ bytes: [UInt8], from start: Int) -> Int? {
        var i = start
        let n = bytes.count
        if i < n, bytes[i] == UInt8(ascii: "-") { i += 1 }
        guard i < n else { return nil }
        if bytes[i] == UInt8(ascii: "0") {
            i += 1
        } else if isDigit(bytes[i]) {
            while i < n, isDigit(bytes[i]) { i += 1 }
        } else {
            return nil
        }
        if i < n, bytes[i] == UInt8(ascii: ".") {
            i += 1
            guard i < n, isDigit(bytes[i]) else { return nil }
            while i < n, isDigit(bytes[i]) { i += 1 }
        }
        if i < n, bytes[i] == UInt8(ascii: "e") || bytes[i] == UInt8(ascii: "E") {
            i += 1
            if i < n, bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-") { i += 1 }
            guard i < n, isDigit(bytes[i]) else { return nil }
            while i < n, isDigit(bytes[i]) { i += 1 }
        }
        return i
    }

    static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
}

// MARK: - Equality and access

extension OrderedJSON: Equatable {
    public static func == (lhs: OrderedJSON, rhs: OrderedJSON) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case let (.bool(a), .bool(b)): return a == b
        case let (.number(a), .number(b)): return a == b
        case let (.string(a), .string(b)): return sameText(a, b)
        case let (.array(a), .array(b)): return a == b
        case let (.object(a), .object(b)): return a == b
        default: return false
        }
    }

    /// Exact string comparison (Unicode scalars), unlike `String ==`.
    static func sameText(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.elementsEqual(b.unicodeScalars)
    }
}

extension OrderedJSON {
    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    public var numberValue: OrderedJSONNumber? {
        if case let .number(value) = self { return value }
        return nil
    }

    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public var arrayValue: [OrderedJSON]? {
        if case let .array(value) = self { return value }
        return nil
    }

    public var objectMembers: [OrderedJSONMember]? {
        if case let .object(value) = self { return value }
        return nil
    }

    /// The value of the last member named `key` (JavaScript semantics), or nil
    /// when this is not an object or has no such member.
    public subscript(key: String) -> OrderedJSON? {
        guard case let .object(members) = self else { return nil }
        return members.last(where: { OrderedJSON.sameText($0.key, key) })?.value
    }

    public static func integer(_ value: Int) -> OrderedJSON {
        .number(OrderedJSONNumber(value))
    }
}

// MARK: - Parsing

/// Limits and policies for `OrderedJSON.parse`.
public struct OrderedJSONParseOptions: Sendable, Equatable {
    public enum DuplicateKeys: Sendable, Equatable {
        /// Keep every member, report each duplicate (default).
        case preserve
        /// Fail with `.duplicateKey`.
        case reject
    }

    public static let defaultMaxInputBytes = 8 * 1024 * 1024
    public static let defaultMaxDepth = 128

    /// Larger inputs fail with `.inputTooLarge` before any parsing.
    public var maxInputBytes: Int
    /// Maximum nesting of arrays and objects; `[]` has depth 1.
    public var maxDepth: Int
    public var duplicateKeys: DuplicateKeys

    public init(
        maxInputBytes: Int = OrderedJSONParseOptions.defaultMaxInputBytes,
        maxDepth: Int = OrderedJSONParseOptions.defaultMaxDepth,
        duplicateKeys: DuplicateKeys = .preserve
    ) {
        self.maxInputBytes = maxInputBytes
        self.maxDepth = maxDepth
        self.duplicateKeys = duplicateKeys
    }
}

/// A parsed value plus the duplicate keys it contained.
public struct OrderedJSONParseResult: Sendable, Equatable {
    public let value: OrderedJSON
    /// JSON Pointers (RFC 6901) of every repeated key, e.g. `/hooks` or
    /// `/permissions/allow`, one entry per extra occurrence.
    public let duplicateKeys: [String]
}

/// A parse failure with the byte offset and 1-based line and column where it
/// was found.
public struct OrderedJSONError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Kind: Sendable, Equatable {
        case inputTooLarge(limit: Int)
        case emptyInput
        case byteOrderMark
        case invalidUTF8
        case unexpectedEndOfInput
        case unexpectedCharacter(found: String, expected: String)
        case invalidNumber
        case invalidEscape
        case invalidUnicodeEscape
        case loneSurrogate
        case controlCharacterInString
        case nestingTooDeep(limit: Int)
        case duplicateKey(String)
        case trailingContent
    }

    public let kind: Kind
    public let offset: Int
    public let line: Int
    public let column: Int

    public var description: String {
        let what: String
        switch kind {
        case let .inputTooLarge(limit): what = "the file is larger than \(limit) bytes"
        case .emptyInput: what = "the input is empty"
        case .byteOrderMark: what = "the file starts with a byte order mark, which JSON doesn't allow"
        case .invalidUTF8: what = "the text isn't valid UTF-8"
        case .unexpectedEndOfInput: what = "the JSON ends too early"
        case let .unexpectedCharacter(found, expected): what = "found \(found) where \(expected) was expected"
        case .invalidNumber: what = "a number isn't written the way JSON requires"
        case .invalidEscape: what = "a string has an invalid backslash escape"
        case .invalidUnicodeEscape: what = "a string has an invalid \\u escape"
        case .loneSurrogate: what = "a string has an unpaired UTF-16 surrogate escape"
        case .controlCharacterInString: what = "a string contains an unescaped control character"
        case let .nestingTooDeep(limit): what = "arrays and objects are nested more than \(limit) levels deep"
        case let .duplicateKey(key): what = "the key \"\(key)\" appears twice in one object"
        case .trailingContent: what = "there is extra text after the JSON value"
        }
        return "Invalid JSON at line \(line), column \(column): \(what)."
    }
}

extension OrderedJSON {
    /// Parses one JSON text (RFC 8259). See `OrderedJSONParseOptions`.
    public static func parse(_ data: Data, options: OrderedJSONParseOptions = OrderedJSONParseOptions()) throws -> OrderedJSON {
        try parseReporting(data, options: options).value
    }

    /// Parses one JSON text and also returns the duplicate keys it held.
    public static func parseReporting(_ data: Data, options: OrderedJSONParseOptions = OrderedJSONParseOptions()) throws -> OrderedJSONParseResult {
        let bytes = [UInt8](data)
        if bytes.count > options.maxInputBytes {
            throw OrderedJSONError(kind: .inputTooLarge(limit: options.maxInputBytes), offset: 0, line: 1, column: 1)
        }
        var parser = OrderedJSONParser(bytes: bytes, options: options)
        return try parser.parseDocument()
    }

    /// Parses a Swift string (UTF-8) as JSON.
    public static func parse(_ text: String, options: OrderedJSONParseOptions = OrderedJSONParseOptions()) throws -> OrderedJSON {
        try parse(Data(text.utf8), options: options)
    }
}

private struct OrderedJSONParser {
    let bytes: [UInt8]
    let options: OrderedJSONParseOptions
    var index = 0
    var depth = 0
    var path: [String] = []
    var duplicates: [String] = []

    init(bytes: [UInt8], options: OrderedJSONParseOptions) {
        self.bytes = bytes
        self.options = options
    }

    mutating func parseDocument() throws -> OrderedJSONParseResult {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { throw error(.byteOrderMark, at: 0) }
        try validateUTF8()
        skipWhitespace()
        guard index < bytes.count else { throw error(.emptyInput, at: index) }
        let value = try parseValue()
        skipWhitespace()
        guard index == bytes.count else { throw error(.trailingContent, at: index) }
        return OrderedJSONParseResult(value: value, duplicateKeys: duplicates)
    }

    func validateUTF8() throws {
        var iterator = bytes.makeIterator()
        var decoder = Unicode.UTF8()
        var offset = 0
        while true {
            switch decoder.decode(&iterator) {
            case let .scalarValue(scalar):
                offset += UTF8.width(scalar)
            case .emptyInput:
                return
            case .error:
                throw error(.invalidUTF8, at: offset)
            }
        }
    }

    mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    mutating func parseValue() throws -> OrderedJSON {
        guard index < bytes.count else { throw error(.unexpectedEndOfInput, at: index) }
        switch bytes[index] {
        case UInt8(ascii: "{"): return try parseObject()
        case UInt8(ascii: "["): return try parseArray()
        case UInt8(ascii: "\""): return .string(try parseString())
        case UInt8(ascii: "t"): try expectLiteral("true"); return .bool(true)
        case UInt8(ascii: "f"): try expectLiteral("false"); return .bool(false)
        case UInt8(ascii: "n"): try expectLiteral("null"); return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return .number(try parseNumber())
        default: throw unexpected(expected: "a value")
        }
    }

    mutating func expectLiteral(_ literal: StaticString) throws {
        let start = index
        let expected = literal.withUTF8Buffer { Array($0) }
        guard bytes.count - index >= expected.count, Array(bytes[index..<(index + expected.count)]) == expected else {
            index = start
            throw unexpected(expected: "a value")
        }
        index += expected.count
    }

    mutating func parseNumber() throws -> OrderedJSONNumber {
        let start = index
        guard let end = OrderedJSONNumber.scan(bytes, from: start) else {
            throw error(.invalidNumber, at: start)
        }
        // "01" or "-01": a leading zero followed by more digits.
        if end < bytes.count, OrderedJSONNumber.isDigit(bytes[end]) { throw error(.invalidNumber, at: start) }
        index = end
        return OrderedJSONNumber(validatedText: String(decoding: bytes[start..<end], as: UTF8.self))
    }

    mutating func parseString() throws -> String {
        let quote = index
        index += 1
        var buffer: [UInt8] = []
        while true {
            guard index < bytes.count else { throw error(.unexpectedEndOfInput, at: quote) }
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "\""):
                index += 1
                return String(decoding: buffer, as: UTF8.self)
            case UInt8(ascii: "\\"):
                try parseEscape(into: &buffer)
            case 0x00..<0x20:
                throw error(.controlCharacterInString, at: index)
            default:
                buffer.append(byte)
                index += 1
            }
        }
    }

    mutating func parseEscape(into buffer: inout [UInt8]) throws {
        let start = index
        index += 1
        guard index < bytes.count else { throw error(.unexpectedEndOfInput, at: start) }
        let code = bytes[index]
        index += 1
        switch code {
        case UInt8(ascii: "\""): buffer.append(0x22)
        case UInt8(ascii: "\\"): buffer.append(0x5C)
        case UInt8(ascii: "/"): buffer.append(0x2F)
        case UInt8(ascii: "b"): buffer.append(0x08)
        case UInt8(ascii: "f"): buffer.append(0x0C)
        case UInt8(ascii: "n"): buffer.append(0x0A)
        case UInt8(ascii: "r"): buffer.append(0x0D)
        case UInt8(ascii: "t"): buffer.append(0x09)
        case UInt8(ascii: "u"):
            let unit = try parseHex4(escapeStart: start)
            var scalarValue: UInt32
            switch unit {
            case 0xD800...0xDBFF:
                guard index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") else {
                    throw error(.loneSurrogate, at: start)
                }
                let lowStart = index
                index += 2
                let low = try parseHex4(escapeStart: lowStart)
                guard (0xDC00...0xDFFF).contains(low) else { throw error(.loneSurrogate, at: start) }
                scalarValue = 0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)
            case 0xDC00...0xDFFF:
                throw error(.loneSurrogate, at: start)
            default:
                scalarValue = UInt32(unit)
            }
            guard let scalar = Unicode.Scalar(scalarValue) else { throw error(.invalidUnicodeEscape, at: start) }
            UTF8.encode(scalar) { buffer.append($0) }
        default:
            throw error(.invalidEscape, at: start)
        }
    }

    mutating func parseHex4(escapeStart: Int) throws -> UInt16 {
        guard bytes.count - index >= 4 else { throw error(.invalidUnicodeEscape, at: escapeStart) }
        var value: UInt16 = 0
        for _ in 0..<4 {
            let byte = bytes[index]
            let digit: UInt16
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt16(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt16(byte - UInt8(ascii: "a") + 10)
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt16(byte - UInt8(ascii: "A") + 10)
            default: throw error(.invalidUnicodeEscape, at: escapeStart)
            }
            value = value << 4 | digit
            index += 1
        }
        return value
    }

    mutating func enterContainer() throws {
        depth += 1
        if depth > options.maxDepth { throw error(.nestingTooDeep(limit: options.maxDepth), at: index) }
        index += 1
    }

    mutating func parseArray() throws -> OrderedJSON {
        try enterContainer()
        defer { depth -= 1 }
        var elements: [OrderedJSON] = []
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
            index += 1
            return .array(elements)
        }
        while true {
            skipWhitespace()
            path.append(String(elements.count))
            elements.append(try parseValue())
            path.removeLast()
            skipWhitespace()
            guard index < bytes.count else { throw error(.unexpectedEndOfInput, at: index) }
            switch bytes[index] {
            case UInt8(ascii: ","): index += 1
            case UInt8(ascii: "]"): index += 1; return .array(elements)
            default: throw unexpected(expected: "',' or ']'")
            }
        }
    }

    mutating func parseObject() throws -> OrderedJSON {
        try enterContainer()
        defer { depth -= 1 }
        var members: [OrderedJSONMember] = []
        var seen = Set<[UInt8]>()
        skipWhitespace()
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
            index += 1
            return .object(members)
        }
        while true {
            skipWhitespace()
            guard index < bytes.count else { throw error(.unexpectedEndOfInput, at: index) }
            guard bytes[index] == UInt8(ascii: "\"") else { throw unexpected(expected: "a quoted key") }
            let keyStart = index
            let key = try parseString()
            skipWhitespace()
            guard index < bytes.count else { throw error(.unexpectedEndOfInput, at: index) }
            guard bytes[index] == UInt8(ascii: ":") else { throw unexpected(expected: "':'") }
            index += 1
            skipWhitespace()
            if !seen.insert(Array(key.utf8)).inserted {
                if options.duplicateKeys == .reject { throw error(.duplicateKey(key), at: keyStart) }
                duplicates.append(OrderedJSON.pointer(path + [key]))
            }
            path.append(key)
            let value = try parseValue()
            path.removeLast()
            members.append(OrderedJSONMember(key, value))
            skipWhitespace()
            guard index < bytes.count else { throw error(.unexpectedEndOfInput, at: index) }
            switch bytes[index] {
            case UInt8(ascii: ","): index += 1
            case UInt8(ascii: "}"): index += 1; return .object(members)
            default: throw unexpected(expected: "',' or '}'")
            }
        }
    }

    func unexpected(expected: String) -> OrderedJSONError {
        guard index < bytes.count else { return error(.unexpectedEndOfInput, at: index) }
        let byte = bytes[index]
        let found = (0x21...0x7E).contains(byte) ? "'\(Character(Unicode.Scalar(byte)))'" : String(format: "byte 0x%02X", byte)
        return error(.unexpectedCharacter(found: found, expected: expected), at: index)
    }

    func error(_ kind: OrderedJSONError.Kind, at offset: Int) -> OrderedJSONError {
        var line = 1
        var lineStart = 0
        let end = min(offset, bytes.count)
        for i in 0..<end where bytes[i] == 0x0A {
            line += 1
            lineStart = i + 1
        }
        return OrderedJSONError(kind: kind, offset: offset, line: line, column: offset - lineStart + 1)
    }
}

extension OrderedJSON {
    /// RFC 6901 JSON Pointer for a list of object keys / array indices.
    public static func pointer(_ components: [String]) -> String {
        components.map {
            "/" + $0.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
        }.joined()
    }
}

// MARK: - Printing

extension OrderedJSON {
    /// Pretty-printed UTF-8 bytes: one member or element per line, `indent`
    /// per level, `": "` after keys, empty containers as `{}` / `[]`. Only what
    /// JSON requires is escaped (`"`, `\`, control characters); `/` and
    /// non-ASCII text are written as is. Same layout as
    /// `JSON.stringify(value, null, 2)` plus the optional trailing newline.
    public func prettyPrinted(indent: String = "  ", trailingNewline: Bool = true) -> Data {
        var out: [UInt8] = []
        let indentBytes = Array(indent.utf8)
        write(into: &out, level: 0, indent: indentBytes)
        if trailingNewline { out.append(0x0A) }
        return Data(out)
    }

    /// `prettyPrinted` as a `String`.
    public func prettyPrintedString(indent: String = "  ", trailingNewline: Bool = true) -> String {
        String(decoding: prettyPrinted(indent: indent, trailingNewline: trailingNewline), as: UTF8.self)
    }

    private func write(into out: inout [UInt8], level: Int, indent: [UInt8]) {
        switch self {
        case .null: out.append(contentsOf: Array("null".utf8))
        case let .bool(value): out.append(contentsOf: Array((value ? "true" : "false").utf8))
        case let .number(number): out.append(contentsOf: Array(number.text.utf8))
        case let .string(text): OrderedJSON.writeString(text, into: &out)
        case let .array(elements):
            guard !elements.isEmpty else { out.append(contentsOf: [0x5B, 0x5D]); return }
            out.append(contentsOf: [0x5B, 0x0A])
            for (i, element) in elements.enumerated() {
                OrderedJSON.writeIndent(level + 1, indent, into: &out)
                element.write(into: &out, level: level + 1, indent: indent)
                if i < elements.count - 1 { out.append(0x2C) }
                out.append(0x0A)
            }
            OrderedJSON.writeIndent(level, indent, into: &out)
            out.append(0x5D)
        case let .object(members):
            guard !members.isEmpty else { out.append(contentsOf: [0x7B, 0x7D]); return }
            out.append(contentsOf: [0x7B, 0x0A])
            for (i, member) in members.enumerated() {
                OrderedJSON.writeIndent(level + 1, indent, into: &out)
                OrderedJSON.writeString(member.key, into: &out)
                out.append(contentsOf: [0x3A, 0x20])
                member.value.write(into: &out, level: level + 1, indent: indent)
                if i < members.count - 1 { out.append(0x2C) }
                out.append(0x0A)
            }
            OrderedJSON.writeIndent(level, indent, into: &out)
            out.append(0x7D)
        }
    }

    private static func writeIndent(_ level: Int, _ indent: [UInt8], into out: inout [UInt8]) {
        for _ in 0..<level { out.append(contentsOf: indent) }
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    private static func writeString(_ text: String, into out: inout [UInt8]) {
        out.append(0x22)
        for byte in text.utf8 {
            switch byte {
            case 0x22: out.append(contentsOf: [0x5C, 0x22])
            case 0x5C: out.append(contentsOf: [0x5C, 0x5C])
            case 0x08: out.append(contentsOf: [0x5C, UInt8(ascii: "b")])
            case 0x0C: out.append(contentsOf: [0x5C, UInt8(ascii: "f")])
            case 0x0A: out.append(contentsOf: [0x5C, UInt8(ascii: "n")])
            case 0x0D: out.append(contentsOf: [0x5C, UInt8(ascii: "r")])
            case 0x09: out.append(contentsOf: [0x5C, UInt8(ascii: "t")])
            case 0x00..<0x20:
                out.append(contentsOf: Array("\\u00".utf8))
                out.append(hexDigits[Int(byte >> 4)])
                out.append(hexDigits[Int(byte & 0x0F)])
            default:
                out.append(byte)
            }
        }
        out.append(0x22)
    }

    /// The indentation unit a pretty-printed file uses: the leading spaces or
    /// tabs of its first indented line. Nil for single-line (compact) text or
    /// mixed spaces and tabs.
    public static func detectIndentation(in data: Data) -> String? {
        let bytes = [UInt8](data)
        var i = 0
        while i < bytes.count {
            guard bytes[i] == 0x0A else { i += 1; continue }
            var j = i + 1
            while j < bytes.count, bytes[j] == 0x20 || bytes[j] == 0x09 { j += 1 }
            if j > i + 1, j < bytes.count, bytes[j] != 0x0A, bytes[j] != 0x0D {
                let run = bytes[(i + 1)..<j]
                if run.allSatisfy({ $0 == 0x20 }) || run.allSatisfy({ $0 == 0x09 }) {
                    return String(decoding: run, as: UTF8.self)
                }
                return nil
            }
            i = j
        }
        return nil
    }
}
