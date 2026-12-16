import Foundation

// "Ready to close the lid?" — one checklist, computed from what the Mac can
// actually observe, never from "the stream is up". Shown in the Mac's
// Availability settings and, in short, on the phone. It changes nothing: each
// item that isn't ready names the owner's next step.

/// How a connected iPhone reaches this Mac.
public enum ReadinessRoute: String, Codable, Sendable, CaseIterable {
    case usb
    /// Ordinary Wi-Fi or Ethernet through a router.
    case wifi
    /// The Mac joined the iPhone's own Personal Hotspot.
    case hotspot
    /// Direct peer-to-peer Wi-Fi (AWDL), no router.
    case peerToPeer
    /// A private overlay network such as Tailscale (Remote Access).
    case privateRemote

    public var isWireless: Bool { self != .usb }

    public var label: String {
        switch self {
        case .usb: "USB cable"
        case .wifi: "Wi-Fi"
        case .hotspot: "iPhone hotspot"
        case .peerToPeer: "direct Wi-Fi"
        case .privateRemote: "private network (Remote Access)"
        }
    }

    /// The iPhone's Personal Hotspot hands out 172.20.10.0/28 and is its router.
    public static func isPersonalHotspotRouter(_ ipv4: String?) -> Bool {
        guard let ipv4 else { return false }
        let parts = ipv4.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 172 && parts[1] == 20 && parts[2] == 10 && parts[3] < 16
    }
}

public struct ClosedLidReadinessInput: Equatable, Sendable {
    public var power: PowerSnapshot
    public var policy: PowerPolicy
    /// Routes of paired iPhones whose session is admitted right now (one per session).
    public var phoneRoutes: [ReadinessRoute]
    /// A Moonlid virtual display (Extend) is being streamed.
    public var extendActive: Bool
    /// Seconds since the Extend stream last showed life: a captured frame, or the phone's
    /// periodic report (a quiet screen captures nothing, so frames alone can't tell); nil if never.
    public var secondsSinceStreamActivity: TimeInterval?
    /// On-screen windows of other apps that sit on the iPhone's display; nil if unknown.
    public var windowsOnPhoneDisplay: Int?
    public var closedLid: SleepStateReport.ClosedLidSetting
    public var availabilityActive: Bool

    public init(power: PowerSnapshot, policy: PowerPolicy, phoneRoutes: [ReadinessRoute], extendActive: Bool,
                secondsSinceStreamActivity: TimeInterval?, windowsOnPhoneDisplay: Int?,
                closedLid: SleepStateReport.ClosedLidSetting, availabilityActive: Bool) {
        self.power = power
        self.policy = policy
        self.phoneRoutes = phoneRoutes
        self.extendActive = extendActive
        self.secondsSinceStreamActivity = secondsSinceStreamActivity
        self.windowsOnPhoneDisplay = windowsOnPhoneDisplay
        self.closedLid = closedLid
        self.availabilityActive = availabilityActive
    }
}

public struct ReadinessItem: Codable, Equatable, Sendable, Identifiable {
    public enum Level: String, Codable, Sendable { case ready, caution, notReady }
    /// What the Mac can do for the owner when they click; never done without a click.
    public enum Action: String, Codable, Sendable {
        case startAvailability, stayAwakeWithLidClosed, switchToExtend, moveWindows
    }

    public var id: String
    public var level: Level
    public var text: String
    public var action: Action?

    public init(id: String, level: Level, text: String, action: Action? = nil) {
        self.id = id
        self.level = level
        self.text = text
        self.action = action
    }
}

public enum ClosedLidReadiness {
    /// No frame and no phone report for this long means the stream isn't delivering.
    /// The stream can be deliberately quiet (2 fps or less), so this is generous.
    public static let staleSeconds: TimeInterval = 10

    public static func evaluate(_ input: ClosedLidReadinessInput) -> [ReadinessItem] {
        var items: [ReadinessItem] = []

        // Power: AC by default; battery only when the owner opted in.
        switch input.power.onExternalPower {
        case true?:
            items.append(.init(id: "power", level: .ready, text: "Plugged in"))
        case false? where input.policy.allowBattery:
            let percent = input.power.batteryPercent.map { "\($0)%" } ?? "unknown"
            items.append(.init(id: "power", level: .caution,
                               text: "On battery (\(percent)); stops at the \(input.policy.batteryReserve)% reserve"))
        case false?:
            items.append(.init(id: "power", level: .notReady, text: "Plug the Mac in: closed-lid use runs on power"))
        case nil:
            items.append(.init(id: "power", level: .caution, text: "Power source unknown"))
        }

        // Heat: critical ends availability anyway; serious lowers the stream.
        switch input.power.thermal {
        case .critical:
            items.append(.init(id: "heat", level: .notReady, text: "The Mac is too hot. Let it cool, lid open, on a hard surface"))
        case .serious:
            items.append(.init(id: "heat", level: .caution, text: "The Mac is warm: video is limited until it cools"))
        case .nominal, .fair:
            break
        }

        // The phone, and how it is connected.
        let routes = Set(input.phoneRoutes)
        if routes.isEmpty {
            items.append(.init(id: "phone", level: .notReady, text: "Connect your paired iPhone"))
        } else if let wireless = Self.bestWireless(routes) {
            let level: ReadinessItem.Level = wireless == .wifi || wireless == .privateRemote ? .ready : .caution
            var text = "iPhone connected over \(wireless.label)"
            if wireless == .hotspot { text += ": uses the phone's data and battery" }
            if wireless == .peerToPeer { text += ": works only within a few metres" }
            if routes.contains(.usb) { text += ". You can unplug the cable" }
            items.append(.init(id: "phone", level: level, text: text))
        } else {
            items.append(.init(id: "phone", level: .notReady,
                               text: "iPhone connected by cable only. Join both to the same Wi-Fi before unplugging it"))
        }

        // Extend, with something on it, and frames actually flowing.
        if !input.extendActive {
            items.append(.init(id: "display", level: .notReady,
                               text: "Switch to Extend: a closed lid has no screen to mirror", action: .switchToExtend))
        } else {
            if let age = input.secondsSinceStreamActivity, age <= staleSeconds {
                items.append(.init(id: "display", level: .ready, text: "iPhone display is live"))
            } else {
                items.append(.init(id: "display", level: .notReady,
                                   text: "The iPhone display has gone quiet. Reconnect from the iPhone"))
            }
            if input.windowsOnPhoneDisplay == 0 {
                items.append(.init(id: "windows", level: .caution,
                                   text: "Nothing is on the iPhone display yet: move your agent and TextEdit there",
                                   action: .moveWindows))
            }
        }

        // The two separate sleep controls.
        if input.availabilityActive {
            items.append(.init(id: "availability", level: .ready, text: "Availability is on"))
        } else {
            // Away from home nothing can wake a sleeping Mac: say so where it matters.
            let text = routes.contains(.privateRemote) && !routes.contains(.wifi)
                ? "Start Availability: away from home, nothing can wake a sleeping Mac" : "Start Availability"
            items.append(.init(id: "availability", level: .notReady, text: text, action: .startAvailability))
        }
        switch input.closedLid {
        case .disabledByThisApp, .disabledExternally:
            items.append(.init(id: "sleep", level: .ready,
                               text: "Stay Awake with Lid Closed is on for the whole Mac. Turn Sleep Back On when you finish"))
        case .normalSleep:
            items.append(.init(id: "sleep", level: .notReady,
                               text: "Turn on Stay Awake with Lid Closed (asks for your password), or the Mac sleeps when closed",
                               action: .stayAwakeWithLidClosed))
        case .unknown:
            items.append(.init(id: "sleep", level: .caution, text: "Can't read the Mac's sleep setting"))
        }
        return items
    }

    public static func isReady(_ items: [ReadinessItem]) -> Bool { !items.contains { $0.level == .notReady } }

    /// One line for the phone: ready, or the first thing to do.
    public static func summary(_ items: [ReadinessItem]) -> String {
        if let first = items.first(where: { $0.level == .notReady }) { return "Not ready to close: \(first.text)" }
        return "Ready to close the lid"
    }

    static func bestWireless(_ routes: Set<ReadinessRoute>) -> ReadinessRoute? {
        for route in [ReadinessRoute.wifi, .privateRemote, .hotspot, .peerToPeer] where routes.contains(route) { return route }
        return nil
    }
}
