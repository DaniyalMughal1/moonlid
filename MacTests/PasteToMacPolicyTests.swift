import XCTest

/// Paste to Mac: one plain line may be typed after its preview; anything
/// with a line break, tab or control character goes to review first, and
/// nothing is ever typed with a Return in it.
final class PasteToMacPolicyTests: XCTestCase {
    func testAPlainLineIsTypeable() {
        XCTAssertEqual(PasteToMacPolicy.check("git status"), .typeable("git status"))
        XCTAssertEqual(PasteToMacPolicy.check("  spaced  "), .typeable("  spaced  "), "spaces are the person's own")
        for text in ["👍🏽", "e\u{301}", "👨‍👩‍👧", "日本語のテキスト", "a\u{200D}b"] {
            XCTAssertEqual(PasteToMacPolicy.check(text), .typeable(text), text)
        }
    }

    func testLineBreaksAnywhereNeedReview() {
        for text in ["echo hi\n", "a\nb", "a\r\nb", "a\rb", "x\u{2028}y", "x\u{2029}y", "x\u{0085}y", "x\u{000B}y", "x\u{000C}y"] {
            guard case .review(_, let problems) = PasteToMacPolicy.check(text) else { return XCTFail(text.debugDescription) }
            XCTAssertTrue(problems.contains(.newline), text.debugDescription)
        }
    }

    func testTabsAndControlCharactersNeedReview() {
        XCTAssertEqual(PasteToMacPolicy.check("a\tb"), .review("a\tb", [.tab]))
        XCTAssertEqual(PasteToMacPolicy.check("\u{1B}[31mred"), .review("\u{1B}[31mred", [.control]))
        XCTAssertEqual(PasteToMacPolicy.check("ok\u{7F}"), .review("ok\u{7F}", [.control]))
        XCTAssertEqual(PasteToMacPolicy.check("ab\u{202E}cd"), .review("ab\u{202E}cd", [.control]), "bidi override")
        XCTAssertEqual(PasteToMacPolicy.check("ab\u{2066}cd"), .review("ab\u{2066}cd", [.control]), "bidi isolate")
        XCTAssertEqual(PasteToMacPolicy.check("a\tb\nc"), .review("a\tb\nc", [.newline, .tab]))
    }

    func testEmptyAndTooLongAreRefused() {
        XCTAssertEqual(PasteToMacPolicy.check(""), .empty)
        XCTAssertEqual(PasteToMacPolicy.check(" \n\t "), .empty)
        let long = String(repeating: "a", count: PasteToMacPolicy.maxCharacters + 1)
        XCTAssertEqual(PasteToMacPolicy.check(long), .tooLong(count: PasteToMacPolicy.maxCharacters + 1))
        let max = String(repeating: "a", count: PasteToMacPolicy.maxCharacters)
        XCTAssertEqual(PasteToMacPolicy.check(max), .typeable(max))
    }

    func testMakeOneLineIsAlwaysTypeable() {
        XCTAssertEqual(PasteToMacPolicy.oneLine("a\r\nb\n\n"), "a b")
        XCTAssertEqual(PasteToMacPolicy.oneLine("\n\nfirst\nsecond"), "first second")
        XCTAssertEqual(PasteToMacPolicy.oneLine("a\tb"), "a b")
        XCTAssertEqual(PasteToMacPolicy.oneLine("\u{1B}[0mx"), "[0mx")
        XCTAssertEqual(PasteToMacPolicy.oneLine("ab\u{202E}cd"), "abcd")
        for text in ["echo hi\n", "a\nb\tc\u{1B}", "x\u{2028}y\u{2029}z", "line one\r\nline two\r\n", "\t\tindented"] {
            let one = PasteToMacPolicy.oneLine(text)
            XCTAssertEqual(PasteToMacPolicy.check(one), .typeable(one), text.debugDescription)
        }
    }

    func testNothingTypeableEverHoldsAReturn() {
        let samples = ["a", "a\n", "\nb", "a\rb", "a\u{2028}", "ok", "x\ty"]
        for text in samples {
            if case .typeable(let typed) = PasteToMacPolicy.check(text) {
                XCTAssertFalse(typed.unicodeScalars.contains { $0 == "\n" || $0 == "\r" }, text.debugDescription)
            }
        }
    }
}
