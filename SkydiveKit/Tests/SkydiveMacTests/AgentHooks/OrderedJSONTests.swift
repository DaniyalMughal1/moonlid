import Foundation
import SkydiveMac
import Testing

@Suite("OrderedJSON")
struct OrderedJSONTests {
    private func roundTrip(_ text: String) throws -> String {
        try OrderedJSON.parse(text).prettyPrintedString()
    }

    @Test func canonicalTextRoundTripsByteForByte() throws {
        let text = """
        {
          "zeta": 1,
          "alpha": {
            "nested": [
              1.0,
              1e3,
              1E+3,
              -0,
              0.5e-10,
              123456789012345678901234567890123456789,
              -9.99999999999999999999e-308
            ],
            "empty object": {},
            "empty array": [],
            "flags": [
              true,
              false,
              null
            ]
          },
          "unicode": "héllo 🌍 日本語 \u{2028}",
          "escapes": "quote \\" backslash \\\\ newline \\n tab \\t cr \\r bs \\b ff \\f ctl \\u0001 \\u001f del \u{7f}",
          "slash": "a/b/c",
          "": "empty key"
        }

        """
        #expect(try roundTrip(text) == text)
    }

    @Test func emptyContainersAtTopLevel() throws {
        #expect(try roundTrip("{}") == "{}\n")
        #expect(try roundTrip("[]") == "[]\n")
        #expect(try roundTrip(" [ ] ") == "[]\n")
        #expect(try OrderedJSON.parse("{}").prettyPrintedString(trailingNewline: false) == "{}")
    }

    @Test func scalarsAtTopLevel() throws {
        #expect(try roundTrip("\"x\"") == "\"x\"\n")
        #expect(try roundTrip("  42 ") == "42\n")
        #expect(try roundTrip("null") == "null\n")
    }

    @Test func compactInputIsPrettyPrinted() throws {
        let value = try OrderedJSON.parse(#"{"b":[1,{"c":true}],"a":"x"}"#)
        #expect(value.prettyPrintedString() == """
        {
          "b": [
            1,
            {
              "c": true
            }
          ],
          "a": "x"
        }

        """)
        #expect(value.prettyPrintedString(indent: "\t", trailingNewline: false) == "{\n\t\"b\": [\n\t\t1,\n\t\t{\n\t\t\t\"c\": true\n\t\t}\n\t],\n\t\"a\": \"x\"\n}")
    }

    @Test func escapesAreDecodedAndOnlyRequiredOnesWrittenBack() throws {
        let value = try OrderedJSON.parse(#"["\u00e9\/\ud83d\ude00", "\u0041\u000A", "\u001B"]"#)
        #expect(value == .array([.string("é/😀"), .string("A\n"), .string("\u{1B}")]))
        #expect(value.prettyPrintedString() == "[\n  \"é/😀\",\n  \"A\\n\",\n  \"\\u001b\"\n]\n")
    }

    @Test func numbersKeepTheirText() throws {
        let value = try OrderedJSON.parse("[1.0, 1e3, 100000000000000000000000000001, 5]")
        let numbers = try #require(value.arrayValue).compactMap(\.numberValue)
        #expect(numbers.map(\.text) == ["1.0", "1e3", "100000000000000000000000000001", "5"])
        #expect(numbers[0] != numbers[3])
        #expect(numbers[1].doubleValue == 1000)
        #expect(numbers[2].intValue == nil)
        #expect(numbers[3].intValue == 5)
        #expect(OrderedJSONNumber("01") == nil)
        #expect(OrderedJSONNumber("1.") == nil)
        #expect(OrderedJSONNumber("-0.0E-0")?.text == "-0.0E-0")
        #expect(OrderedJSONNumber(-12).text == "-12")
    }

    @Test(arguments: [
        ("", "empty"),
        ("{,}", "comma"),
        (#"{"a":1,}"#, "trailing comma"),
        ("[1,]", "trailing comma in array"),
        ("[1 2]", "missing comma"),
        ("01", "leading zero"),
        ("-01", "leading zero negative"),
        ("1.", "no fraction digits"),
        (".5", "no integer part"),
        ("+1", "plus sign"),
        ("-", "lone minus"),
        ("1e", "no exponent digits"),
        ("NaN", "NaN"),
        ("Infinity", "Infinity"),
        ("{a:1}", "unquoted key"),
        ("{'a':1}", "single quotes"),
        (#"{"a" 1}"#, "missing colon"),
        (#""abc"#, "unterminated string"),
        ("\"a\nb\"", "raw newline in string"),
        ("\"a\tb\"", "raw tab in string"),
        (#""\x""#, "bad escape"),
        (#""\u12G4""#, "bad unicode escape"),
        (#""\ud800""#, "lone high surrogate"),
        (#""\ud800\u0041""#, "high surrogate then non-low"),
        (#""\udc00""#, "lone low surrogate"),
        ("tru", "short literal"),
        ("nulll", "long literal"),
        ("{} {}", "two values"),
        ("[", "unclosed array"),
        ("{\"a\":", "unclosed object"),
        ("// comment\n{}", "comment"),
    ])
    func rejectsInvalidJSON(_ input: String, _ label: String) {
        #expect(throws: OrderedJSONError.self, "\(label)") { try OrderedJSON.parse(input) }
    }

    @Test func rejectsInvalidUTF8AndByteOrderMark() {
        #expect(throws: OrderedJSONError.self) { try OrderedJSON.parse(Data([0x22, 0xC3, 0x28, 0x22])) }
        #expect(throws: OrderedJSONError.self) { try OrderedJSON.parse(Data([0x22, 0xED, 0xA0, 0x80, 0x22])) } // encoded surrogate
        #expect(throws: OrderedJSONError.self) { try OrderedJSON.parse(Data([0x22, 0xC0, 0xAF, 0x22])) } // overlong "/"
        do {
            _ = try OrderedJSON.parse(Data([0xEF, 0xBB, 0xBF, 0x7B, 0x7D]))
            Issue.record("BOM accepted")
        } catch let error as OrderedJSONError {
            #expect(error.kind == .byteOrderMark)
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func errorsCarryLineAndColumn() {
        do {
            _ = try OrderedJSON.parse("{\n  \"a\": tru\n}")
            Issue.record("parsed")
        } catch let error as OrderedJSONError {
            #expect(error.line == 2)
            #expect(error.column == 8)
            #expect(error.description.contains("line 2, column 8"))
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func nestingLimit() throws {
        let options = OrderedJSONParseOptions(maxDepth: 5)
        let ok = String(repeating: "[", count: 5) + String(repeating: "]", count: 5)
        let deep = String(repeating: "[", count: 6) + String(repeating: "]", count: 6)
        _ = try OrderedJSON.parse(ok, options: options)
        do {
            _ = try OrderedJSON.parse(deep, options: options)
            Issue.record("too deep accepted")
        } catch let error as OrderedJSONError {
            #expect(error.kind == .nestingTooDeep(limit: 5))
        }
        let mixed = #"{"a":{"b":[{"c":[1]}]}}"# // depth 5
        _ = try OrderedJSON.parse(mixed, options: options)
        #expect(throws: OrderedJSONError.self) { try OrderedJSON.parse(#"{"z":"# + mixed + "}", options: options) }

        let defaultMax = OrderedJSONParseOptions.defaultMaxDepth
        _ = try OrderedJSON.parse(String(repeating: "[", count: defaultMax) + String(repeating: "]", count: defaultMax))
        #expect(throws: OrderedJSONError.self) {
            try OrderedJSON.parse(String(repeating: "[", count: defaultMax + 1) + String(repeating: "]", count: defaultMax + 1))
        }
        // Far past the limit fails cleanly instead of overflowing the stack.
        #expect(throws: OrderedJSONError.self) { try OrderedJSON.parse(String(repeating: "[", count: 100_000)) }
    }

    @Test func inputSizeLimit() {
        let options = OrderedJSONParseOptions(maxInputBytes: 8)
        #expect(throws: OrderedJSONError.self) { try OrderedJSON.parse("[1,2,3,4,5]", options: options) }
        #expect((try? OrderedJSON.parse("[1,2,3]", options: options)) != nil)
    }

    @Test func duplicateKeysArePreservedAndReported() throws {
        let text = """
        {
          "a": 1,
          "x/y~": {
            "k": 1,
            "k": 2
          },
          "a": 3
        }

        """
        let result = try OrderedJSON.parseReporting(Data(text.utf8))
        #expect(result.duplicateKeys == ["/x~1y~0/k", "/a"])
        #expect(result.value["a"] == .integer(3))
        #expect(result.value["x/y~"]?["k"] == .integer(2))
        #expect(result.value.objectMembers?.count == 3)
        #expect(result.value.prettyPrintedString() == text)

        do {
            _ = try OrderedJSON.parse(text, options: OrderedJSONParseOptions(duplicateKeys: .reject))
            Issue.record("duplicate accepted")
        } catch let error as OrderedJSONError {
            #expect(error.kind == .duplicateKey("k"))
        }
    }

    @Test func keysCompareByScalarsNotCanonicalEquivalence() throws {
        let composed = "\u{E9}"
        let decomposed = "e\u{301}"
        let result = try OrderedJSON.parseReporting(Data("{\"\(composed)\": 1, \"\(decomposed)\": 2}".utf8))
        #expect(result.duplicateKeys.isEmpty)
        #expect(result.value[composed] == .integer(1))
        #expect(result.value[decomposed] == .integer(2))
        #expect(OrderedJSON.string(composed) != OrderedJSON.string(decomposed))
    }

    @Test func printedOutputIsValidForFoundation() throws {
        let text = #"{"a":[1.5,"\u0000\u001f\"\\/",{"b":null}],"c":"日本"}"#
        let printed = try OrderedJSON.parse(text).prettyPrinted()
        let ours = try JSONSerialization.jsonObject(with: printed) as? NSDictionary
        let theirs = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary
        #expect(ours != nil)
        #expect(ours == theirs)
    }

    @Test func indentationDetection() {
        #expect(OrderedJSON.detectIndentation(in: Data("{\n  \"a\": 1\n}\n".utf8)) == "  ")
        #expect(OrderedJSON.detectIndentation(in: Data("{\n    \"a\": 1\n}\n".utf8)) == "    ")
        #expect(OrderedJSON.detectIndentation(in: Data("{\n\t\"a\": 1\n}".utf8)) == "\t")
        #expect(OrderedJSON.detectIndentation(in: Data("{\n\n  \"a\": 1\n}".utf8)) == "  ")
        #expect(OrderedJSON.detectIndentation(in: Data(#"{"a":1}"#.utf8)) == nil)
        #expect(OrderedJSON.detectIndentation(in: Data("{\n \t\"a\": 1\n}".utf8)) == nil)
    }

    @Test func pointerEscaping() {
        #expect(OrderedJSON.pointer(["hooks", "a/b", "~x"]) == "/hooks/a~1b/~0x")
        #expect(OrderedJSON.pointer([]) == "")
    }
}
