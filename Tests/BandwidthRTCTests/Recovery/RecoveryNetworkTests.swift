import XCTest
import WebRTC
@testable import BandwidthRTC

/// Network and platform scenarios (catalogue section 6). OS network reports come from the fake
/// monitor; an app suspended in the background is modelled by moving the manual clock in one jump,
/// which is what wall-clock timers see on resume.
final class RecoveryNetworkTests: XCTestCase {

    private func inACall() async throws -> (RecoveryHarness, RtcStream) {
        let h = RecoveryHarness()
        try await h.connect()
        try await h.publish()
        let original = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        return (h, original)
    }

    private func recoveryConnectTimes(_ h: RecoveryHarness) -> [TimeInterval] {
        return h.events.connects.filter { $0.attempt != nil }.map { $0.at }
    }

    func test_R80_wifiToCellularHandoverInACallRecoversOnTheSameFacade() async throws {
        let (h, original) = try await inACall()

        h.network.report(.lostOrChanged)
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }

        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.events.recovered.first?.stream, original)
        XCTAssertTrue(h.events.recovered.first?.stream.mediaStream === original.mediaStream)
        XCTAssertEqual(h.events.available.count, 1)
        XCTAssertEqual(h.events.unavailable, [])
    }

    func test_R81_offlineForLessThanTheWindowRecoversOnTheFirstAttemptBackOnline() async throws {
        let (h, original) = try await inACall()
        let offline = LockedBox(true)
        h.connectPolicy.set { attempt in
            return attempt != nil && offline.value ? refusedConnect : nil
        }

        h.loseConnection()
        // Attempts 1 to 3 fail while offline, one pause apart
        let threeFailed = await h.advanceUntil { h.connectAttempts.count == 4 }
        XCTAssertTrue(threeFailed)
        await h.clock.waitForSleepers(1)

        // The network comes back during the pause: the next attempt starts without waiting it out
        offline.value = false
        h.network.report(.available)
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }

        XCTAssertEqual(recoveryConnectTimes(h), [0, 1, 2, 2])
        XCTAssertEqual(h.events.recovered.map { $0.stream }, [original])
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.errors, [])
    }

    func test_R82_offlineForLongerThanTheWindowEndsTheSessionWhenTheWindowEnds() async throws {
        let (h, _) = try await inACall()
        let window = RecoveryHarness.defaultRecoveryWindow
        let pause = RecoveryHarness.defaultAttemptInterval
        // Offline: every connect fails before its socket opens
        h.connectPolicy.set { _ in
            return refusedConnect
        }

        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended)
        await waitFor("session ended") { h.state == .idle }

        // An attempt every pause while offline, and nothing reported until the window ends;
        // then the call and the session end together
        XCTAssertEqual(recoveryConnectTimes(h), RecoveryHarness.attemptTimes(window: window, pause: pause))
        XCTAssertEqual(h.appCallbacks(afterFirst: "sig:connect(1)"), ["SU:call-1", "error"])
        h.assertEndedForGood(heldStreams: ["call-1"], at: window)
        h.assertNothingFollowsTheEnd()
    }

    func test_R83_networkAvailableCutsThePauseShortWithoutExtendingTheWindow() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.connectPolicy.set { attempt in
            return attempt == 1 ? refusedConnect : nil
        }

        h.loseConnection()
        await h.clock.waitForSleepers(1)
        XCTAssertEqual(h.clock.nextDeadline, 1, "pausing until t0 + 1 s")

        h.network.report(.available)
        await waitFor("session back") { h.state == .connected && h.connectAttempts == [nil, 1, 2] }

        XCTAssertEqual(recoveryConnectTimes(h), [0, 0], "attempt 2 started without waiting for the pause")
        XCTAssertEqual(h.clock.elapsed, 0)
    }

    /// The window stays where it was: cutting pauses short only means more attempts fit in it.
    func test_R83_networkAvailableNeverExtendsTheWindow() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let window = RecoveryHarness.defaultRecoveryWindow
        let pause = RecoveryHarness.defaultAttemptInterval
        h.connectPolicy.set { attempt in
            return attempt == nil ? nil : refusedConnect
        }

        h.loseConnection()
        await h.clock.waitForSleepers(1)
        h.clock.advance(by: window - pause)
        // Attempt 2, one pause before the end of the window, failed and the recovery is pausing
        // until the window ends; the network comes back
        await waitFor("pausing after attempt 2") { h.connectAttempts.count == 3 && h.clock.nextDeadline == window }
        h.network.report(.available)
        // Attempt 3 runs at once and fails; the next pause still ends when the window ends
        await waitFor("pausing after attempt 3") {
            h.connectAttempts.count == 4 && h.clock.sleeperCount == 1 && h.clock.nextDeadline == window
        }
        XCTAssertEqual(recoveryConnectTimes(h), [0, window - pause, window - pause])
        h.clock.advance(by: pause)
        await waitFor("session ended") { h.events.errors.count == 1 || h.connectsWithoutRecoverAfterTheFirst > 0 }

        XCTAssertTrue(recoveryConnectTimes(h).allSatisfy { $0 < window })
        XCTAssertEqual(h.connectAttempts, [nil, 1, 2, 3], "no attempt after the window")
        h.assertEndedForGood(heldStreams: [], at: window)
    }

    func test_R84_backgroundWithinTheTimeoutsChangesNothingAndALossStillRecovers() async throws {
        let (h, original) = try await inACall()
        h.pcm.onHeartbeat?()
        await h.clock.waitForSleepers(1)

        // Suspended for 5 s, less than the heartbeat timeout: nothing happens on resume
        h.clock.advance(by: 5)
        XCTAssertEqual(h.state, .connected)
        XCTAssertEqual(h.connectAttempts, [nil])

        // A loss; the first attempt fails; suspended for 5 s inside the window
        h.connectPolicy.set { attempt in
            return attempt == 1 ? refusedConnect : nil
        }
        h.loseConnection()
        await waitFor("pausing after attempt 1") { h.clock.sleeperCount == 1 && h.clock.nextDeadline == 6 }
        h.clock.advance(by: 5)
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }

        XCTAssertEqual(recoveryConnectTimes(h), [5, 10])
        XCTAssertEqual(h.events.recovered.map { $0.stream }, [original])
        XCTAssertEqual(h.events.unavailable, [])
    }

    /// Suspended in the pause past the end of the window: on resume the session ends at once,
    /// with no attempt started after the window, even though the gateway would now admit one.
    func test_R85_suspendedPastTheWindowGoesStraightToTheEnd() async throws {
        let (h, _) = try await inACall()
        let window = RecoveryHarness.defaultRecoveryWindow
        h.connectPolicy.set { attempt in
            return attempt == 1 ? refusedConnect : nil
        }

        h.loseConnection()
        await h.clock.waitForSleepers(1)
        let resumedAt = window + 5
        h.clock.advance(by: resumedAt)
        await waitFor("session ended") { h.events.errors.count == 1 || h.connectsWithoutRecoverAfterTheFirst > 0 }
        await waitFor("idle") { h.state == .idle }

        XCTAssertEqual(h.connectAttempts, [nil, 1], "no connect of any kind after the window")
        h.assertEndedForGood(heldStreams: ["call-1"], at: resumedAt)
        h.assertNothingFollowsTheEnd()
    }
}
