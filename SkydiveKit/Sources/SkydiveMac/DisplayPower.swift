// Adapted from Insomnia, Sources/Insomnia/System/DisplayPower.swift and
// BrightnessSampler.swift at commit 3f474ff22e25d32d1789b0d23784551a225d5040
// (https://github.com/krishhgg/Insomnia). Changes: logging, the
// `BuiltInBacklight` adapters at the end, and trust checks folded into them.
//
// MIT License
//
// Copyright (c) 2026 Krish Garg
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt
import ObjectiveC.runtime
import SkydiveCore

struct DisplayPowerError: Error, LocalizedError, Sendable {
    let what: String
    var errorDescription: String? { what }
}

/// Pure helpers shared by the live implementations, testable without the private frameworks.
public enum DisplayPower {
    static func clamped(_ value: Float) -> Float { min(max(value, 0), 1) }

    /// The built-in panel among the online displays. With an external
    /// monitor in clamshell mode the main display is not the panel.
    static func builtInDisplay(among ids: [CGDirectDisplayID], isBuiltIn: (CGDirectDisplayID) -> Bool, fallback: CGDirectDisplayID) -> CGDirectDisplayID {
        ids.first(where: isBuiltIn) ?? fallback
    }

    static func builtInKeyboards(among ids: [UInt64], isBuiltIn: (UInt64) -> Bool) -> [UInt64] {
        ids.filter(isBuiltIn)
    }

    /// macOS major versions on which Insomnia measured the DisplayServices
    /// brightness calls. A C symbol carries no type information, so on any
    /// other major the calls are refused until measured again.
    public static let measuredDisplayServicesMajors: Set<Int> = [26, 27]

    public static func displayServicesRefusal(osMajorVersion major: Int) -> String? {
        guard !measuredDisplayServicesMajors.contains(major) else { return nil }
        let measured = measuredDisplayServicesMajors.sorted().map(String.init).joined(separator: ", ")
        return "DisplayServices brightness calls were measured on macOS \(measured) only; this is macOS \(major), so the display is left alone until they are measured again"
    }

    /// Instance method type encodings of the private KeyboardBrightnessClient
    /// measured on macOS 26.2 (25C56, arm64), with stack offsets removed.
    static let measuredKeyboardClientEncodings: [String: String] = [
        "copyKeyboardBacklightIDs": "@@:",
        "isKeyboardBuiltIn:": "B@:Q",
        "brightnessForKeyboard:": "f@:Q",
        "setBrightness:forKeyboard:": "B@:fQ",
        "isBacklightSuppressedOnKeyboard:": "B@:Q",
        "isBacklightDimmedOnKeyboard:": "B@:Q",
    ]

    static let requiredKeyboardClientSelectors = [
        "copyKeyboardBacklightIDs", "isKeyboardBuiltIn:", "brightnessForKeyboard:", "setBrightness:forKeyboard:",
    ]

    /// "B24@0:8Q16" -> "B@:Q".
    static func typeEncodingWithoutOffsets(_ encoding: String) -> String {
        encoding.filter { !$0.isNumber }
    }

    static func keyboardClientRefusal(encodingFor: (String) -> String?) -> String? {
        for name in measuredKeyboardClientEncodings.keys.sorted() {
            guard let raw = encodingFor(name) else {
                if requiredKeyboardClientSelectors.contains(name) {
                    return "KeyboardBrightnessClient has no \(name); the keyboard backlight is left alone until it is measured again"
                }
                continue
            }
            let found = typeEncodingWithoutOffsets(raw)
            let measured = measuredKeyboardClientEncodings[name]!
            if found != measured {
                return "KeyboardBrightnessClient \(name) has type encoding \(found), measured \(measured) on macOS 26; the keyboard backlight is left alone until it is measured again"
            }
        }
        return nil
    }

    /// The built-in panel's display ID, or nil when it is not online.
    public static func builtInDisplayIDIfOnline() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    /// Public CoreGraphics only. nil = the built-in panel is not online.
    public static func panelContext() -> PanelContext {
        guard let id = builtInDisplayIDIfOnline() else { return PanelContext(builtInOnline: false, builtInAsleep: false) }
        return PanelContext(builtInOnline: true, builtInAsleep: CGDisplayIsAsleep(id) != 0)
    }
}

/// Private DisplayServices.framework, resolved lazily and only on a macOS
/// major the calls were measured on; otherwise every call throws.
final class DisplayServicesDimmer: @unchecked Sendable {
    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias CanChangeBrightness = @convention(c) (CGDirectDisplayID) -> Bool

    private struct Symbols {
        let get: GetBrightness
        let set: SetBrightness
        let canChange: CanChangeBrightness
    }

    private static let frameworkPath = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
    private let lock = NSLock()
    private let osMajorVersion: Int
    private var resolved: Result<Symbols, DisplayPowerError>?

    init(osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) {
        self.osMajorVersion = osMajorVersion
    }

    func readBrightness() throws -> Float {
        let symbols = try self.symbols()
        let display = try changeableDisplay(symbols)
        var value: Float = 0
        let rc = symbols.get(display, &value)
        guard rc == 0 else { throw DisplayPowerError(what: "DisplayServicesGetBrightness failed (\(rc))") }
        return value
    }

    func setBrightness(_ value: Float) throws {
        let symbols = try self.symbols()
        let display = try changeableDisplay(symbols)
        let rc = symbols.set(display, DisplayPower.clamped(value))
        guard rc == 0 else { throw DisplayPowerError(what: "DisplayServicesSetBrightness failed (\(rc))") }
    }

    func isAsleep() -> Bool {
        guard let id = DisplayPower.builtInDisplayIDIfOnline() else { return false }
        return CGDisplayIsAsleep(id) != 0
    }

    func refusal() -> String? {
        do {
            _ = try symbols()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func symbols() throws -> Symbols {
        try lock.withLock {
            if let resolved { return try resolved.get() }
            let result = Self.resolve(osMajorVersion: osMajorVersion)
            resolved = result
            return try result.get()
        }
    }

    private static func resolve(osMajorVersion: Int) -> Result<Symbols, DisplayPowerError> {
        if let why = DisplayPower.displayServicesRefusal(osMajorVersion: osMajorVersion) {
            SkydiveLog.power.error("display darkening refused: \(why, privacy: .public)")
            return .failure(DisplayPowerError(what: why))
        }
        guard let handle = dlopen(frameworkPath, RTLD_LAZY) else {
            return .failure(DisplayPowerError(what: "DisplayServices.framework could not be loaded"))
        }
        func symbol<T>(_ name: String) throws -> T {
            guard let pointer = dlsym(handle, name) else {
                throw DisplayPowerError(what: "DisplayServices.framework has no \(name)")
            }
            return unsafeBitCast(pointer, to: T.self)
        }
        do {
            return .success(Symbols(
                get: try symbol("DisplayServicesGetBrightness"),
                set: try symbol("DisplayServicesSetBrightness"),
                canChange: try symbol("DisplayServicesCanChangeBrightness")
            ))
        } catch {
            return .failure(error as? DisplayPowerError ?? DisplayPowerError(what: error.localizedDescription))
        }
    }

    /// Only ever the built-in panel. Never an external or virtual display.
    private func changeableDisplay(_ symbols: Symbols) throws -> CGDirectDisplayID {
        guard let display = DisplayPower.builtInDisplayIDIfOnline() else {
            throw DisplayPowerError(what: "the built-in display is not online")
        }
        guard symbols.canChange(display) else {
            throw DisplayPowerError(what: "display \(display) cannot change brightness")
        }
        return display
    }
}

@objc protocol KeyboardBrightnessClientBridge: NSObjectProtocol {
    @objc(copyKeyboardBacklightIDs) func copyKeyboardBacklightIDs() -> NSArray?
    @objc(isKeyboardBuiltIn:) func isKeyboardBuiltIn(_ id: UInt64) -> Bool
    @objc(brightnessForKeyboard:) func brightness(forKeyboard id: UInt64) -> Float
    @objc(setBrightness:forKeyboard:) func setBrightness(_ value: Float, forKeyboard id: UInt64) -> Bool
    @objc(isBacklightSuppressedOnKeyboard:) func isBacklightSuppressed(onKeyboard id: UInt64) -> Bool
    @objc(isBacklightDimmedOnKeyboard:) func isBacklightDimmed(onKeyboard id: UInt64) -> Bool
}

/// Private CoreBrightness.framework keyboard backlight, checked against
/// measured selector encodings before anything is instantiated.
final class CoreBrightnessKeyboardBacklight: @unchecked Sendable {
    typealias ClassLoader = @Sendable () throws -> AnyClass

    private static let frameworkPath = "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness"
    private static let className = "KeyboardBrightnessClient"
    private let lock = NSLock()
    private let loadClass: ClassLoader
    private var resolved: Result<any KeyboardBrightnessClientBridge, DisplayPowerError>?

    init(loadClass: @escaping ClassLoader = CoreBrightnessKeyboardBacklight.loadLiveClass) {
        self.loadClass = loadClass
    }

    static func loadLiveClass() throws -> AnyClass {
        guard dlopen(frameworkPath, RTLD_LAZY) != nil else {
            throw DisplayPowerError(what: "CoreBrightness.framework could not be loaded")
        }
        guard let cls = NSClassFromString(className) else {
            throw DisplayPowerError(what: "CoreBrightness.framework has no \(className)")
        }
        return cls
    }

    func readBrightness() throws -> Float? {
        let client = try self.client()
        guard let first = Self.builtInIDs(client).first else { return nil }
        return client.brightness(forKeyboard: first)
    }

    func setBrightness(_ value: Float) throws {
        let client = try self.client()
        let ids = Self.builtInIDs(client)
        guard !ids.isEmpty else { throw DisplayPowerError(what: "no built-in keyboard backlight") }
        for id in ids where !client.setBrightness(DisplayPower.clamped(value), forKeyboard: id) {
            throw DisplayPowerError(what: "setBrightness:forKeyboard: refused for keyboard \(id)")
        }
    }

    func isSuppressedOrDimmed() -> Bool {
        guard let client = try? self.client(), let first = Self.builtInIDs(client).first else { return false }
        let suppressed = client.responds(to: NSSelectorFromString("isBacklightSuppressedOnKeyboard:"))
            && client.isBacklightSuppressed(onKeyboard: first)
        let dimmed = client.responds(to: NSSelectorFromString("isBacklightDimmedOnKeyboard:"))
            && client.isBacklightDimmed(onKeyboard: first)
        return suppressed || dimmed
    }

    var hasBuiltInKeyboard: Bool {
        guard let client = try? self.client() else { return false }
        return !Self.builtInIDs(client).isEmpty
    }

    func refusal() -> String? {
        do {
            _ = try client()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private static func builtInIDs(_ client: any KeyboardBrightnessClientBridge) -> [UInt64] {
        let ids = (client.copyKeyboardBacklightIDs() as? [NSNumber])?.map(\.uint64Value) ?? []
        return DisplayPower.builtInKeyboards(among: ids, isBuiltIn: client.isKeyboardBuiltIn)
    }

    private func client() throws -> any KeyboardBrightnessClientBridge {
        try lock.withLock {
            if let resolved { return try resolved.get() }
            let result = resolve()
            resolved = result
            return try result.get()
        }
    }

    private func resolve() -> Result<any KeyboardBrightnessClientBridge, DisplayPowerError> {
        let cls: AnyClass
        do {
            cls = try loadClass()
        } catch {
            return .failure(error as? DisplayPowerError ?? DisplayPowerError(what: error.localizedDescription))
        }
        if let why = DisplayPower.keyboardClientRefusal(encodingFor: { name in
            guard let method = class_getInstanceMethod(cls, NSSelectorFromString(name)),
                  let encoding = method_getTypeEncoding(method) else { return nil }
            return String(cString: encoding)
        }) {
            SkydiveLog.power.error("keyboard backlight refused: \(why, privacy: .public)")
            return .failure(DisplayPowerError(what: why))
        }
        guard let type = cls as? NSObject.Type else {
            return .failure(DisplayPowerError(what: "\(Self.className) is not an NSObject subclass"))
        }
        return .success(unsafeBitCast(type.init(), to: (any KeyboardBrightnessClientBridge).self))
    }
}

/// Seconds since the last keyboard, mouse or trackpad event (public CoreGraphics).
public enum UserInput {
    static let anyInputEventType = CGEventType(rawValue: UInt32.max)!

    public static func secondsSinceLastInput() -> Double {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInputEventType)
    }
}

// MARK: - Adapters for SkydiveCore.PanelBlackoutController

/// Readings are trusted only within `maxIdle` seconds of local input (the
/// idle dim never starts within 30 s of input) and while the panel is awake.
/// Remote input from the phone is injected and counts as input; that is
/// fine: the panel level itself does not change with it.
@MainActor
public final class BuiltInDisplayBacklight: BuiltInBacklight {
    public let kind = OwnedChangeKind.displayBrightness
    private let dimmer: DisplayServicesDimmer
    private let maxIdle: Double

    public init(osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion, maxIdle: Double = 30) {
        dimmer = DisplayServicesDimmer(osMajorVersion: osMajorVersion)
        self.maxIdle = maxIdle
    }

    public var identity: String { "builtin-display" }
    public var refusal: String? { dimmer.refusal() }
    public var isPresent: Bool { DisplayPower.builtInDisplayIDIfOnline() != nil }
    public func read() throws -> Float { try dimmer.readBrightness() }
    public func write(_ value: Float) throws { try dimmer.setBrightness(value) }
    public var readIsTrusted: Bool { UserInput.secondsSinceLastInput() < maxIdle && !dimmer.isAsleep() }
}

@MainActor
public final class BuiltInKeyboardBacklight: BuiltInBacklight {
    public let kind = OwnedChangeKind.keyboardBacklight
    private let client = CoreBrightnessKeyboardBacklight()
    private let maxIdle: Double

    public init(maxIdle: Double = 30) { self.maxIdle = maxIdle }

    public var identity: String { "builtin-keyboard" }
    public var refusal: String? { client.refusal() }
    public var isPresent: Bool { client.hasBuiltInKeyboard }

    public func read() throws -> Float {
        guard let value = try client.readBrightness() else { throw DisplayPowerError(what: "no built-in keyboard backlight") }
        return value
    }

    public func write(_ value: Float) throws { try client.setBrightness(value) }
    public var readIsTrusted: Bool { UserInput.secondsSinceLastInput() < maxIdle && !client.isSuppressedOrDimmed() }
}
