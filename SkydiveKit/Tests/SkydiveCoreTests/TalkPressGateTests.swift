import Testing
@testable import SkydiveCore

struct TalkPressGateTests {
    @Test func releaseBeforePermissionCancelsThePress() throws {
        var gate = TalkPressGate()
        let token = try #require(gate.begin(.holdToTalk) as TalkPressGate.Token?)
        let release = gate.release(token)
        #expect(release == .cancelledBeforeStart)
        // The permission answer arrives after the finger lifted: nothing starts.
        #expect(!gate.mayStart(token))
        let started = gate.started(token)
        #expect(!started)
        #expect(gate.phase == .idle)
    }

    @Test func aNormalPressEndsOnce() throws {
        var gate = TalkPressGate()
        let token = try #require(gate.begin(.holdToTalk) as TalkPressGate.Token?)
        #expect(gate.mayStart(token))
        let started = gate.started(token)
        #expect(started)
        let first = gate.release(token)
        let second = gate.release(token)
        let any = gate.endAny()
        #expect(first == .stopLive)
        #expect(second == .ignore, "a second release does nothing")
        #expect(any == .ignore)
    }

    @Test func anOlderReleaseNeverEndsANewerPress() throws {
        var gate = TalkPressGate()
        let first = try #require(gate.begin(.holdToTalk) as TalkPressGate.Token?)
        gate.started(first)
        let muted = gate.endAny()   // muted by the Mac, say
        #expect(muted == .stopLive)
        let second = try #require(gate.begin(.holdToTalk) as TalkPressGate.Token?)
        gate.started(second)
        let late = gate.release(first)
        #expect(late == .ignore)
        #expect(gate.phase == .live(second, .holdToTalk))
    }

    @Test func oneSurfaceAtATime() throws {
        var gate = TalkPressGate()
        let thumb = try #require(gate.begin(.holdToTalk) as TalkPressGate.Token?)
        let tray = gate.begin(.holdToTalk)
        let handsFree = gate.begin(.handsFree)
        #expect(tray == nil, "the tray can't start a second press")
        #expect(handsFree == nil)
        gate.started(thumb)
        let later = gate.begin(.handsFree)
        #expect(later == nil)
    }

    @Test func aRefusedStartFreesTheGate() throws {
        var gate = TalkPressGate()
        let token = try #require(gate.begin(.handsFree) as TalkPressGate.Token?)
        gate.failed(token)
        #expect(gate.phase == .idle)
        let release = gate.release(token)
        #expect(release == .ignore)
        let again = gate.begin(.handsFree)
        #expect(again != nil)
    }

    @Test func tokensAreUnique() throws {
        var gate = TalkPressGate()
        let a = try #require(gate.begin(.holdToTalk) as TalkPressGate.Token?)
        _ = gate.release(a)
        let b = try #require(gate.begin(.holdToTalk) as TalkPressGate.Token?)
        #expect(a != b)
    }
}
