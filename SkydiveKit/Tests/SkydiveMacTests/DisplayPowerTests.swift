import CoreGraphics
import Foundation
import Testing
@testable import SkydiveCore
@testable import SkydiveMac

struct DisplayPowerGuardTests {
    @Test func displayServicesOnlyOnMeasuredMajors() {
        #expect(DisplayPower.displayServicesRefusal(osMajorVersion: 26) == nil)
        #expect(DisplayPower.displayServicesRefusal(osMajorVersion: 27) == nil)
        #expect(DisplayPower.displayServicesRefusal(osMajorVersion: 28) != nil)
        #expect(DisplayPower.displayServicesRefusal(osMajorVersion: 15) != nil)
    }

    @Test func unmeasuredOSRefusesEveryCall() {
        let dimmer = DisplayServicesDimmer(osMajorVersion: 99)
        #expect(dimmer.refusal() != nil)
        #expect(throws: DisplayPowerError.self) { try dimmer.readBrightness() }
        #expect(throws: DisplayPowerError.self) { try dimmer.setBrightness(0) }
    }

    @Test func keyboardEncodingCheck() {
        let measured = DisplayPower.measuredKeyboardClientEncodings
        #expect(DisplayPower.keyboardClientRefusal { measured[$0].map { $0.replacingOccurrences(of: "@:", with: "@0:8") } } == nil)
        // A missing required selector refuses.
        #expect(DisplayPower.keyboardClientRefusal { $0 == "setBrightness:forKeyboard:" ? nil : measured[$0] } != nil)
        // A missing optional selector is fine.
        #expect(DisplayPower.keyboardClientRefusal { $0 == "isBacklightDimmedOnKeyboard:" ? nil : measured[$0] } == nil)
        // A changed signature refuses.
        #expect(DisplayPower.keyboardClientRefusal { $0 == "brightnessForKeyboard:" ? "d@:Q" : measured[$0] } != nil)
    }

    @Test func offsetsAreStripped() {
        #expect(DisplayPower.typeEncodingWithoutOffsets("B24@0:8Q16") == "B@:Q")
    }

    @Test func picksBuiltInNotMain() {
        #expect(DisplayPower.builtInDisplay(among: [5, 7, 9], isBuiltIn: { $0 == 7 }, fallback: 5) == 7)
    }

    @Test func keyboardLoaderFailureRefuses() {
        let backlight = CoreBrightnessKeyboardBacklight(loadClass: { throw DisplayPowerError(what: "no framework") })
        #expect(backlight.refusal() == "no framework")
        #expect(!backlight.hasBuiltInKeyboard)
    }
}

@MainActor
struct RecordStoreTests {
    @Test func defaultsStoreRoundTripsAndFlagsCorruption() throws {
        let suite = "skydive-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DefaultsAvailabilityRecordStore(defaults: defaults)
        let record = AvailabilityRecord(sessionID: UUID(), generation: 2, mode: .timed, since: Date(timeIntervalSince1970: 1_800_000_000),
                                        deadline: Date(timeIntervalSince1970: 1_800_000_900), bootSessionID: "b")
        try store.save(record)
        #expect(try store.load().get() == record)
        defaults.set(Data("garbage".utf8), forKey: "skydive.availability.activeRecord")
        if case .success = store.load() { Issue.record("corruption not reported") }
        try store.save(nil)
        #expect(try store.load().get() == nil)
    }

    @Test func bootSessionIsReadable() {
        #expect(BootSession.current() != "unknown")
    }
}

struct RecoveryAgentAdapterTests {
    @Test func sleepSettingParsing() {
        #expect(SleepSetting.parse("System-wide power settings:\n SleepDisabled\t\t1\nCurrently in use:\n sleep 1") == true)
        #expect(SleepSetting.parse("System-wide power settings:\n SleepDisabled\t\t0\n") == false)
        #expect(SleepSetting.parse("Currently in use:\n sleep 1\n") == false)
    }

    @Test func ownProcessIsRecognisedAndAReusedIDIsNot() throws {
        let me = ProcessInfo.processInfo.processIdentifier
        let path = try #require(HostProcess.executablePath(pid: me))
        #expect(HostProcess.isHost(pid: me, expectedPath: path))
        #expect(!HostProcess.isHost(pid: me, expectedPath: "/Applications/Somebody Else.app/Contents/MacOS/Else"))
        #expect(!HostProcess.isHost(pid: 0, expectedPath: nil))
        #expect(HostProcess.executablePath(pid: 999_999) == nil)
    }
}
