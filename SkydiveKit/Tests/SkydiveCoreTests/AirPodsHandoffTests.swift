import Testing
@testable import SkydiveCore

struct AirPodsHandoffTests {
    @Test func bluetoothOutputDuringOrJustAfterLiveSpeechIsAHandoff() {
        #expect(AirPodsHandoff.tookAirPods(defaultOutputIsBluetooth: true, micLive: true, secondsSinceLive: 0))
        #expect(AirPodsHandoff.tookAirPods(defaultOutputIsBluetooth: true, micLive: false, secondsSinceLive: 3))
        #expect(AirPodsHandoff.tookAirPods(defaultOutputIsBluetooth: true, micLive: false, secondsSinceLive: AirPodsHandoff.window))
    }

    @Test func otherOutputChangesAreLeftAlone() {
        // Speakers or a display: not AirPods leaving the phone.
        #expect(!AirPodsHandoff.tookAirPods(defaultOutputIsBluetooth: false, micLive: true, secondsSinceLive: 0))
        // Long after speech: the owner connected headphones to the Mac themselves.
        #expect(!AirPodsHandoff.tookAirPods(defaultOutputIsBluetooth: true, micLive: false, secondsSinceLive: 120))
    }

    @Test func messagesNameTheSettingWithoutChangingIt() {
        #expect(AirPodsHandoff.macMessage.contains("When Last Connected to This Mac"))
        #expect(AirPodsHandoff.phoneMessage.contains("When Last Connected to This Mac"))
        #expect(PhoneMicStop.routeChanged.message.contains("switched to the Mac"))
    }
}
