// Moonlid · OpenDive bridge (GPL-3.0, see LICENSE at the repository root).
//
// Read-only checks of this Mac, injectable for tests. None of them asks for a
// permission, changes a setting or captures anything: they read the frontmost
// app, the display under the pointer and whether permissions were granted.

import AgentPickerMac
import AppKit
import ApplicationServices
import CoreGraphics
import DiveKit

public struct FrontApp: Equatable, Sendable {
    public var bundleID: String?
    public var pid: Int32
    public var name: String?
    public var isThisApp: Bool

    public init(bundleID: String?, pid: Int32, name: String?, isThisApp: Bool) {
        self.bundleID = bundleID
        self.pid = pid
        self.name = name
        self.isThisApp = isThisApp
    }
}

public struct MacChecks {
    public var frontmost: @MainActor () -> FrontApp?
    public var displayUnderPointer: @MainActor () -> UInt32
    public var activeDisplays: @MainActor () -> [UInt32]
    /// Preflight only (AXIsProcessTrusted, CGPreflightScreenCaptureAccess): never prompts.
    public var accessibilityGranted: @MainActor () -> Bool
    public var screenRecordingGranted: @MainActor () -> Bool
    /// DiveKit's TaskLog level, read from the host's defaults at each task.
    public var logLevel: @MainActor () -> TaskLog.Level

    public init(frontmost: @escaping @MainActor () -> FrontApp?, displayUnderPointer: @escaping @MainActor () -> UInt32,
                activeDisplays: @escaping @MainActor () -> [UInt32], accessibilityGranted: @escaping @MainActor () -> Bool,
                screenRecordingGranted: @escaping @MainActor () -> Bool, logLevel: @escaping @MainActor () -> TaskLog.Level) {
        self.frontmost = frontmost
        self.displayUnderPointer = displayUnderPointer
        self.activeDisplays = activeDisplays
        self.accessibilityGranted = accessibilityGranted
        self.screenRecordingGranted = screenRecordingGranted
        self.logLevel = logLevel
    }

    @MainActor public static let live = MacChecks(
        frontmost: {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return FrontApp(bundleID: app.bundleIdentifier, pid: app.processIdentifier, name: app.localizedName,
                            isThisApp: app == NSRunningApplication.current)
        },
        displayUnderPointer: { ScreenCapture.displayUnderPointer() },
        activeDisplays: {
            var count: UInt32 = 0
            guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
            return Array(ids.prefix(Int(count)))
        },
        accessibilityGranted: { AXIsProcessTrusted() },
        screenRecordingGranted: { CGPreflightScreenCaptureAccess() },
        logLevel: { TaskLog.level })
}

/// Whether OpenDive may act on `target` now. Fails closed: any doubt is a refusal.
public enum TargetCheck {
    public enum Stage: Sendable {
        /// At Send: Moonlid itself may be in front (DiveKit gives focus back first).
        case beforeStart
        /// After DiveKit returned focus and pinned the app, before the provider session opens.
        case beforeConnect(sharedAppName: String?)
    }

    @MainActor
    public static func refusal(_ target: OpenDiveTarget, scope: OpenDiveSettings.ShareScope, stage: Stage,
                               checks: MacChecks) -> String? {
        let mismatch = "The app or display changed since you sent the task. Nothing was sent."
        guard checks.activeDisplays().contains(target.displayID) else {
            return target.isExtendDisplay ? "The Extend display isn't connected. Nothing was sent." : mismatch
        }
        guard checks.displayUnderPointer() == target.displayID else { return mismatch }
        guard let front = checks.frontmost() else { return mismatch }
        let targetInFront = front.pid == target.pid && front.bundleID == target.bundleID && !front.isThisApp
        switch stage {
        case .beforeStart:
            guard targetInFront || front.isThisApp else { return mismatch }
        case .beforeConnect(let sharedAppName):
            guard targetInFront else { return mismatch }
            // DiveKit pinned the frontmost app; it must be the target.
            if scope == .startingAppAndDisplay {
                guard let sharedAppName, sharedAppName == front.name else { return mismatch }
            }
        }
        return nil
    }
}
