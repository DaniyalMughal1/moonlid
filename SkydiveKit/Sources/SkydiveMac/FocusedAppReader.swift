// Skydive Remote: what one-hold Talk needs to know about the Mac's focused
// app. Identity only (bundle ID, process, window number, window kind, secure
// input). Window titles and contents are never read.

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreAudio
import SkydiveCore

@MainActor
public enum FocusedAppReader {
    /// How long one Accessibility query may block. A hung app must not stall Talk.
    static let accessibilityTimeout: Float = 0.2

    public static func snapshot() -> FocusSnapshot? {
        guard let app = NSWorkspace.shared.frontmostApplication, let bundleID = app.bundleIdentifier else { return nil }
        let pid = app.processIdentifier
        return FocusSnapshot(bundleID: bundleID, appName: app.localizedName ?? bundleID, pid: pid,
                             launchedAt: app.launchDate, windowNumber: frontWindowNumber(pid: pid),
                             windowKind: focusedWindowKind(pid: pid), secureInput: IsSecureEventInputEnabled())
    }

    /// The app's frontmost on-screen window (window lists are front to back).
    /// Reads only the owner and number, which need no Screen Recording.
    static func frontWindowNumber(pid: pid_t) -> Int? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        for window in list {
            guard (window[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
                  (window[kCGWindowLayer as String] as? Int) == 0 else { continue }
            return window[kCGWindowNumber as String] as? Int
        }
        return nil
    }

    /// The focused window's Accessibility subrole, bounded. Unknown without Accessibility.
    static func focusedWindowKind(pid: pid_t) -> FocusWindowKind {
        guard AXIsProcessTrusted() else { return .unknown }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, accessibilityTimeout)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return .unknown }
        let element = window as! AXUIElement   // checked by type ID above
        AXUIElementSetMessagingTimeout(element, accessibilityTimeout)
        var subrole: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .success,
              let value = subrole as? String else { return .unknown }
        switch value {
        case kAXStandardWindowSubrole: return .standard
        case kAXDialogSubrole, kAXSystemDialogSubrole: return .dialog
        case kAXFloatingWindowSubrole, kAXSystemFloatingWindowSubrole: return .panel
        default: return .unknown
        }
    }
}

/// Whether an app is capturing audio right now, from Core Audio's own process
/// objects (macOS 14.2+): the app's process or one of its helpers (bundle ID
/// prefix, as Electron apps capture in a helper). A documented signal, not an
/// Accessibility label. Unreadable on older systems or if Core Audio refuses.
public enum AppAudioInputReader {
    public static func state(bundleID: String, pid: pid_t) -> AppMicState {
        guard #available(macOS 14.2, *) else { return .unreadable }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return .unreadable }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return .unreadable }
        for id in ids {
            let processPID: pid_t? = read(id, kAudioProcessPropertyPID)
            let processBundle = readString(id, kAudioProcessPropertyBundleID)
            let belongs = processPID == pid || processBundle == bundleID || (processBundle?.hasPrefix(bundleID + ".") ?? false)
            guard belongs else { continue }
            let running: UInt32? = read(id, kAudioProcessPropertyIsRunningInput)
            if running.map({ $0 != 0 }) ?? false { return .on }
        }
        // Not capturing (an app that isn't an audio client at all isn't listed).
        return .off
    }

    /// The input devices (UIDs) the app's processes are recording from now. An
    /// aggregate (a voice-processing wrapper, say) counts as its sub-devices. nil:
    /// not recording, or any device can't be resolved (never a guess). UIDs only.
    public static func inputDeviceUIDs(bundleID: String, pid: pid_t) -> [String]? {
        guard #available(macOS 14.2, *) else { return nil }
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let processes = objectList(system, kAudioHardwarePropertyProcessObjectList) else { return nil }
        var uids: [String] = []
        for id in processes {
            let processPID: pid_t? = read(id, kAudioProcessPropertyPID)
            let processBundle = readString(id, kAudioProcessPropertyBundleID)
            let belongs = processPID == pid || processBundle == bundleID || (processBundle?.hasPrefix(bundleID + ".") ?? false)
            guard belongs else { continue }
            let running: UInt32? = read(id, kAudioProcessPropertyIsRunningInput)
            guard running.map({ $0 != 0 }) ?? false else { continue }
            guard let devices = objectList(id, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput) else { return nil }
            for device in devices {
                guard let resolved = physicalUIDs(device, depth: 0) else { return nil }
                uids.append(contentsOf: resolved)
            }
        }
        return uids.isEmpty ? nil : Array(Set(uids)).sorted()
    }

    /// A device's UID, or an aggregate's sub-device UIDs (one level of nesting more at most).
    private static func physicalUIDs(_ device: AudioObjectID, depth: Int) -> [String]? {
        var classID = AudioClassID(0)
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyClass, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioClassID>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &classID) == noErr else { return nil }
        if classID == kAudioAggregateDeviceClassID {
            guard depth < 2, let subs = objectList(device, kAudioAggregateDevicePropertyActiveSubDeviceList), !subs.isEmpty else { return nil }
            var all: [String] = []
            for sub in subs {
                guard let resolved = physicalUIDs(sub, depth: depth + 1) else { return nil }
                all.append(contentsOf: resolved)
            }
            return all
        }
        return readString(device, kAudioDevicePropertyDeviceUID).map { [$0] }
    }

    private static func objectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return nil }
        return ids
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.pointee
    }

    private static func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// The owner's "Test paired shortcut" on the Mac: one press of a profile's own
/// shortcut, into that app only, while the owner watches. Never from the phone.
@MainActor
public enum LocalShortcutTester {
    public enum Refusal: Error, Equatable {
        case accessibility, notFrontmost, secureInput, noKey
    }

    public static func press(_ combo: KeyCombo, into bundleID: String) -> Refusal? {
        guard AXIsProcessTrusted() else { return .accessibility }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID else { return .notFrontmost }
        guard !IsSecureEventInputEnabled() else { return .secureInput }
        guard combo.hidUsage != nil else { return .noKey }
        var flags = CGEventFlags()
        if combo.modifiers.contains(.command) { flags.insert(.maskCommand) }
        if combo.modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if combo.modifiers.contains(.control) { flags.insert(.maskControl) }
        if combo.modifiers.contains(.shift) { flags.insert(.maskShift) }
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(combo.keyCode), keyDown: down) else {
                return .noKey
            }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
        return nil
    }
}
