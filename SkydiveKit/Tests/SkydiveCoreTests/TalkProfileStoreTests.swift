import Foundation
import Testing
@testable import SkydiveCore

struct TalkProfileStoreTests {
    let claude = TalkPresets.suggestion(bundleID: TalkPresets.claudeBundleID, appName: "Claude")!

    @Test func newProfilesStartUntestedAndOnlyTheTestMarksThem() {
        var store = TalkProfileStore()
        var p = claude
        p.pairTested = true
        store.save(p)
        #expect(store.profile(for: TalkPresets.claudeBundleID)?.pairTested == false)
        store.setPairTested(true, id: store.profiles[0].id)
        #expect(store.profile(for: TalkPresets.claudeBundleID)?.pairTested == true)
    }

    @Test func changingTheKeyClearsTheTest() {
        var store = TalkProfileStore()
        store.save(claude)
        let id = store.profiles[0].id
        store.setPairTested(true, id: id)
        var edited = store.profiles[0]
        edited.startLead = 0.5
        store.save(edited)
        #expect(store.profiles[0].pairTested == true, "an unrelated edit keeps it")
        edited.shortcut = KeyCombo(keyCode: 0x03, modifiers: [.command], keyLabel: "F")
        store.save(edited)
        #expect(store.profiles[0].pairTested == false)
    }

    @Test func oneProfilePerApp() {
        var store = TalkProfileStore()
        store.save(claude)
        store.save(TalkProfile(bundleID: TalkPresets.claudeBundleID, appName: "Claude", shortcut: .commandD, behavior: .hold))
        #expect(store.profiles.count == 1)
        #expect(store.profiles[0].behavior == .hold)
    }

    @Test func terminalsNeverGetKeys() {
        var store = TalkProfileStore()
        store.save(TalkProfile(bundleID: "com.apple.Terminal", appName: "Terminal", shortcut: .returnKey, behavior: .toggle))
        #expect(store.profiles[0].behavior == .audioOnly)
        #expect(store.profiles[0].shortcut == nil)
        // Even a stored one that says otherwise.
        let loaded = TalkProfileStore(profiles: [TalkProfile(bundleID: "com.googlecode.iterm2", appName: "iTerm",
                                                             shortcut: .commandD, behavior: .toggle, pairTested: true)])
        #expect(loaded.profiles[0].shortcut == nil)
        #expect(loaded.profiles[0].pairTested == false)
    }

    @Test func loadingKeepsATestedPairAndRoundTrips() throws {
        var store = TalkProfileStore()
        store.save(claude)
        store.setPairTested(true, id: store.profiles[0].id)
        let reloaded = TalkProfileStore(data: store.data)
        #expect(reloaded == store)
        #expect(reloaded.profiles[0].pairTested)
    }

    @Test func startLeadIsBounded() {
        var store = TalkProfileStore()
        var p = claude
        p.startLead = 9
        store.save(p)
        #expect(store.profiles[0].startLead == TalkProfile.leadRange.upperBound)
    }

    @Test func garbageDataLoadsEmpty() {
        #expect(TalkProfileStore(data: Data("not json".utf8)).profiles.isEmpty)
    }
}
