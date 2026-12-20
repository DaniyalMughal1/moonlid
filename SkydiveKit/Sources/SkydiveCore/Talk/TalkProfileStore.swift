import Foundation

/// The owner's Talk profiles, kept on this Mac only. The phone never sends,
/// reads or names one: it only asks to talk. One profile per app.
public struct TalkProfileStore: Equatable, Sendable {
    public static let defaultsKey = "skydive.talk.profiles"

    public private(set) var profiles: [TalkProfile]

    /// Loads stored profiles as they were (a tested pair stays tested), still
    /// applying the safety rules and one profile per app.
    public init(profiles: [TalkProfile] = []) {
        var kept: [TalkProfile] = []
        for profile in profiles where !kept.contains(where: { $0.bundleID == profile.bundleID }) {
            kept.append(Self.sanitized(profile))
        }
        self.profiles = kept
    }

    public init(data: Data?) {
        let decoded = data.flatMap { try? JSONDecoder().decode([TalkProfile].self, from: $0) } ?? []
        self.init(profiles: decoded)
    }

    public var data: Data? { try? JSONEncoder().encode(profiles) }

    public func profile(for bundleID: String) -> TalkProfile? {
        profiles.first { $0.bundleID == bundleID }
    }

    /// Adds or edits a profile from the Mac's settings (by ID, or the same
    /// app). Only the Mac-side test marks a pair tested: a new profile starts
    /// untested, and changing the key or behavior clears the test.
    public mutating func save(_ incoming: TalkProfile) {
        var profile = Self.sanitized(incoming)
        let existing = profiles.firstIndex { $0.id == profile.id } ?? profiles.firstIndex { $0.bundleID == profile.bundleID }
        if let index = existing {
            let old = profiles[index]
            let samePair = old.bundleID == profile.bundleID && old.shortcut == profile.shortcut && old.behavior == profile.behavior
            profile.pairTested = samePair && old.pairTested && profile.behavior.sendsKeys
            profile.testedWindowKind = profile.pairTested ? old.testedWindowKind : nil
            profile.id = old.id
            profiles[index] = profile
            profiles.removeAll { $0.bundleID == profile.bundleID && $0.id != profile.id }
        } else {
            profile.pairTested = false
            profile.testedWindowKind = nil
            profiles.append(profile)
        }
    }

    /// Terminals never get keys: a bundle ID can't prove which program has
    /// the focus, so they are audio-only. The start lead stays bounded.
    private static func sanitized(_ incoming: TalkProfile) -> TalkProfile {
        var profile = incoming
        if TalkPresets.isTerminal(profile.bundleID) {
            profile.behavior = .audioOnly
            profile.shortcut = nil
        }
        if !profile.behavior.sendsKeys { profile.pairTested = false }
        if !profile.pairTested { profile.testedWindowKind = nil }
        profile.startLead = min(max(profile.startLead, TalkProfile.leadRange.lowerBound), TalkProfile.leadRange.upperBound)
        return profile
    }

    public mutating func remove(id: UUID) {
        profiles.removeAll { $0.id == id }
    }

    /// The owner watched one start/stop pair work (or not) in the Mac-side
    /// test, in `windowKind` of window. Keys then go only to that kind.
    public mutating func setPairTested(_ tested: Bool, id: UUID, windowKind: FocusWindowKind? = nil) {
        guard let index = profiles.firstIndex(where: { $0.id == id }), profiles[index].behavior.sendsKeys else { return }
        profiles[index].pairTested = tested
        profiles[index].testedWindowKind = tested && windowKind != .unknown ? windowKind : nil
    }
}
