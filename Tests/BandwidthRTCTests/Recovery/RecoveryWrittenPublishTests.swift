import XCTest
@testable import BandwidthRTC

/// A `publish()` whose offer was written and whose answer was lost with the connection (R-135):
/// it is kept, presented in `recoverSession` and republished by the recovery, and `publish()`
/// completes with that stream once the recovery has completed. The lost answer is modelled as the
/// signaling client fails a request waiting for its reply when its socket closes:
/// `webSocketDisconnected`, after the loss has been reported.
final class RecoveryWrittenPublishTests: XCTestCase {

    /// The first offerSdp (the publish's) is written and waits for its reply until `release`;
    /// it then fails as a request whose socket closed. `republishScript` runs for every later
    /// offerSdp (the recovery's republish).
    private func holdTheFirstOffer(
        _ h: RecoveryHarness,
        republishScript: (@Sendable () async throws -> Void)? = nil
    ) -> LockedBox<Bool> {
        let release = LockedBox(false)
        let first = LockedBox(true)
        h.sig.offerSdpScript = {
            if first.value {
                first.value = false
                while !release.value {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                throw BandwidthRTCError.webSocketDisconnected
            }
            try await republishScript?()
        }
        return release
    }

    private func startPublish(_ h: RecoveryHarness) -> LockedBox<Result<RtcStream, Error>?> {
        let outcome = LockedBox<Result<RtcStream, Error>?>(nil)
        let sut = h.sut
        Task {
            do {
                outcome.value = .success(try await sut.publish(audio: true))
            } catch {
                outcome.value = .failure(error)
            }
        }
        return outcome
    }

    /// Connected; publish() has written its offer and waits for the answer; the connection is
    /// lost and that request fails with it. recoverSession is held.
    private func publishWrittenAtTheLoss(
        republishScript: (@Sendable () async throws -> Void)? = nil
    ) async throws -> (RecoveryHarness, LockedBox<Result<RtcStream, Error>?>) {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        try await h.connect()
        let release = holdTheFirstOffer(h, republishScript: republishScript)
        h.sig.holdRecoverSession = true
        let outcome = startPublish(h)
        await waitFor("publish()'s offer written") { h.sig.offerSdpCallCount == 1 }

        h.loseConnection()
        release.value = true
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        return (h, outcome)
    }

    /// (a) At the loss publish() does not fail: it stays pending while the recovery runs.
    func test_R135a_atTheLossPublishDoesNotFailItStaysPendingWhileTheRecoveryRuns() async throws {
        let (h, outcome) = try await publishWrittenAtTheLoss()

        let settled = await eventually(timeout: 0.3) { outcome.value != nil }
        XCTAssertFalse(settled, "publish() settled at the loss: \(String(describing: outcome.value))")

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("publish() settled") { outcome.value != nil }
    }

    /// (b) Its stream is kept, presented in recoverSession and republished once by the recovery,
    /// with no second stream.
    func test_R135b_itsStreamIsKeptPresentedInRecoverSessionAndRepublishedOnce() async throws {
        let (h, outcome) = try await publishWrittenAtTheLoss()
        let kept = h.pcm.publishedStreamIds()
        XCTAssertEqual(kept.count, 1, "the stream is kept")
        XCTAssertEqual(h.sig.recoverSessionCalls.first?.publishStreamIds, kept, "presented in recoverSession")

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("publish() settled") { outcome.value != nil }
        XCTAssertEqual(h.sig.offerSdpCallCount, 2, "the lost offer, then one republish offer")
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, 1, "no second stream")
        XCTAssertEqual(h.pcm.publishedStreamIds(), kept)
    }

    /// (c) Once the recovery has republished it, publish() completes with that same stream; no
    /// unavailable notice; onReconnecting and onReconnected as today.
    func test_R135c_onceTheRecoveryHasRepublishedItPublishCompletesWithThatSameStream() async throws {
        let (h, outcome) = try await publishWrittenAtTheLoss()
        let kept = h.pcm.publishedStreamIds()

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("publish() settled") { outcome.value != nil }
        guard case .success(let stream)? = outcome.value else {
            XCTFail("publish() failed: \(String(describing: outcome.value))")
            return
        }
        XCTAssertEqual([stream.streamId], kept, "the same stream")
        XCTAssertEqual(h.events.unavailable, [], "no unavailable notice")
        await waitFor("onReconnected") { h.reconnectedCount == 1 }
        XCTAssertEqual(h.reconnectingCount, 1)
        XCTAssertEqual(h.events.errors, [])
    }

    /// (d) If the recovery ends for good, publish() fails with the terminal error (the one
    /// onDisconnected gets) and the media the SDK captured for it is released.
    func test_R135d_ifTheRecoveryEndsForGoodPublishFailsAndItsMediaIsReleased() async throws {
        let (h, outcome) = try await publishWrittenAtTheLoss()
        h.gatewayCannotRecover()
        h.sig.holdRecoverSession = false
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.cannotRecoverResult()))

        let ended = await h.advanceUntilTheSessionEnds()
        XCTAssertTrue(ended)
        await waitFor("publish() settled") { outcome.value != nil }
        guard case .failure(let error)? = outcome.value else {
            XCTFail("publish() returned for a session that ended")
            return
        }
        XCTAssertEqual((error as? BandwidthRTCError)?.terminal, true, "the terminal error, not \(error)")
        XCTAssertEqual(error as? BandwidthRTCError, h.events.errors.first)
        XCTAssertTrue(h.pcm.cleanupCalled || h.pcm.publishedStreamIds().isEmpty, "its media is released")
    }

    /// (e) disconnect() while it is pending: publish() fails with notConnected and its media is
    /// released.
    func test_R135e_disconnectWhileItIsPendingPublishFailsWithNotConnectedAndItsMediaIsReleased() async throws {
        let (h, outcome) = try await publishWrittenAtTheLoss()
        let unsettled = await eventually(timeout: 0.3) { outcome.value != nil }
        XCTAssertFalse(unsettled, "pending before disconnect()")

        await h.sut.disconnect()
        await waitFor("publish() settled") { outcome.value != nil }
        guard case .failure(let error)? = outcome.value else {
            XCTFail("publish() returned after disconnect()")
            return
        }
        XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        XCTAssertTrue(h.pcm.cleanupCalled || h.pcm.publishedStreamIds().isEmpty, "its media is released")
    }

    /// (f) A second loss during the recovery: publish() stays pending across it and completes
    /// once, when the recovery completes.
    func test_R135f_aSecondLossDuringTheRecoveryPublishStaysPendingAndCompletesOnce() async throws {
        let (h, outcome) = try await publishWrittenAtTheLoss()
        let kept = h.pcm.publishedStreamIds()

        // The first attempt's connection is lost too; the next attempt follows the pause
        h.loseConnection()
        h.sig.releaseRecoverSession(with: .failure(BandwidthRTCError.webSocketDisconnected))
        await waitFor("pausing after attempt 1") { h.hasSleeperDue(within: 1) }
        XCTAssertNil(outcome.value, "still pending across the second loss")
        h.sig.holdRecoverSession = false
        h.clock.advance(by: 1)

        await waitFor("publish() settled") { outcome.value != nil }
        guard case .success(let stream)? = outcome.value else {
            XCTFail("publish() failed: \(String(describing: outcome.value))")
            return
        }
        XCTAssertEqual([stream.streamId], kept)
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, 1, "no second stream")
        await waitFor("onReconnected") { h.reconnectedCount == 1 }
    }

    /// (g) Nothing else is kept: a hang-up waiting for its reply at the same loss fails and is
    /// never sent again.
    func test_R135g_nothingElseIsKeptAHangupWaitingForItsReplyFailsAndIsNeverSentAgain() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        let release = LockedBox(false)
        h.sig.hangupScript = {
            while !release.value {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            throw BandwidthRTCError.webSocketDisconnected
        }
        let outcome = LockedBox<Result<Void, Error>?>(nil)
        let sut = h.sut
        Task {
            do {
                _ = try await sut.hangupConnection(endpoint: "call-1", type: .callId)
                outcome.value = .success(())
            } catch {
                outcome.value = .failure(error)
            }
        }
        await waitFor("hang-up written") { h.sig.hangupCalls.count == 1 }

        h.loseConnection()
        release.value = true
        await waitFor("hang-up settled") { outcome.value != nil }
        if case .success? = outcome.value {
            XCTFail("the hang-up succeeded with its reply lost")
        }
        await waitFor("session back") { h.state == .connected && h.reconnectedCount == 1 }
        XCTAssertEqual(h.sig.hangupCalls.count, 1, "never sent again")
    }

    /// (h) The recovery completes but the republish of that stream fails: publish() fails once
    /// with that error, and the stream is taken back.
    func test_R135h_theRepublishFailsPublishFailsOnceAndTheStreamIsTakenBack() async throws {
        let (h, outcome) = try await publishWrittenAtTheLoss(republishScript: {
            throw BandwidthRTCError.signalingError("republish refused")
        })

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("publish() settled") { outcome.value != nil }
        guard case .failure(let error)? = outcome.value else {
            XCTFail("publish() returned though its republish failed")
            return
        }
        guard case .publishFailed? = error as? BandwidthRTCError else {
            XCTFail("publish() failed with \(error), not the republish's publishFailed")
            return
        }
        XCTAssertEqual(h.pcm.publishedStreamIds(), [], "the stream is taken back")
    }

    /// A reserved close (4401) while connected, with no recovery, cuts a publish() whose offer is
    /// written and waiting: publish() fails with the same terminal error onDisconnected gets, as
    /// when the session ends during a recovery (R-135 (d), R-139 (c)).
    func test_R135d_R139c_reservedCloseOutsideARecoveryFailsTheWrittenPublishWithTheTerminalError() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        try await h.connect()
        let release = holdTheFirstOffer(h)
        let outcome = startPublish(h)
        await waitFor("publish()'s offer written") { h.sig.offerSdpCallCount == 1 }

        h.loseConnection(closeCode: 4401)
        release.value = true
        await waitFor("the terminal error") { h.events.errors.count == 1 }
        await waitFor("publish() settled") { outcome.value != nil }

        guard case .failure(let error)? = outcome.value else {
            XCTFail("publish() returned for a session that ended")
            return
        }
        XCTAssertEqual(h.events.errors, [.nonRetryableClose(4401)])
        XCTAssertEqual(error as? BandwidthRTCError, .nonRetryableClose(4401), "the terminal error onDisconnected got, not \(error)")
        XCTAssertEqual(h.sig.recoverSessionCalls.count, 0, "no recovery")
        XCTAssertTrue(h.pcm.cleanupCalled || h.pcm.publishedStreamIds().isEmpty, "its media is released")
    }

    /// After a recovery whose republish failed, a later publish() whose offer is written and
    /// waiting when disconnect() is called fails with `notConnected` (R-138 (d)), not with the
    /// earlier recovery's republish error.
    func test_R138d_R135h_afterAFailedRepublishALaterPublishCutByDisconnectFailsWithNotConnected() async throws {
        let (h, first) = try await publishWrittenAtTheLoss(republishScript: {
            throw BandwidthRTCError.signalingError("republish refused")
        })
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("the first publish() settled") { first.value != nil }
        await waitFor("session back") { h.state == .connected }

        let release = LockedBox(false)
        h.sig.offerSdpScript = {
            while !release.value {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            throw BandwidthRTCError.webSocketDisconnected
        }
        let offersBefore = h.sig.offerSdpCallCount
        let outcome = startPublish(h)
        await waitFor("the later publish()'s offer written") { h.sig.offerSdpCallCount == offersBefore + 1 }

        await h.sut.disconnect()
        release.value = true
        await waitFor("the later publish() settled") { outcome.value != nil }

        guard case .failure(let error)? = outcome.value else {
            XCTFail("publish() returned a stream after disconnect()")
            return
        }
        XCTAssertEqual(error as? BandwidthRTCError, .notConnected, "not the earlier recovery's republish error: \(error)")
    }
}
