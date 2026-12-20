// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// When to show "Which agent do you want to use?", and the picker's own
// navigation. The selected agent itself lives in AgentCoordinator (persisted
// by SkydiveAgentHost under `skydive.agents.selected`); this file stores only
// whether the question was answered.

import Foundation
import SkydiveCore

/// Injected storage. Production wraps UserDefaults; the demo and tests use memory.
@MainActor
public protocol PickerStore: AnyObject {
    func string(forKey key: String) -> String?
    func set(_ value: String?, forKey key: String)
}

@MainActor
public final class InMemoryPickerStore: PickerStore {
    public private(set) var values: [String: String]
    public private(set) var writes: [String] = []

    public init(_ values: [String: String] = [:]) { self.values = values }

    public func string(forKey key: String) -> String? { values[key] }

    public func set(_ value: String?, forKey key: String) {
        writes.append(key)
        values[key] = value
    }
}

/// Production storage over UserDefaults. Not used by the demo or the tests.
@MainActor
public final class UserDefaultsPickerStore: PickerStore {
    private let defaults: UserDefaults
    public init(_ defaults: UserDefaults) { self.defaults = defaults }
    public func string(forKey key: String) -> String? { defaults.string(forKey: key) }
    public func set(_ value: String?, forKey key: String) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}

/// Decides whether the first-run question appears. It never writes the
/// selection: an existing choice is kept exactly as it is.
public enum PickerOnboarding {
    /// SkydiveAgentHost.selectedKey. Read here, never written.
    public static let hostSelectionKey = "skydive.agents.selected"
    /// This picker's own record that the question was answered or skipped.
    public static let answeredKey = "moonlid.agentPicker.answered.v1"

    public enum Launch: Equatable, Sendable {
        /// Nothing chosen before: ask.
        case newInstall
        /// The question was answered on this Mac before.
        case returning(selected: AgentID?)
        /// An older Moonlid already had an agent (or was in use): keep it, don't ask.
        case upgraded(kept: AgentID?)

        public var showsQuestion: Bool { self == .newInstall }
    }

    /// `priorUse`: the host knows this Mac used Moonlid before (a paired phone,
    /// an earlier version's settings), even if no agent was ever switched.
    @MainActor
    public static func evaluate(_ store: PickerStore, priorUse: Bool) -> Launch {
        let existing = store.string(forKey: hostSelectionKey).map(AgentID.init(rawValue:))
        if store.string(forKey: answeredKey) != nil { return .returning(selected: existing) }
        if existing != nil || priorUse {
            // Record that there's nothing to ask, without touching the selection.
            store.set("upgrade", forKey: answeredKey)
            return .upgraded(kept: existing)
        }
        return .newInstall
    }

    @MainActor
    public static func markAnswered(_ store: PickerStore, how: String) {
        store.set(how, forKey: answeredKey)
    }
}

/// The picker's navigation. Back always returns to where the user was.
public struct PickerFlow: Equatable, Sendable {
    public enum Mode: Equatable, Sendable {
        /// First run, after basic Mac setup.
        case onboarding
        /// Later, from Settings.
        case settings
    }

    public enum Screen: Equatable, Sendable {
        case choose
        case setup(AgentID)
        case openDiveDemo
    }

    public let mode: Mode
    public private(set) var screen: Screen = .choose
    private var history: [Screen] = []
    /// What the user picked on this screen (onboarding shows no checkmark until they do).
    public private(set) var picked: AgentID?
    public var showAdvanced = false

    public init(mode: Mode) { self.mode = mode }

    public var canGoBack: Bool { !history.isEmpty }

    public mutating func open(_ screen: Screen) {
        guard screen != self.screen else { return }
        history.append(self.screen)
        self.screen = screen
    }

    public mutating func pick(_ id: AgentID) {
        picked = id
        open(.setup(id))
    }

    /// Returns false at the first screen (the host's own back, if any).
    @discardableResult
    public mutating func back() -> Bool {
        guard let previous = history.popLast() else { return false }
        screen = previous
        return true
    }

    /// Selection marks: in Settings, the coordinator's choice; during onboarding,
    /// only once the user picked one here.
    public func showsSelection(selected: AgentID?) -> Bool {
        switch mode {
        case .settings: true
        case .onboarding: picked != nil && picked == selected
        }
    }
}
