// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// The phone's compact "current agent" picker. It renders only the choices in
// the Mac's last AgentStateMessage (the agents the owner approved on that
// Mac) and builds commands through PhoneAgentState, so the Mac stays
// authoritative. Setup details, keys and paths never reach the phone: a
// choice that isn't ready says so in general words.

import Foundation
import SkydiveCore

public struct PhonePickerRow: Identifiable, Equatable, Sendable {
    public var id: AgentID
    public var title: String
    /// "Cloud · Google · gemini-4-live", "On this Mac"…
    public var location: String
    public var status: ChoiceStatus
    public var controls: [SupportedControl]
    public var isCurrent: Bool
    /// The Mac would accept a select for it now.
    public var canChoose: Bool

    public var accessibilityLabel: String {
        var parts = [title, location, "Status: \(status.label)"]
        if isCurrent { parts.append("Current agent") }
        return parts.joined(separator: ". ")
    }
}

public struct PhonePickerModel: Equatable, Sendable {
    public var current: PhonePickerRow?
    public var rows: [PhonePickerRow]
    /// Shown above the list: offline, stop unconfirmed, or the Mac's phase.
    public var banner: String?
    public var canConfirmStopped: Bool
    public var isStale: Bool

    /// Plain status words for the phone. Setup specifics stay on the Mac.
    public static func phoneStatus(_ readiness: AgentReadiness) -> ChoiceStatus {
        switch readiness {
        case .ready: .ready
        case .needsSetup, .needsFix: ChoiceStatus("Finish setup on the Mac", .attention)
        case .unavailable: ChoiceStatus("Not available on this Mac", .blocked)
        case .checking: .checking
        }
    }

    public init(_ phone: PhoneAgentState) {
        guard let state = phone.state else {
            current = nil
            rows = []
            banner = "Not connected to a Mac"
            canConfirmStopped = false
            isStale = false
            return
        }
        isStale = phone.stale
        let rows = state.choices.map { choice in
            PhonePickerRow(
                id: choice.descriptor.id, title: choice.descriptor.label, location: choice.descriptor.location.label,
                status: Self.phoneStatus(choice.readiness), controls: SupportedControl.list(choice.descriptor.capabilities),
                isCurrent: choice.descriptor.id == state.selected,
                canChoose: phone.select(choice.descriptor.id) != nil)
        }
        self.rows = rows
        current = rows.first { $0.isCurrent }
        canConfirmStopped = phone.allows(.confirmStopped)
        if phone.stale {
            banner = "Reconnecting to the Mac… Choices are paused."
        } else if state.stopUnconfirmed {
            banner = "Stop sent. Check the Mac screen. You can switch agents after you confirm it stopped."
        } else {
            banner = nil
        }
    }
}
