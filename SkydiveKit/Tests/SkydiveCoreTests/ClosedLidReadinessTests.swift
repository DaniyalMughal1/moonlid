import Foundation
import Testing
@testable import SkydiveCore

struct ClosedLidReadinessTests {
    let ac = PowerSnapshot(onExternalPower: true, hasBattery: true, batteryPercent: 100, thermal: .nominal)

    func ready(_ change: (inout ClosedLidReadinessInput) -> Void = { _ in }) -> [ReadinessItem] {
        var input = ClosedLidReadinessInput(power: ac, policy: .init(), phoneRoutes: [.wifi], extendActive: true,
                                            secondsSinceStreamActivity: 0.5, windowsOnPhoneDisplay: 2,
                                            closedLid: .disabledByThisApp, availabilityActive: true)
        change(&input)
        return ClosedLidReadiness.evaluate(input)
    }

    func level(_ items: [ReadinessItem], _ id: String) -> ReadinessItem.Level? { items.first { $0.id == id }?.level }

    @Test func everythingInPlaceIsReady() {
        let items = ready()
        #expect(ClosedLidReadiness.isReady(items))
        #expect(ClosedLidReadiness.summary(items) == "Ready to close the lid")
        #expect(items.allSatisfy { $0.level == .ready })
    }

    @Test func batteryIsNotReadyUnlessOptedIn() {
        let battery = PowerSnapshot(onExternalPower: false, hasBattery: true, batteryPercent: 64, thermal: .nominal)
        #expect(level(ready { $0.power = battery }, "power") == .notReady)
        let optedIn = ready { $0.power = battery; $0.policy = PowerPolicy(allowBattery: true, batteryReserve: 30) }
        #expect(level(optedIn, "power") == .caution)
        #expect(optedIn.first { $0.id == "power" }?.text.contains("30% reserve") == true)
    }

    @Test func cableOnlyIsNotReadyAndSaysToJoinWiFiFirst() {
        let items = ready { $0.phoneRoutes = [.usb] }
        #expect(level(items, "phone") == .notReady)
        #expect(!ClosedLidReadiness.isReady(items))
        #expect(ClosedLidReadiness.summary(items).contains("same Wi-Fi"))
    }

    @Test func cablePlusWiFiSaysTheCableCanGo() {
        let items = ready { $0.phoneRoutes = [.usb, .wifi] }
        #expect(level(items, "phone") == .ready)
        #expect(items.first { $0.id == "phone" }?.text.contains("unplug the cable") == true)
    }

    @Test func routesAreDistinguished() {
        #expect(level(ready { $0.phoneRoutes = [.hotspot] }, "phone") == .caution)
        #expect(level(ready { $0.phoneRoutes = [.peerToPeer] }, "phone") == .caution)
        #expect(level(ready { $0.phoneRoutes = [.privateRemote] }, "phone") == .ready)
        #expect(level(ready { $0.phoneRoutes = [] }, "phone") == .notReady)
        // Ordinary Wi-Fi wins over the hotspot when both carry a session.
        #expect(ready { $0.phoneRoutes = [.hotspot, .wifi] }.first { $0.id == "phone" }?.text.contains("over Wi-Fi") == true)
    }

    @Test func personalHotspotRouterIsRecognised() {
        #expect(ReadinessRoute.isPersonalHotspotRouter("172.20.10.1"))
        #expect(!ReadinessRoute.isPersonalHotspotRouter("172.20.10.17"))
        #expect(!ReadinessRoute.isPersonalHotspotRouter("192.168.1.1"))
        #expect(!ReadinessRoute.isPersonalHotspotRouter(nil))
    }

    @Test func mirrorOrStaleFramesAreNotReady() {
        let mirror = ready { $0.extendActive = false }
        #expect(level(mirror, "display") == .notReady)
        #expect(mirror.first { $0.id == "display" }?.action == .switchToExtend)
        #expect(level(ready { $0.secondsSinceStreamActivity = nil }, "display") == .notReady)
        #expect(level(ready { $0.secondsSinceStreamActivity = 30 }, "display") == .notReady)
        // A deliberately quiet stream (a frame every half second or less often) is still live.
        #expect(level(ready { $0.secondsSinceStreamActivity = 5 }, "display") == .ready)
    }

    @Test func anEmptyPhoneDisplayOffersToMoveWindows() {
        let items = ready { $0.windowsOnPhoneDisplay = 0 }
        #expect(level(items, "windows") == .caution)
        #expect(items.first { $0.id == "windows" }?.action == .moveWindows)
        #expect(ClosedLidReadiness.isReady(items), "a caution doesn't block")
        #expect(level(ready { $0.windowsOnPhoneDisplay = nil }, "windows") == nil)
    }

    @Test func theTwoSleepControlsAreSeparate() {
        let noAvailability = ready { $0.availabilityActive = false }
        #expect(level(noAvailability, "availability") == .notReady)
        #expect(level(noAvailability, "sleep") == .ready)
        let normalSleep = ready { $0.closedLid = .normalSleep }
        #expect(level(normalSleep, "sleep") == .notReady)
        #expect(normalSleep.first { $0.id == "sleep" }?.action == .stayAwakeWithLidClosed)
        #expect(level(normalSleep, "availability") == .ready)
        #expect(ready().first { $0.id == "sleep" }?.text.contains("Turn Sleep Back On") == true)
    }

    @Test func awayFromHomeSaysTheMacCantBeWoken() {
        let remote = ready { $0.phoneRoutes = [.privateRemote]; $0.availabilityActive = false }
        #expect(remote.first { $0.id == "availability" }?.text.contains("nothing can wake") == true)
        #expect(ready { $0.availabilityActive = false }.first { $0.id == "availability" }?.text == "Start Availability")
    }

    @Test func heatIsReported() {
        let hot = PowerSnapshot(onExternalPower: true, hasBattery: true, batteryPercent: 100, thermal: .critical)
        #expect(level(ready { $0.power = hot }, "heat") == .notReady)
        let warm = PowerSnapshot(onExternalPower: true, hasBattery: true, batteryPercent: 100, thermal: .serious)
        #expect(level(ready { $0.power = warm }, "heat") == .caution)
        #expect(level(ready(), "heat") == nil)
    }

    @Test func summaryNamesTheFirstBlockingStep() {
        let items = ready { $0.phoneRoutes = [.usb]; $0.closedLid = .normalSleep }
        #expect(ClosedLidReadiness.summary(items).hasPrefix("Not ready to close: iPhone connected by cable only"))
    }

    @Test func statusCarriesTheReadinessLineAndOlderMessagesStillDecode() throws {
        var status = PowerStatusMessage(
            mode: .untilStopped, since: nil, deadline: nil, pending: [], power: ac,
            sleep: SleepStateReport(idleHoldActive: true, closedLid: .disabledByThisApp, lidClosed: false),
            panel: "Normal", keyboard: "Normal", display: "Virtual display live", streaming: "Connected: iPhone",
            mic: "Ready", lastEnd: nil, readiness: "Ready to close the lid")
        let decoded = try JSONDecoder().decode(PowerStatusMessage.self, from: JSONEncoder().encode(status))
        #expect(decoded.readiness == "Ready to close the lid")
        // A Mac without the field: the phone shows no readiness line, and nothing else changes.
        status.readiness = nil
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any])
        object.removeValue(forKey: "readiness")
        let old = try JSONDecoder().decode(PowerStatusMessage.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old == status)
    }
}
