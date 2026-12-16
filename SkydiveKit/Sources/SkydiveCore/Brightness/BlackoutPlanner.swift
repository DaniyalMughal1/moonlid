import Foundation

// Decisions for darkening the built-in panel and keyboard backlight while the
// lid is closed, and putting them back. Pure functions; the controller below
// and the macOS adapters supply readings. Design follows Insomnia's
// lid-close findings (docs/lid-close.md, docs/recovery.md, MIT, © 2026 Krish
// Garg) adapted for a session whose phone must keep a normally lit picture:
// only the built-in hardware backlight is ever touched, never a video
// filter, overlay, gamma table or global display sleep.

/// One built-in backlight as seen at a moment.
public struct BacklightReading: Equatable, Sendable {
    /// nil = could not be read.
    public var current: Float?
    /// The reading is the owner's own level: panel awake, not idle-dimmed or
    /// suppressed, recent local input.
    public var trusted: Bool
    /// Last trusted reading taken while the lid was open, if any.
    public var sample: Float?
    /// Why the private control is refused on this Mac, if it is.
    public var refusal: String?
    /// The device exists (a Mac may have no keyboard backlight).
    public var present: Bool

    public init(current: Float?, trusted: Bool, sample: Float?, refusal: String? = nil, present: Bool = true) {
        self.current = current
        self.trusted = trusted
        self.sample = sample
        self.refusal = refusal
        self.present = present
    }
}

/// What macOS says about the built-in panel at lid close.
public struct PanelContext: Equatable, Sendable {
    /// In the online display list (`CGGetOnlineDisplayList` + `CGDisplayIsBuiltin`).
    public var builtInOnline: Bool
    /// `CGDisplayIsAsleep` for the built-in panel.
    public var builtInAsleep: Bool

    public init(builtInOnline: Bool, builtInAsleep: Bool) {
        self.builtInOnline = builtInOnline
        self.builtInAsleep = builtInAsleep
    }
}

public enum BacklightCloseDecision: Equatable, Sendable {
    /// macOS already powered it down, or it is already at 0: no write, no ownership.
    case leaveAlone(String)
    /// The private control is refused on this OS: show "automatic dimming unavailable".
    case unavailable(String)
    /// Journal `save`, then write 0 and read back.
    case darken(save: Float)
    /// No nonzero level is known, so 0 could not be undone: don't write it.
    case cannotSave(String)
}

public enum BacklightRecheck: Equatable, Sendable {
    case settled
    /// macOS put our 0 back during wake: write the saved level once more.
    case retry
    case giveUp(String)
}

public enum BlackoutPlanner {
    public static let tolerance: Float = 0.01

    /// `alreadySaved` is a saved level still journaled from an earlier close
    /// that was never restored. It wins over anything read now, so an
    /// automatic zero never replaces a good saved level.
    public static func onClose(_ reading: BacklightReading, panel: PanelContext?, alreadySaved: Float?) -> BacklightCloseDecision {
        guard reading.present else { return .leaveAlone("no such backlight") }
        if let panel {
            // Only the display depends on panel state; the keyboard passes nil.
            if !panel.builtInOnline {
                return .leaveAlone("macOS took the built-in display out of the layout (backlight off is likely but unverified)")
            }
            if panel.builtInAsleep {
                return .leaveAlone("the built-in display is asleep; not waking it to set a level")
            }
        }
        if let refusal = reading.refusal { return .unavailable(refusal) }
        if let saved = alreadySaved, saved > tolerance { return .darken(save: saved) }
        guard let current = reading.current else { return .cannotSave("the current level can't be read") }
        if current <= tolerance { return .leaveAlone("already at 0; nothing to darken or own") }
        // Prefer the last open-lid sample: by the time the close is reported
        // the ambient sensor is covered and auto-brightness has pulled the
        // panel down. Then a trusted read. Then any nonzero read: a dim
        // panel on reopen beats a black one.
        if let sample = reading.sample, sample > tolerance { return .darken(save: sample) }
        return .darken(save: current)
    }

    /// After a restore write, about two seconds later.
    public static func recheck(restored: Float, current: Float?, retriesUsed: Int) -> BacklightRecheck {
        guard let current else {
            return retriesUsed == 0 ? .retry : .giveUp("brightness can't be read back; use the brightness keys")
        }
        if abs(current - restored) <= tolerance { return .settled }
        if current <= tolerance {
            // Our 0 came back (macOS overwrote the early restore during wake).
            return retriesUsed == 0 ? .retry : .giveUp("macOS kept the panel at 0; use the brightness keys")
        }
        // Any other value: the owner or macOS set it since. The newer value wins.
        return .settled
    }
}
