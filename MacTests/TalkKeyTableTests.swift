import SkydiveCore
import XCTest

/// One-hold Talk sends a profile's key as a HID usage through the session's
/// injector. Every key the Mac's recorder accepts must be one the injector
/// knows, or Talk would fail only at the moment someone talks.
final class TalkKeyTableTests: XCTestCase {
    func testEveryTalkKeyIsOneTheInjectorKnows() {
        for (keyCode, usage) in KeyCombo.hidUsageByKeyCode {
            XCTAssertNotNil(HIDKeyUsage(rawValue: usage), "virtual key \(keyCode) maps to HID \(usage), which the injector doesn't know")
        }
    }

    func testThePresetShortcutsArePressable() {
        let presets = [TalkPresets.chatGPTBundleID, TalkPresets.claudeBundleID].compactMap {
            TalkPresets.suggestion(bundleID: $0, appName: "App")
        }
        XCTAssertEqual(presets.count, 2)
        for preset in presets {
            let usage = try? XCTUnwrap(preset.shortcut?.hidUsage)
            XCTAssertEqual(usage.flatMap(HIDKeyUsage.init(rawValue:)), .keyD)
            XCTAssertEqual(preset.shortcut?.wireModifiers, ["command"])
        }
    }

    func testEveryTalkModifierNameDecodes() {
        let all = KeyCombo(keyCode: 0x02, modifiers: [.control, .option, .shift, .command], keyLabel: "D")
        for name in all.wireModifiers {
            XCTAssertNotNil(KeyModifier(rawValue: name), "\(name) would be dropped by the injector")
        }
        XCTAssertEqual(KeyModifier.flags(named: all.wireModifiers), [.maskControl, .maskAlternate, .maskShift, .maskCommand])
    }

    func testNoDuplicateUsages() {
        let usages = Array(KeyCombo.hidUsageByKeyCode.values)
        XCTAssertEqual(Set(usages).count, usages.count)
    }
}
