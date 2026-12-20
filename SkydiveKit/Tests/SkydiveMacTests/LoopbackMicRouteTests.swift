import Foundation
import Testing
@testable import SkydiveCore
@testable import SkydiveMac

/// Frames of a press that is already playing go from the network queue straight to the
/// player; everything else still goes through the main actor. No audio device is needed:
/// what reaches the player shows in `pendingSeconds`.
struct LoopbackMicRouteTests {
    private func packet(_ sequence: UInt32, generation: UInt32 = 7, end: Bool = false) -> MicPacket {
        MicPacket(endOfStream: end, generation: generation, sequence: sequence, timestamp: UInt64(sequence) * 960,
                  payload: end ? Data() : Data([1, 2, 3]))
    }

    private func frames(_ player: LoopbackMicPlayer) -> Int {
        Int((player.pendingSeconds() / LoopbackPlayout.frameSeconds).rounded())
    }

    @Test func nothingGoesDirectlyUntilTheMainActorPlaysThePress() {
        let player = LoopbackMicPlayer(deviceUID: "test")
        #expect(!player.receiveRouted(packet(1), session: "phone"))
        player.receive(packet(1))
        player.openRoute(session: "phone", generation: 7)
        #expect(player.receiveRouted(packet(2), session: "phone"))
        #expect(frames(player) == 2)
    }

    @Test func onlyThatPhonesFramesOfThatPressGoDirectly() {
        let player = LoopbackMicPlayer(deviceUID: "test")
        player.openRoute(session: "phone", generation: 7)
        #expect(!player.receiveRouted(packet(2), session: "other phone"))
        #expect(!player.receiveRouted(packet(1, generation: 8), session: "phone"))
        // The end of the press always goes through the main actor.
        #expect(!player.receiveRouted(packet(3, end: true), session: "phone"))
        #expect(frames(player) == 0)
    }

    @Test func silencingClosesTheRouteSoNoLaterFramePlays() {
        let player = LoopbackMicPlayer(deviceUID: "test")
        player.openRoute(session: "phone", generation: 7)
        #expect(player.receiveRouted(packet(1), session: "phone"))
        player.silence("release")
        #expect(!player.receiveRouted(packet(2), session: "phone"))
        #expect(frames(player) == 0)

        player.openRoute(session: "phone", generation: 7)
        player.closeRoute()
        #expect(!player.receiveRouted(packet(3), session: "phone"))
    }

    @Test func theRouteFindsTheCurrentPlayerFromAWireMessage() throws {
        let route = LoopbackMicRoute()
        let message = try #require(SkydiveEnvelope.micMessage(packet(1)))
        #expect(!route.play(message, session: "phone"))
        let player = LoopbackMicPlayer(deviceUID: "test")
        route.set(player)
        #expect(!route.play(message, session: "phone"))
        player.openRoute(session: "phone", generation: 7)
        #expect(route.play(message, session: "phone"))
        #expect(!route.play(["type": "skydiveMic", "p": "not base64"], session: "phone"))
        route.set(nil)
        #expect(!route.play(message, session: "phone"))
        #expect(frames(player) == 1)
    }
}
