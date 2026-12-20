import Foundation

/// "Check Skydive Mic" and "Mute Skydive Once", decided before anything is
/// pressed. Both run only at the owner's click on the Mac, never from the
/// phone and never on launch, connection or reconnection. A check never
/// presses a key; a mute presses the tested toggle once, only when macOS
/// reports the app listening in the window kind its pair was tested in.
public enum ListenerCheck {
    public enum Finding: Equatable, Sendable {
        /// macOS reports it isn't capturing: a disarmed toggle may be armed again.
        case off
        case on
        /// macOS can't report it here: only the owner's eyes can.
        case unreadable
        case notRunning
    }

    public static func check(running: Bool, state: AppMicState) -> Finding {
        guard running else { return .notRunning }
        switch state {
        case .off: return .off
        case .on: return .on
        case .unreadable: return .unreadable
        }
    }

    /// What the owner reads after a check.
    public static func message(_ finding: Finding, appName: String) -> String {
        switch finding {
        case .off: "\(appName)'s microphone is off."
        case .on: "\(appName) is listening now and using your allowance. Turn its voice off in its panel, or mute it once from here."
        case .unreadable: "This Mac can't report whether \(appName) is listening. Look at its panel: if its voice is off, choose I Checked: It's Off."
        case .notRunning: "\(appName) isn't running, so it isn't listening."
        }
    }

    /// May the owner's click on the Mac re-arm a toggle that was disarmed? Only on what macOS reports.
    public static func rearms(_ finding: Finding) -> Bool { finding == .off || finding == .notRunning }

    public enum MuteRefusal: Equatable, Sendable {
        case notRunning
        /// Read as off: pressing would turn it on.
        case notListening
        /// Can't be read back: a press could just as well turn it on.
        case unreadable
        case untested
        case accessibility
        case secureInput
        /// Another app, or another window kind than the tested one (Skydive's panel), is in front.
        case wrongWindow

        public func message(appName: String) -> String {
            switch self {
            case .notRunning: "\(appName) isn't running."
            case .notListening: "\(appName) isn't listening, so nothing was pressed."
            case .unreadable: "This Mac can't report whether \(appName) is listening, so Moonlid won't press its shortcut blindly. Turn its voice off in its panel."
            case .untested: "Test \(appName)'s shortcut once first. Until then Moonlid doesn't press it."
            case .accessibility: "Allow Moonlid in System Settings › Privacy & Security › Accessibility first."
            case .secureInput: "A password field has secure input on, so nothing was pressed."
            case .wrongWindow: "Bring the \(appName) panel you tested to the front, then try again. Nothing was pressed."
            }
        }
    }

    /// Everything that doesn't depend on what's in front: checked before the app is brought forward.
    public static func muteRefusalBeforeFocus(profile: TalkProfile?, running: Bool, state: AppMicState,
                                              accessibility: Bool) -> MuteRefusal? {
        guard running else { return .notRunning }
        guard let profile, profile.behavior == .toggle, profile.shortcut?.hidUsage != nil, profile.pairTested else { return .untested }
        if profile.testedWindowKind == nil, TalkPresets.keysNeedTestedWindow(profile.bundleID) { return .untested }
        switch state {
        case .off: return .notListening
        case .unreadable: return .unreadable
        case .on: break
        }
        guard accessibility else { return .accessibility }
        return nil
    }

    /// One mute press: the tested toggle, a readable "on", the same app in front in the tested window kind,
    /// Accessibility granted, no secure input. Anything else presses nothing.
    public static func muteRefusal(profile: TalkProfile?, running: Bool, state: AppMicState, focus: FocusSnapshot?,
                                   accessibility: Bool) -> MuteRefusal? {
        if let refusal = muteRefusalBeforeFocus(profile: profile, running: running, state: state, accessibility: accessibility) {
            return refusal
        }
        // Skydive's panel may belong to its own app or to ChatGPT (older builds): either is Skydive.
        guard let profile, let focus,
              focus.bundleID == profile.bundleID || (SkydiveApp.isSkydive(focus.bundleID) && SkydiveApp.isSkydive(profile.bundleID))
        else { return .wrongWindow }
        if focus.secureInput { return .secureInput }
        if let tested = profile.testedWindowKind, focus.windowKind != tested { return .wrongWindow }
        return nil
    }

    public enum MuteOutcome: Equatable, Sendable {
        case muted
        /// Still reported on: the owner turns it off; Moonlid doesn't press again.
        case stillListening
        case unknown
    }

    /// Read back once after the press. Never a second press.
    public static func afterMute(_ state: AppMicState) -> MuteOutcome {
        switch state {
        case .off: .muted
        case .on: .stillListening
        case .unreadable: .unknown
        }
    }

    public static func message(_ outcome: MuteOutcome, appName: String) -> String {
        switch outcome {
        case .muted: "\(appName)'s microphone is off now. Talk turns it on only while you hold."
        case .stillListening: "\(appName) still reports it's listening. Turn its voice off in its panel; Moonlid won't press again."
        case .unknown: "Moonlid pressed the shortcut once but can't read \(appName)'s microphone. Check its panel."
        }
    }
}
