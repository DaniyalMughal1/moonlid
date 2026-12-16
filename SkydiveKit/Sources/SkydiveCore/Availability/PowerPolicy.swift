import Foundation

/// Thermal pressure as `ProcessInfo.ThermalState` reports it, without the Foundation dependency in tests.
public enum ThermalLevel: Int, Codable, Comparable, Sendable {
    case nominal, fair, serious, critical
    public static func < (a: ThermalLevel, b: ThermalLevel) -> Bool { a.rawValue < b.rawValue }
}

/// What the Mac reports about power right now. nil fields could not be read.
public struct PowerSnapshot: Codable, Equatable, Sendable {
    public var onExternalPower: Bool?
    public var hasBattery: Bool
    public var batteryPercent: Int?
    public var thermal: ThermalLevel

    public init(onExternalPower: Bool?, hasBattery: Bool, batteryPercent: Int?, thermal: ThermalLevel) {
        self.onExternalPower = onExternalPower
        self.hasBattery = hasBattery
        self.batteryPercent = batteryPercent
        self.thermal = thermal
    }

    public var sourceLabel: String {
        switch onExternalPower {
        case true?: "Power adapter"
        case false?: hasBattery ? "Battery" : "Unknown source"
        case nil: "Power source unknown"
        }
    }
}

/// Where availability may run. Battery use is an explicit opt-in.
public struct PowerPolicy: Codable, Equatable, Sendable {
    public static let defaultReserve = 30
    public static let reserveRange = 5...90

    /// false = AC-only (the default): unplugging ends the hold.
    public var allowBattery: Bool
    /// End the hold when battery falls to this percentage (battery opt-in only).
    public var batteryReserve: Int

    public init(allowBattery: Bool = false, batteryReserve: Int = PowerPolicy.defaultReserve) {
        self.allowBattery = allowBattery
        self.batteryReserve = min(max(batteryReserve, Self.reserveRange.lowerBound), Self.reserveRange.upperBound)
    }
}

/// What the safety monitor tells the host to do.
public enum SafetyDecision: Equatable, Sendable {
    case proceed
    /// Keep the hold but lower video load (fps, resolution) until pressure drops.
    case reduceWork
    /// Keep going, but show this warning.
    case warn(String)
    case end(SafetyStop)
}

/// Pure checks run at start and on every power or thermal change. macOS's
/// own thermal and battery protections are never overridden: this only ever
/// ends or lightens the session.
public enum SafetyPolicy {
    public static func canStart(_ snapshot: PowerSnapshot, policy: PowerPolicy) -> Result<Void, AvailabilityError> {
        if snapshot.thermal == .critical {
            return .failure(.startRefused("The Mac is at critical heat. Let it cool first."))
        }
        switch snapshot.onExternalPower {
        case true?:
            return .success(())
        case false?:
            guard snapshot.hasBattery else { return .success(()) }
            guard policy.allowBattery else {
                return .failure(.startRefused("Plug in the power adapter, or allow battery use in Availability settings."))
            }
            if let percent = snapshot.batteryPercent, percent <= policy.batteryReserve {
                return .failure(.startRefused("Battery is at \(percent)%, at or below the \(policy.batteryReserve)% reserve."))
            }
            return .success(())
        case nil:
            // Unknown source: allowed only if battery use is allowed anyway.
            return policy.allowBattery ? .success(()) : .failure(.startRefused("The power source can't be read, and availability is set to AC only."))
        }
    }

    public static func evaluate(_ snapshot: PowerSnapshot, policy: PowerPolicy) -> SafetyDecision {
        if snapshot.thermal == .critical { return .end(.criticalHeat) }

        let onBattery = snapshot.hasBattery && snapshot.onExternalPower == false
        if onBattery {
            if !policy.allowBattery {
                // AC-only: an unplug ends it. An unknown-to-battery change counts too.
                return .end(.unpluggedInACOnlyMode)
            }
            if let percent = snapshot.batteryPercent, percent <= policy.batteryReserve {
                return .end(.batteryReserve(policy.batteryReserve))
            }
        }
        if snapshot.thermal == .serious { return .reduceWork }
        if onBattery, snapshot.batteryPercent == nil {
            return .warn("Battery level can't be read; the \(policy.batteryReserve)% reserve can't be enforced.")
        }
        if snapshot.onExternalPower == nil && !policy.allowBattery {
            return .warn("The power source can't be read; unplugging may not be detected.")
        }
        return .proceed
    }
}
