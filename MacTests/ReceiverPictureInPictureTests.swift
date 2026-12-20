import XCTest

final class ReceiverPictureInPictureTests: XCTestCase {

    // MARK: - Preference

    func testPictureInPictureIsOnForANewInstall() {
        XCTAssertTrue(ReceiverControlPreferences().pictureInPictureEnabled)
    }

    func testTurningPictureInPictureOffSurvivesARelaunch() throws {
        let suite = "ReceiverPictureInPictureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = ReceiverControlPreferencesRepository(defaults: defaults)
        var preferences = repository.load()
        preferences.pictureInPictureEnabled = false
        repository.save(preferences)

        XCTAssertFalse(repository.load().pictureInPictureEnabled)
    }

    func testSchemaFourteenPreferencesMigrateWithPictureInPictureOnAndKeepOtherChoices() throws {
        let suite = "ReceiverPictureInPictureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = ReceiverControlPreferencesRepository(defaults: defaults)
        var old = ReceiverControlPreferences()
        old.version = 14
        old.smartTouchEnabled = true
        old.hapticsEnabled = false
        let encoded = try JSONEncoder().encode(old)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "pictureInPictureEnabled")
        defaults.set(try JSONSerialization.data(withJSONObject: object),
                     forKey: ReceiverControlPreferencesRepository.defaultsKey)

        let migrated = repository.load()
        XCTAssertEqual(migrated.version, ReceiverControlPreferences.schemaVersion)
        XCTAssertTrue(migrated.pictureInPictureEnabled)
        XCTAssertTrue(migrated.smartTouchEnabled)
        XCTAssertFalse(migrated.hapticsEnabled)
    }

    // MARK: - Conditions and availability

    private func conditions(preference: Bool = true,
                            supported: Bool = true,
                            displayLayer: Bool = true,
                            surface: Bool = true,
                            phase: ReceiverSessionPhase = .connected,
                            video: Bool = true) -> ReceiverPictureInPictureConditions {
        ReceiverPictureInPictureConditions(
            preferenceEnabled: preference, systemSupported: supported,
            rendersThroughDisplayLayer: displayLayer, receiverSurfaceShown: surface,
            sessionPhase: phase, videoEnabled: video)
    }

    func testAvailableOnlyForALiveSessionTheSystemCanShow() {
        XCTAssertEqual(conditions().availability(systemPossible: true), .available)
        XCTAssertEqual(conditions().availability(systemPossible: false), .waitingForVideo)
    }

    func testTurnedOffNeverHostsAControllerSoNothingCanStartAutomatically() {
        let off = conditions(preference: false)
        XCTAssertFalse(off.hostsController)
        XCTAssertFalse(off.sustainsActiveWindow)
        XCTAssertEqual(off.availability(systemPossible: true), .turnedOff)
    }

    func testPersistentReasonsWinOverWaitingForVideo() {
        let unsupported = conditions(supported: false, surface: false, phase: .disconnected)
        XCTAssertEqual(unsupported.availability(systemPossible: false), .unsupported)
        let metal = conditions(displayLayer: false, surface: false, phase: .disconnected)
        XCTAssertEqual(metal.availability(systemPossible: false), .requiresSystemVideoLayer)
        XCTAssertFalse(metal.hostsController)
    }

    func testNoControllerWithoutAReceiverSurface() {
        let idle = conditions(surface: false, phase: .disconnected)
        XCTAssertFalse(idle.hostsController)
        XCTAssertEqual(idle.availability(systemPossible: true), .waitingForVideo)
    }

    func testVideoOffIsNotLiveAndClosesAnOpenWindow() {
        let videoOff = conditions(video: false)
        XCTAssertTrue(videoOff.hostsController)
        XCTAssertFalse(videoOff.showsLiveVideo)
        XCTAssertFalse(videoOff.sustainsActiveWindow)
        XCTAssertEqual(videoOff.availability(systemPossible: true), .waitingForVideo)
    }

    func testPauseAndRecoveryKeepAnOpenWindowButAreNotLive() {
        for phase in [ReceiverSessionPhase.paused, .reconnecting, .connecting] {
            let interrupted = conditions(phase: phase)
            XCTAssertTrue(interrupted.sustainsActiveWindow, "\(phase)")
            XCTAssertFalse(interrupted.showsLiveVideo, "\(phase)")
            XCTAssertEqual(interrupted.availability(systemPossible: true), .waitingForVideo, "\(phase)")
        }
    }

    func testEndedSessionsCloseAnOpenWindow() {
        for phase in [ReceiverSessionPhase.disconnected, .reconnectFailed, .unrecoverable, .peerDisconnected] {
            XCTAssertFalse(conditions(phase: phase).sustainsActiveWindow, "\(phase)")
        }
    }

    func testDisablingThePreferenceOrSwitchingToMetalClosesAnOpenWindow() {
        XCTAssertFalse(conditions(preference: false).sustainsActiveWindow)
        XCTAssertFalse(conditions(displayLayer: false).sustainsActiveWindow)
        XCTAssertTrue(conditions().sustainsActiveWindow)
    }

    // MARK: - Lifecycle

    func testAppSwitchWithoutPictureInPictureLingersAsBefore() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: false), .linger)
        XCTAssertFalse(lifecycle.sceneDidActivate())
    }

    func testLockingWithAWindowUpKeepsTheSessionInsteadOfSleeping() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        _ = lifecycle.pictureInPictureWillStart()
        lifecycle.pictureInPictureDidStart()
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: true), .holdLocked)
        XCTAssertTrue(lifecycle.holdsLockedSession)
        // The held lock already handles this background stint: no second linger.
        XCTAssertFalse(lifecycle.pictureInPictureDidEnd())
        XCTAssertTrue(lifecycle.holdsLockedSession)
    }

    func testManualWindowKeepsTheStreamLiveThenLingersWhenClosedInTheBackground() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        XCTAssertFalse(lifecycle.pictureInPictureWillStart())
        lifecycle.pictureInPictureDidStart()
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: false), .keepLive)

        lifecycle.pictureInPictureWillStop()
        XCTAssertTrue(lifecycle.pictureInPictureDidEnd())
        // Applied once only.
        XCTAssertFalse(lifecycle.pictureInPictureDidEnd())
    }

    func testAutomaticStartAfterTheLingerUndoesItAndClosingReappliesIt() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: false), .linger)
        XCTAssertTrue(lifecycle.pictureInPictureWillStart())
        lifecycle.pictureInPictureDidStart()

        XCTAssertTrue(lifecycle.pictureInPictureDidEnd())
    }

    func testAutomaticStartBeforeTheBackgroundCallbackNeverLingers() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        XCTAssertFalse(lifecycle.pictureInPictureWillStart())
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: false), .keepLive)
        lifecycle.pictureInPictureDidStart()
    }

    func testFailedStartAfterTheLingerDoesNotLingerTwice() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: false), .linger)
        XCTAssertFalse(lifecycle.pictureInPictureDidEnd())
    }

    // MARK: - Locking during Picture in Picture

    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

    /// Streaming, then Picture in Picture over another app.
    private func windowUpInTheBackground() -> ReceiverPictureInPictureLifecycle {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        _ = lifecycle.pictureInPictureWillStart()
        lifecycle.pictureInPictureDidStart()
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: false, now: t0), .keepLive)
        return lifecycle
    }

    func testLockThenWindowStopKeepsTheSession() {
        var lifecycle = windowUpInTheBackground()
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 1), .holdLocked)
        XCTAssertEqual(lifecycle.presence, .lockedInPictureInPicture)
        // AVKit stops the window after the lock: nothing more to apply.
        lifecycle.pictureInPictureWillStop()
        XCTAssertFalse(lifecycle.pictureInPictureDidEnd(now: t0 + 1.2))
        XCTAssertTrue(lifecycle.holdsLockedSession)
    }

    func testWindowStopThenLockStillKeepsTheSession() {
        var lifecycle = windowUpInTheBackground()
        // AVKit stops the window first: the usual linger applies...
        lifecycle.pictureInPictureWillStop()
        XCTAssertTrue(lifecycle.pictureInPictureDidEnd(now: t0 + 1))
        XCTAssertEqual(lifecycle.presence, .lingering)
        // ...and the lock that follows still counts as a Picture in Picture lock.
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 1.5), .holdLocked)
        XCTAssertTrue(lifecycle.holdsLockedSession)
    }

    func testRepeatedLockCallbacksKeepHoldingTheSession() {
        var lifecycle = windowUpInTheBackground()
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 1), .holdLocked)
        lifecycle.pictureInPictureWillStop()
        _ = lifecycle.pictureInPictureDidEnd(now: t0 + 2)
        // A late lock or background signal never turns the held lock into a sleep.
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 60), .holdLocked)
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: true, now: t0 + 60), .holdLocked)
    }

    func testLockFromTheForegroundWithAWindowUpKeepsTheSessionInEitherOrder() {
        // Lock notification first, then the scene backgrounds (protected data still readable).
        var lockFirst = ReceiverPictureInPictureLifecycle()
        _ = lockFirst.pictureInPictureWillStart()
        lockFirst.pictureInPictureDidStart()
        XCTAssertEqual(lockFirst.deviceWillLock(now: t0), .holdLocked)
        XCTAssertEqual(lockFirst.sceneDidBackground(deviceLocked: false, now: t0), .holdLocked)

        // The scene backgrounds already locked, then the lock notification.
        var backgroundFirst = ReceiverPictureInPictureLifecycle()
        _ = backgroundFirst.pictureInPictureWillStart()
        backgroundFirst.pictureInPictureDidStart()
        XCTAssertEqual(backgroundFirst.sceneDidBackground(deviceLocked: true, now: t0), .holdLocked)
        XCTAssertEqual(backgroundFirst.deviceWillLock(now: t0), .holdLocked)
    }

    func testAWindowStoppingAsTheLockArrivesStillCounts() {
        var lifecycle = windowUpInTheBackground()
        lifecycle.pictureInPictureWillStop()   // engaged until it has ended
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 1), .holdLocked)
    }

    func testNormalLockInTheForegroundStillSleeps() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0), .sleep)
        XCTAssertEqual(lifecycle.presence, .foreground, "the scene's background follows")
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: true, now: t0), .sleep)
        XCTAssertEqual(lifecycle.presence, .asleep)
        XCTAssertFalse(lifecycle.holdsLockedSession)
    }

    func testNormalLockAfterAPlainAppSwitchStillSleeps() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: false, now: t0), .linger)
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 1), .sleep)
        XCTAssertEqual(lifecycle.presence, .asleep)
        XCTAssertFalse(lifecycle.pictureInPictureDidEnd(), "the sleep replaces the linger")
    }

    func testLockLongAfterTheWindowWasClosedSleepsAsWithoutPictureInPicture() {
        var lifecycle = windowUpInTheBackground()
        lifecycle.pictureInPictureWillStop()
        XCTAssertTrue(lifecycle.pictureInPictureDidEnd(now: t0 + 1))
        let later = t0 + 1 + ReceiverPictureInPictureLifecycle.lockGrace + 0.5
        XCTAssertEqual(lifecycle.deviceWillLock(now: later), .sleep)
        XCTAssertEqual(lifecycle.presence, .asleep)
    }

    func testAWindowClosedInAnEarlierBackgroundStintNeverCountsForALaterLock() {
        var lifecycle = windowUpInTheBackground()
        lifecycle.pictureInPictureWillStop()
        _ = lifecycle.pictureInPictureDidEnd(now: t0 + 1)
        _ = lifecycle.sceneDidActivate()
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 2), .sleep)
    }

    func testUnlockingIntoAnotherAppShowsASurvivingWindowAgain() {
        var lifecycle = windowUpInTheBackground()
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 1), .holdLocked)
        XCTAssertEqual(lifecycle.deviceDidUnlock(appActive: false, appLocked: false), .resumeWindow)
        XCTAssertEqual(lifecycle.presence, .live)
        // Closing it there applies the usual linger.
        lifecycle.pictureInPictureWillStop()
        XCTAssertTrue(lifecycle.pictureInPictureDidEnd(now: t0 + 30))
    }

    func testUnlockingIntoAnotherAppAfterTheWindowClosedKeepsTheSessionHidden() {
        var lifecycle = windowUpInTheBackground()
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 1), .holdLocked)
        lifecycle.pictureInPictureWillStop()
        _ = lifecycle.pictureInPictureDidEnd(now: t0 + 1)
        XCTAssertEqual(lifecycle.deviceDidUnlock(appActive: false, appLocked: false), .stayHidden)
        XCTAssertEqual(lifecycle.presence, .lingering, "kept like an app switch, back with the app")
        XCTAssertFalse(lifecycle.sceneDidActivate())
        XCTAssertEqual(lifecycle.presence, .foreground)
    }

    func testAppLockClosesASurvivingWindowAtUnlockAndKeepsThePictureHidden() {
        var lifecycle = windowUpInTheBackground()
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 1), .holdLocked)
        XCTAssertEqual(lifecycle.deviceDidUnlock(appActive: false, appLocked: true), .closeWindowForAppLock)
        XCTAssertTrue(lifecycle.holdsLockedSession, "nothing shows until App Lock is unlocked in the app")
        lifecycle.pictureInPictureWillStop()
        XCTAssertFalse(lifecycle.pictureInPictureDidEnd(now: t0 + 2))
        XCTAssertEqual(lifecycle.deviceDidUnlock(appActive: false, appLocked: true), .stayHidden)
    }

    func testUnlockingIntoTheAppLeavesTheReturnToActivation() {
        var lifecycle = windowUpInTheBackground()
        XCTAssertEqual(lifecycle.deviceWillLock(now: t0 + 1), .holdLocked)
        XCTAssertEqual(lifecycle.deviceDidUnlock(appActive: true, appLocked: false), .none)
        // Back in the app: the full receiver returns and the window closes.
        XCTAssertTrue(lifecycle.sceneDidActivate())
        XCTAssertFalse(lifecycle.holdsLockedSession)
    }

    func testUnlockWithoutAHeldLockChangesNothing() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: false, now: t0), .linger)
        XCTAssertEqual(lifecycle.deviceDidUnlock(appActive: false, appLocked: false), .none)
        XCTAssertEqual(lifecycle.presence, .lingering)
    }

    func testAHeldLockShowsPlaysAndRecoversNothingUntilTheReturn() {
        let held = ReceiverLocalMediaPolicy.resolve(presence: .lockedInPictureInPicture, presentation: .session,
                                                   pictureInPictureEngaged: true)
        XCTAssertEqual(held, ReceiverLocalMediaPolicy(renderingPaused: true, audioSuspended: true, recoveryParked: true),
                       "even with the window still engaged, nothing of the Mac shows or plays while locked")
    }

    func testReturningToTheAppStopsTheWindow() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        _ = lifecycle.pictureInPictureWillStart()
        lifecycle.pictureInPictureDidStart()
        _ = lifecycle.sceneDidBackground(deviceLocked: false)
        XCTAssertTrue(lifecycle.sceneDidActivate())
        // The stop then arrives through AVKit while in the foreground.
        lifecycle.pictureInPictureWillStop()
        XCTAssertFalse(lifecycle.pictureInPictureDidEnd())
    }

    func testAWindowStartedInTheForegroundIsNotStoppedByReactivation() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        _ = lifecycle.pictureInPictureWillStart()
        lifecycle.pictureInPictureDidStart()
        XCTAssertFalse(lifecycle.sceneDidActivate())
    }

    func testAWindowAlreadyRestoringIsNotStoppedAgain() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        _ = lifecycle.pictureInPictureWillStart()
        lifecycle.pictureInPictureDidStart()
        _ = lifecycle.sceneDidBackground(deviceLocked: false)
        lifecycle.pictureInPictureWillStop()
        XCTAssertFalse(lifecycle.sceneDidActivate())
    }

    func testPlaceholderShowsOnlyWhileTheWindowIsUp() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        XCTAssertFalse(lifecycle.isShowingWindow)
        _ = lifecycle.pictureInPictureWillStart()
        XCTAssertTrue(lifecycle.isShowingWindow)
        lifecycle.pictureInPictureDidStart()
        XCTAssertTrue(lifecycle.isShowingWindow)
        // Cleared as the stop begins so the restore lands on the real layer.
        lifecycle.pictureInPictureWillStop()
        XCTAssertFalse(lifecycle.isShowingWindow)
        XCTAssertTrue(lifecycle.isEngaged)
        _ = lifecycle.pictureInPictureDidEnd()
        XCTAssertFalse(lifecycle.isEngaged)
    }

    func testRepeatedWindowsInOneBackgroundStintLingerOnlyWhileNothingShows() {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        XCTAssertEqual(lifecycle.sceneDidBackground(deviceLocked: false), .linger)
        for _ in 0..<3 {
            XCTAssertTrue(lifecycle.pictureInPictureWillStart())
            lifecycle.pictureInPictureDidStart()
            lifecycle.pictureInPictureWillStop()
            XCTAssertTrue(lifecycle.pictureInPictureDidEnd())
        }
        XCTAssertFalse(lifecycle.sceneDidActivate())
    }

    // MARK: - Local audio outside Picture in Picture

    func testSuspendingStopsPlaybackAndBlocksEveryWayBackToPlaying() {
        var audio = ReceiverLocalAudioSuspension()
        XCTAssertEqual(audio.setSuspended(true, hasAudioFormat: true), .stopPlayback)
        XCTAssertFalse(audio.admitsPackets)
        // A config frame arriving while suspended must not start the chain
        // or activate the session.
        XCTAssertFalse(audio.mayStartPlayback)
        // Interruption-ended / route-change recovery must not reactivate it.
        XCTAssertFalse(audio.reactivatesSession(afterDisruption: true))
    }

    func testResumingRebuildsPlaybackOnlyWhenAFormatIsKnown() {
        var audio = ReceiverLocalAudioSuspension()
        _ = audio.setSuspended(true, hasAudioFormat: true)
        XCTAssertEqual(audio.setSuspended(false, hasAudioFormat: true), .resumePlayback(rebuildChain: true))
        XCTAssertTrue(audio.admitsPackets)
        XCTAssertTrue(audio.mayStartPlayback)
        XCTAssertTrue(audio.reactivatesSession(afterDisruption: true))

        _ = audio.setSuspended(true, hasAudioFormat: false)
        // Audio off (no format): the next config frame starts playback as usual.
        XCTAssertEqual(audio.setSuspended(false, hasAudioFormat: false), .resumePlayback(rebuildChain: false))
    }

    func testRepeatedRequestsAreNoOps() {
        var audio = ReceiverLocalAudioSuspension()
        XCTAssertEqual(audio.setSuspended(false, hasAudioFormat: true), .none)
        _ = audio.setSuspended(true, hasAudioFormat: true)
        XCTAssertEqual(audio.setSuspended(true, hasAudioFormat: true), .none)
    }

    func testDisruptionRecoveryStillHonorsTheSystemWhenNotSuspended() {
        let audio = ReceiverLocalAudioSuspension()
        XCTAssertFalse(audio.reactivatesSession(afterDisruption: false))
        XCTAssertTrue(audio.reactivatesSession(afterDisruption: true))
    }

    // MARK: - Audio session interruptions (a call, Siri, an alarm)

    func testAnInterruptionStopsPlaybackAndDropsPackets() {
        var audio = ReceiverLocalAudioSuspension()
        XCTAssertEqual(audio.interruptionBegan(), .stopPlayback)
        XCTAssertFalse(audio.admitsPackets, "packets must not each try to restart playback")
        XCTAssertFalse(audio.mayStartPlayback)
        XCTAssertFalse(audio.reactivatesSession(afterDisruption: true), "a route change mid-call doesn't resume")
        XCTAssertEqual(audio.interruptionBegan(), .none)
    }

    func testClearingTheInterruptionResumesPlayback() {
        var audio = ReceiverLocalAudioSuspension()
        _ = audio.interruptionBegan()
        XCTAssertEqual(audio.interruptionCleared(hasAudioFormat: true), .resumePlayback(rebuildChain: true))
        XCTAssertTrue(audio.admitsPackets)
        XCTAssertEqual(audio.interruptionCleared(hasAudioFormat: true), .none)

        _ = audio.interruptionBegan()
        XCTAssertEqual(audio.interruptionCleared(hasAudioFormat: false), .resumePlayback(rebuildChain: false))
    }

    func testAnInterruptionAndABackgroundLingerBothHaveToEndBeforePlaying() {
        var audio = ReceiverLocalAudioSuspension()
        _ = audio.interruptionBegan()
        XCTAssertEqual(audio.setSuspended(true, hasAudioFormat: true), .none, "already stopped")
        XCTAssertEqual(audio.interruptionCleared(hasAudioFormat: true), .none, "still lingering in the background")
        XCTAssertFalse(audio.admitsPackets)
        XCTAssertEqual(audio.setSuspended(false, hasAudioFormat: true), .resumePlayback(rebuildChain: true))

        _ = audio.setSuspended(true, hasAudioFormat: true)
        XCTAssertEqual(audio.interruptionBegan(), .none, "already stopped")
        XCTAssertEqual(audio.setSuspended(false, hasAudioFormat: true), .none, "still interrupted")
        XCTAssertFalse(audio.admitsPackets)
        XCTAssertEqual(audio.interruptionCleared(hasAudioFormat: true), .resumePlayback(rebuildChain: true))
        XCTAssertTrue(audio.admitsPackets)
    }

    /// Drives the lifecycle and the audio suspension together exactly as
    /// `ReceiverModel` does: linger suspends, resume/foreground unsuspends.
    private struct BackgroundAudioHarness {
        var lifecycle = ReceiverPictureInPictureLifecycle()
        var audio = ReceiverLocalAudioSuspension()

        mutating func background() {
            if lifecycle.sceneDidBackground(deviceLocked: false) == .linger {
                _ = audio.setSuspended(true, hasAudioFormat: true)
            }
        }
        mutating func foreground() {
            _ = lifecycle.sceneDidActivate()
            _ = audio.setSuspended(false, hasAudioFormat: true)
        }
        mutating func pictureInPictureStarts() {
            if lifecycle.pictureInPictureWillStart() {
                _ = audio.setSuspended(false, hasAudioFormat: true)
            }
            lifecycle.pictureInPictureDidStart()
        }
        mutating func pictureInPictureFailsToStart() {
            if lifecycle.pictureInPictureDidEnd() {
                _ = audio.setSuspended(true, hasAudioFormat: true)
            }
        }
        mutating func pictureInPictureCloses() {
            lifecycle.pictureInPictureWillStop()
            if lifecycle.pictureInPictureDidEnd() {
                _ = audio.setSuspended(true, hasAudioFormat: true)
            }
        }
    }

    func testAppSwitchWithoutPictureInPictureSilencesLocalAudio() {
        var harness = BackgroundAudioHarness()
        harness.background()
        XCTAssertFalse(harness.audio.admitsPackets)
        harness.foreground()
        XCTAssertTrue(harness.audio.admitsPackets)
    }

    func testAudioKeepsPlayingWhileAPictureInPictureWindowShows() {
        var harness = BackgroundAudioHarness()
        harness.pictureInPictureStarts()
        harness.background()
        XCTAssertTrue(harness.audio.admitsPackets)
    }

    func testLateAutomaticStartUndoesTheAudioSuspension() {
        var harness = BackgroundAudioHarness()
        harness.background()
        XCTAssertFalse(harness.audio.admitsPackets)
        harness.pictureInPictureStarts()
        XCTAssertTrue(harness.audio.admitsPackets)
    }

    func testClosingTheWindowInTheBackgroundSilencesAudioAgain() {
        var harness = BackgroundAudioHarness()
        harness.pictureInPictureStarts()
        harness.background()
        harness.pictureInPictureCloses()
        XCTAssertFalse(harness.audio.admitsPackets)
        harness.foreground()
        XCTAssertTrue(harness.audio.admitsPackets)
    }

    func testFailedStartLeavesAudioSilencedInTheBackground() {
        var harness = BackgroundAudioHarness()
        harness.background()
        harness.pictureInPictureFailsToStart()
        XCTAssertFalse(harness.audio.admitsPackets)
    }
}
