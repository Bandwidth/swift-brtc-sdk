import XCTest
import WebRTC
@testable import BandwidthRTC

/// Nothing is queued and nothing is remembered during a recovery (catalogue row R-117). A hang-up,
/// accept, decline, outbound request or publish made at any point of a recovery fails at once with
/// `.notConnected` and is never sent, also not after the recovery, whatever its outcome; DTMF is
/// dropped at once and logged. The recovery runs from the loss until it is complete (both new peers
/// connected): an action made from `onStreamRecovered`, or after it, is sent at once.
///
/// No stream is published before the loss in these tests, so the recovery itself sends no publish
/// offer: any `offerSdp` or new local capture would come from the publish made during it.
final class RecoveryNothingQueuedTests: XCTestCase {

    /// Connected, in one call, with no stream published.
    private func inACall(options: RtcOptions? = nil, configure: (RecoveryHarness) -> Void = { _ in }) async throws -> RecoveryHarness {
        let h = RecoveryHarness()
        configure(h)
        try await h.connect(options: options)
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        return h
    }

    private func restoreTheCall(_ h: RecoveryHarness) {
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
    }

    // MARK: - (a) in a pause between attempts

    /// Attempt 1 is refused; the actions are made in the pause after it. Attempt 2 recovers the
    /// call, and none of the actions is sent on its socket.
    func test_R117a_actionsInAPauseBetweenAttemptsFailAtOnceAndAreNeverSent() async throws {
        let h = try await inACall()
        restoreTheCall(h)
        h.connectPolicy.set { attempt in
            return attempt == 1 ? refusedConnect : nil
        }
        let log = RecoveryLogCapture()
        h.loseConnection()
        // Attempt 1 failed before its socket opened, so the only sleeper is the pause after it
        await h.clock.waitForSleepers(1)
        XCTAssertEqual(h.state, .recovering)
        XCTAssertEqual(h.sig.recoverSessionCalls.count, 0)

        await h.assertEveryActionFailsAtOnce(log: log)

        let back = await h.advanceUntil { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertTrue(back, "recovered with the call")
        XCTAssertEqual(h.connectAttempts, [nil, 1, 2])
        await h.assertNoActionWasSent(offersBefore: 0)
        XCTAssertEqual(h.events.errors, [])
    }

    // MARK: - (b) while an attempt's socket opens

    /// The actions are made while attempt 1's socket is opening. The attempt then recovers the
    /// session with no surviving stream (R-105), and none of the actions is sent.
    func test_R117b_actionsWhileAnAttemptsSocketOpensFailAtOnceAndAreNeverSent() async throws {
        let h = try await inACall { h in
            h.sig.holdConnect = { attempt in
                return attempt == 1
            }
        }
        let log = RecoveryLogCapture()
        h.loseConnection()
        await waitFor("attempt 1's socket opening") { h.sig.isConnectPending }

        await h.assertEveryActionFailsAtOnce(log: log)

        h.sig.releaseConnect()
        await waitFor("recovered with no surviving stream") { h.state == .connected && h.events.unavailable == ["call-1"] }
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        await h.assertNoActionWasSent(offersBefore: 0)
        XCTAssertEqual(h.events.errors, [])
    }

    // MARK: - (c) while waiting for the recoverSession reply

    /// The actions are made while attempt 1 waits for its `recoverSession` reply. Every attempt is
    /// then refused until the window ends (END), and none of the actions is sent.
    func test_R117c_actionsWhileWaitingForTheRecoverSessionReplyFailAtOnceAndAreNeverSent() async throws {
        let h = try await inACall { h in
            h.sig.holdRecoverSession = true
        }
        let log = RecoveryLogCapture()
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }

        await h.assertEveryActionFailsAtOnce(log: log)

        h.sig.holdRecoverSession = false
        h.gatewayCannotRecover()
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.cannotRecoverResult()))
        let ended = await h.advanceUntilTheSessionEnds(step: RecoveryHarness.defaultAttemptInterval)
        XCTAssertTrue(ended)
        h.assertEndedForGood(heldStreams: ["call-1"])
        await h.assertNoActionWasSent(offersBefore: 0)
    }

    // MARK: - (d) after recovered: true, while the peers are rebuilt

    /// `recoverSession` answered `recovered: true`; the actions are made while the new peers are
    /// still connecting. The recovery is not complete, so they fail at once; the rebuild then
    /// completes and none of them is sent.
    func test_R117d_actionsDuringTheRebuildAfterRecoveredFailAtOnceAndAreNeverSent() async throws {
        let h = try await inACall()
        restoreTheCall(h)
        h.pcm.holdSubscribeIce = true
        let log = RecoveryLogCapture()
        h.loseConnection()
        await waitFor("the new peers connecting") { h.pcm.isSubscribeIcePending }
        XCTAssertEqual(h.sig.recoverSessionCalls.count, 1)
        XCTAssertEqual(h.state, .recovering)
        XCTAssertFalse(h.sut.isConnected)

        await h.assertEveryActionFailsAtOnce(log: log)

        h.pcm.holdSubscribeIce = false
        h.pcm.releaseSubscribeIce()
        await waitFor("recovered with the call") { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        await h.assertNoActionWasSent(offersBefore: 0)
        XCTAssertEqual(h.events.errors, [])
    }

    /// (d) The new peers have connected and the stream published before the loss is being offered
    /// again (R-77). The recovery has not completed until that republish is done, so every action
    /// fails at once, and none is sent, also not after the recovery. The republish itself, the
    /// SDK's own, goes through. (This test publishes before the loss, unlike the others here.)
    func test_R117d_R77_actionsDuringTheRepublishFailAtOnceAndAreNeverSent() async throws {
        let h = try await inACall()
        restoreTheCall(h)
        try await h.publish()
        let offersBefore = h.sig.offerSdpCallCount
        let reached = LockedBox(false)
        let release = LockedBox(false)
        h.sig.offerSdpScript = {
            reached.value = true
            while !release.value {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        let log = RecoveryLogCapture()

        h.loseConnection()
        await waitFor("the republish in flight") { reached.value }
        XCTAssertEqual(h.state, .connected, "the peers are rebuilt")
        XCTAssertFalse(h.sut.isConnected, "the recovery has not completed")

        await h.assertEveryActionFailsAtOnce(log: log)

        release.value = true
        await waitFor("recovered with the call") { h.events.recovered.count == 1 && h.sut.isConnected }
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        // The republish is the one publish offer after the loss; the publish made during it
        // started no local capture
        await h.assertNoActionWasSent(localTracksBefore: 1, offersBefore: offersBefore + 1)
        XCTAssertEqual(h.events.errors, [])
    }

    /// As (d), but the rebuild fails: a failed attempt. The next attempt recovers the call, and
    /// none of the actions made during the failed rebuild is sent on its socket.
    func test_R117d_actionsDuringARebuildThatFailsAreNeverSentOnTheNextAttempt() async throws {
        let h = try await inACall()
        restoreTheCall(h)
        h.pcm.holdSubscribeIce = true
        let log = RecoveryLogCapture()
        h.loseConnection()
        await waitFor("the new peers connecting") { h.pcm.isSubscribeIcePending }

        await h.assertEveryActionFailsAtOnce(log: log)

        h.pcm.holdSubscribeIce = false
        h.pcm.releaseSubscribeIce(throwing: BandwidthRTCError.connectionFailed("ice failed"))
        let back = await h.advanceUntil { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertTrue(back, "attempt 2 recovered the call")
        XCTAssertEqual(h.connectAttempts, [nil, 1, 2])
        await h.assertNoActionWasSent(offersBefore: 0)
        XCTAssertEqual(h.events.errors, [])
    }

    // MARK: - (e) from onStreamRecovered, and after it

    /// The session is back before `onStreamRecovered` fires: an action made from inside it is
    /// sent at once and completes with the gateway's answer, and so is one made after it.
    func test_R117e_actionsFromStreamRecoveredAndAfterItAreSentAtOnce() async throws {
        let h = try await inACall(options: RtcOptions(autoAccept: false)) { h in
            h.sig.holdRecoverSession = true
        }
        restoreTheCall(h)
        h.sig.hangupResult = HangupResult(result: "bye")
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }

        let seen = LockedBox<(recovering: Bool, connected: Bool)?>(nil)
        let fromHandler = LockedBox<Task<HangupResult, Error>?>(nil)
        let sut = h.sut
        let events = h.events
        h.sut.onStreamRecovered = { event in
            events.streamRecovered(event)
            seen.value = (recovering: sut.lifecycle.isRecovering, connected: sut.isConnected)
            fromHandler.value = Task {
                try await sut.hangupConnection(endpoint: "+15551230000", type: .phoneNumber)
            }
            sut.sendDtmf("5")
        }
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("onStreamRecovered") { fromHandler.value != nil }

        let state = try XCTUnwrap(seen.value)
        XCTAssertFalse(state.recovering, "the recovery is complete before onStreamRecovered fires")
        XCTAssertTrue(state.connected)
        let handlerTask = try XCTUnwrap(fromHandler.value)
        let result = try await handlerTask.value
        XCTAssertEqual(result.result, "bye")
        XCTAssertEqual(h.sig.hangupCalls.count, 1)
        XCTAssertEqual(h.pcm.sendDtmfCallCount, 1, "the tone is played at once")
        XCTAssertEqual(h.pcm.sendDtmfArg, "5")

        // After it, every action goes out at once
        try await h.sut.acceptStream()
        try await h.sut.declineStream()
        let outbound = try await h.sut.requestOutboundConnection(id: "+15551230000", type: .phoneNumber)
        let published = try await h.sut.publish(audio: true)
        XCTAssertEqual(h.sig.acceptStreamCallCount, 1)
        XCTAssertEqual(h.sig.declineStreamCallCount, 1)
        XCTAssertEqual(outbound.accepted, true)
        XCTAssertEqual(h.sig.requestOutboundCalls.count, 1)
        XCTAssertEqual(h.pcm.publishedStreamIds(), [published.streamId])
        XCTAssertEqual(h.sig.offerSdpCallCount, 1)
    }

    // MARK: - (f) an action in flight across the loss

    /// connect() has returned (before the session's first `ready`), and the application's
    /// publish() has passed its check and is waiting for the publish peer when the connection is
    /// lost. The recovery connects again and sends recoverSession. When the publish then goes on,
    /// it stops before any step on a peer: publish() fails with `.notConnected`, no track is
    /// added and no offer is made, and nothing but the recovery's own requests goes out until
    /// the recovery has completed (R-117 f, R-14 b).
    func test_R117f_R14b_publishInFlightAcrossTheLossIsNeverSentOnTheRecoveryConnection() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        XCTAssertEqual(h.events.readyCount, 0, "connect() returned before the session's ready")
        let tracksAddedBefore = h.pcm.addLocalTracksCallCount
        let offersMadeBefore = h.pcm.createPublishOfferCallCount
        h.pcm.holdPublishIce = true
        let outcome = LockedBox<Result<RtcStream, Error>?>(nil)
        let sut = h.sut
        Task {
            do {
                outcome.value = .success(try await sut.publish(audio: true))
            } catch {
                outcome.value = .failure(error)
            }
        }
        await waitFor("publish() waiting for the publish peer") { h.pcm.isPublishIcePending }
        // The recovery's own rebuild must not wait on this hold
        h.pcm.holdPublishIce = false
        h.sig.holdRecoverSession = true

        h.loseConnection()
        await waitFor("recoverSession sent on the recovery connection") { h.sig.isRecoverSessionPending }
        h.pcm.releasePublishIce()
        await waitFor("publish() settled") { outcome.value != nil }

        switch outcome.value {
        case .failure(let error as BandwidthRTCError)?:
            XCTAssertEqual(error, .notConnected, "the not-connected error, never a decoding error")
        case .failure(let error)?:
            XCTFail("publish() failed with \(error); expected notConnected")
        case .success?:
            XCTFail("publish() succeeded: its offer was sent on the recovery connection")
        case nil:
            XCTFail("publish() never settled")
        }
        XCTAssertEqual(h.sig.offerSdpCallCount, 0, "no offerSdp written on the recovery connection")
        XCTAssertEqual(h.sig.refusedApplicationRequests, [], "it stops before its offer is made")
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, tracksAddedBefore, "no track added to any peer")
        XCTAssertEqual(h.pcm.createPublishOfferCallCount, offersMadeBefore, "no offer made")
        XCTAssertEqual(h.pcm.publishedStreamIds(), [], "no local capture left")

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back") { h.state == .connected }
        XCTAssertEqual(h.sig.offerSdpCallCount, 0, "nothing published, nothing offered again")
        XCTAssertEqual(h.events.errors, [])

        // Once the recovery has completed, a publish goes out at once
        let published = try await h.sut.publish(audio: true)
        XCTAssertEqual(h.sig.offerSdpCallCount, 1)
        XCTAssertEqual(h.pcm.publishedStreamIds(), [published.streamId])
    }

    /// publish() is still waiting for the publish peer when the whole recovery has completed, so
    /// the peer it was waiting for is the rebuilt one. It started on the connection that was
    /// lost: it stops before any step on a peer and fails with `.notConnected`, with no track
    /// added to the rebuilt peer and no offer made. The next publish() goes out at once and is the
    /// only one published (R-117 f).
    func test_R117f_publishWaitingThroughTheWholeRecoveryIsNeverSent() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let tracksAddedBefore = h.pcm.addLocalTracksCallCount
        let offersMadeBefore = h.pcm.createPublishOfferCallCount
        h.pcm.holdPublishIce = true
        let outcome = LockedBox<Result<RtcStream, Error>?>(nil)
        let sut = h.sut
        Task {
            do {
                outcome.value = .success(try await sut.publish(audio: true))
            } catch {
                outcome.value = .failure(error)
            }
        }
        await waitFor("publish() waiting for the publish peer") { h.pcm.isPublishIcePending }
        h.pcm.holdPublishIce = false

        h.loseConnection()
        await waitFor("session back") { h.state == .connected }
        h.pcm.releasePublishIce()
        await waitFor("publish() settled") { outcome.value != nil }

        if case .success? = outcome.value {
            XCTFail("publish() succeeded: an offer from before the loss was sent after the recovery")
        }
        if case .failure(let error)? = outcome.value {
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
        XCTAssertEqual(h.sig.offerSdpCallCount, 0, "never sent, also not after the recovery")
        XCTAssertEqual(h.sig.refusedApplicationRequests, [], "it stops before its offer is made")
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, tracksAddedBefore, "no track added to the rebuilt peer")
        XCTAssertEqual(h.pcm.createPublishOfferCallCount, offersMadeBefore, "no offer made")
        XCTAssertEqual(h.pcm.removeLocalTracksCallCount, 0, "nothing to take back")
        XCTAssertEqual(h.pcm.publishedStreamIds(), [], "no local capture left")

        // The application's retry goes out at once and is the only stream published
        let published = try await h.sut.publish(audio: true)
        XCTAssertEqual(h.sig.offerSdpCallCount, 1)
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, tracksAddedBefore + 1)
        XCTAssertEqual(h.pcm.publishedStreamIds(), [published.streamId])
    }

    /// unpublish() is still waiting for the publish peer when the whole recovery has completed:
    /// it stops before its offer is made, and the stream ends locally, as for an unpublish made
    /// while not connected (R-117 f).
    func test_R117f_unpublishWaitingThroughTheWholeRecoveryEndsLocallyAndIsNeverSent() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let published = try await h.sut.publish(audio: true)
        XCTAssertEqual(h.sig.offerSdpCallCount, 1)
        let offersMadeBefore = h.pcm.createPublishOfferCallCount
        h.pcm.holdPublishIce = true
        let outcome = LockedBox<Result<Void, Error>?>(nil)
        let sut = h.sut
        Task {
            do {
                try await sut.unpublish(stream: published)
                outcome.value = .success(())
            } catch {
                outcome.value = .failure(error)
            }
        }
        await waitFor("unpublish() waiting for the publish peer") { h.pcm.isPublishIcePending }
        h.pcm.holdPublishIce = false

        h.loseConnection()
        await waitFor("session back") { h.state == .connected }
        h.pcm.releasePublishIce()
        await waitFor("unpublish() settled") { outcome.value != nil }

        if case .failure(let error)? = outcome.value {
            XCTFail("unpublish() threw \(error); it ends locally")
        }
        XCTAssertEqual(h.sig.offerSdpCallCount, 1, "the unpublish offer is never sent")
        XCTAssertEqual(h.sig.refusedApplicationRequests, [], "it stops before its offer is made")
        XCTAssertEqual(h.pcm.createPublishOfferCallCount, offersMadeBefore, "no offer made on the rebuilt peer")
        XCTAssertEqual(h.pcm.publishedStreamIds(), [], "the stream is no longer published")
    }

    /// hangupConnection() has passed the connected check's first step when the connection is
    /// lost, and goes on only once the whole recovery has completed (held in the mock where the
    /// action reads the connection it starts on). It is never sent and fails with `.notConnected`
    /// (R-117 f).
    func test_R117f_hangupWaitingThroughTheWholeRecoveryIsNeverSent() async throws {
        let h = try await inACall()
        restoreTheCall(h)
        let held = LockedBox(false)
        let release = LockedBox(false)
        h.sig.currentConnectionNumberScript = {
            guard !held.value else {
                return
            }
            held.value = true
            while !release.value {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        let outcome = LockedBox<Result<HangupResult, Error>?>(nil)
        let sut = h.sut
        Task {
            do {
                outcome.value = .success(try await sut.hangupConnection(endpoint: "+15551230000", type: .phoneNumber))
            } catch {
                outcome.value = .failure(error)
            }
        }
        await waitFor("hangupConnection() reading its connection") { held.value }

        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }
        release.value = true
        await waitFor("hangupConnection() settled") { outcome.value != nil }

        if case .success? = outcome.value {
            XCTFail("hangupConnection() succeeded: a request from before the loss was sent after the recovery")
        }
        if case .failure(let error)? = outcome.value {
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
        XCTAssertEqual(h.sig.hangupCalls.count, 0, "never sent")
    }
}
