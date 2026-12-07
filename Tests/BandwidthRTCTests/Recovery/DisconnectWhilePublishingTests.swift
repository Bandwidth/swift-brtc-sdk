import XCTest
@testable import BandwidthRTC

/// R-138: a `publish()` in progress when the application calls `disconnect()`, with no lost
/// connection. One that meets the media `disconnect()` released, before its offer is written
/// (a, b, c) or after its answer has arrived (e), fails with `publishFailed` and a message saying
/// so; one whose offer is written and waiting for its answer (d) stays `notConnected`; a kept
/// publish during a recovery (f) stays `notConnected` (R-135 (e)). A `publish()` interrupted
/// by a lost connection is unchanged (`notConnected`, the signal to publish again once the session
/// is back: RecoveryNothingQueuedTests), and so is a `publish()` kept across a loss
/// (RecoveryWrittenPublishTests).
///
/// What holds in every case (nothing of the stream is kept, no callback follows, and after
/// disconnect() a new session's connect() and publish() go through) is checked once, in case (a).
final class DisconnectWhilePublishingTests: XCTestCase {

    private let expected = BandwidthRTCError.publishFailed("disconnect() was called while publishing")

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

    private func assertCutByDisconnect(
        _ outcome: LockedBox<Result<RtcStream, Error>?>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch outcome.value {
        case .failure(let error)?:
            XCTAssertEqual(error as? BandwidthRTCError, expected, "the error says disconnect() was called", file: file, line: line)
            XCTAssertEqual((error as? BandwidthRTCError)?.errorDescription, "Publish failed: disconnect() was called while publishing", file: file, line: line)
        case .success?:
            XCTFail("publish() returned a stream after disconnect()", file: file, line: line)
        case nil:
            XCTFail("publish() never settled", file: file, line: line)
        }
    }

    /// (a) Waiting for the publishing peer to connect when disconnect() is called. After it, a new
    /// session's connect() and publish() go through, and nothing of the failed publish is kept.
    func test_R138a_publishWaitingForThePublishingPeerWhenDisconnectIsCalledFailsWithPublishFailed() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.pcm.holdPublishIce = true
        let outcome = startPublish(h)
        await waitFor("publish() waiting for the publishing peer") { h.pcm.isPublishIcePending }

        await h.sut.disconnect()
        h.pcm.holdPublishIce = false
        h.pcm.releasePublishIce()
        await waitFor("publish() settled") { outcome.value != nil }

        assertCutByDisconnect(outcome)
        XCTAssertEqual(h.sig.offerSdpCallCount, 0)
        XCTAssertEqual(h.events.errors, [], "nothing to the error callback")

        // A new session on the same instance (the teardown dropped the injected mocks)
        h.sut.signaling = h.sig
        h.sut.peerConnectionManager = h.pcm
        try await h.connect()
        let published = try await h.sut.publish(audio: true)
        XCTAssertEqual(h.sig.offerSdpCallCount, 1)
        XCTAssertEqual(h.pcm.publishedStreamIds(), [published.streamId], "only the new session's stream")
    }

    /// (b) At the SDK's own connection check before its media step: the publish waits for the
    /// publish lock (held by another publish creating its offer) when disconnect() is called.
    func test_R138b_publishAtItsConnectionCheckWhenDisconnectIsCalledFailsWithPublishFailed() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.pcm.holdCreatePublishOffer = true
        let first = startPublish(h)
        await waitFor("the first publish() creating its offer") { h.pcm.isCreatePublishOfferPending }
        let second = startPublish(h)
        await waitFor("the second publish() past its wait for the publishing peer") { h.pcm.waitForPublishIceConnectedCallCount == 2 }

        await h.sut.disconnect()
        h.sig.shouldThrowOnOfferSdp = BandwidthRTCError.notConnected
        h.pcm.releaseCreatePublishOffer()
        await waitFor("both settled") { first.value != nil && second.value != nil }

        assertCutByDisconnect(first)
        assertCutByDisconnect(second)
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, 1, "the second publish took no media step")
    }

    /// (c) In a media step before its offer is written (creating its offer) when disconnect() is
    /// called.
    func test_R138c_publishCreatingItsOfferWhenDisconnectIsCalledFailsWithPublishFailed() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.pcm.holdCreatePublishOffer = true
        let outcome = startPublish(h)
        await waitFor("publish() creating its offer") { h.pcm.isCreatePublishOfferPending }

        await h.sut.disconnect()
        // What the signaling client does with a request once disconnect() has closed it
        h.sig.shouldThrowOnOfferSdp = BandwidthRTCError.notConnected
        h.pcm.releaseCreatePublishOffer()
        await waitFor("publish() settled") { outcome.value != nil }

        assertCutByDisconnect(outcome)
        XCTAssertTrue(h.pcm.cleanupCalled || h.pcm.publishedStreamIds().isEmpty, "its local capture is stopped")
    }

    /// (d) Its offer written and waiting for the answer when disconnect() is called: the signaling
    /// client fails the waiting request as its socket closes. Unchanged: `notConnected`, as for a
    /// publish whose offer went out and whose answer did not come.
    func test_R138d_publishWaitingForTheAnswerWhenDisconnectIsCalledStillFailsWithNotConnected() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let release = LockedBox(false)
        h.sig.offerSdpScript = {
            while !release.value {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            throw BandwidthRTCError.webSocketDisconnected
        }
        let outcome = startPublish(h)
        await waitFor("publish()'s offer written") { h.sig.offerSdpCallCount == 1 }

        await h.sut.disconnect()
        release.value = true
        await waitFor("publish() settled") { outcome.value != nil }

        guard case .failure(let error)? = outcome.value else {
            XCTFail("publish() returned a stream after disconnect()")
            return
        }
        XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        XCTAssertTrue(h.pcm.cleanupCalled || h.pcm.publishedStreamIds().isEmpty, "its local capture is stopped")
        XCTAssertEqual(h.sig.recoverSessionCalls.count, 0, "no recovery")
    }

    /// (e) The answer came, and the peers were released by disconnect() before it was applied: the
    /// publishing peer is gone.
    func test_R138e_publishApplyingTheAnswerAfterDisconnectReleasedThePeersFailsWithPublishFailed() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let release = LockedBox(false)
        h.sig.offerSdpScript = {
            while !release.value {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        let outcome = startPublish(h)
        await waitFor("publish()'s offer written") { h.sig.offerSdpCallCount == 1 }

        await h.sut.disconnect()
        // What the publishing peer manager reports once disconnect() has released the peers
        h.pcm.shouldThrowOnApplyPublishAnswer = BandwidthRTCError.publishFailed("Publishing peer connection not available")
        release.value = true
        await waitFor("publish() settled") { outcome.value != nil }

        assertCutByDisconnect(outcome)
    }

    /// (f) A publish kept across a loss (R-135), still waiting for the recovery when disconnect()
    /// is called: unchanged, `notConnected`.
    func test_R138f_keptPublishDuringARecoveryWhenDisconnectIsCalledStillFailsWithNotConnected() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let release = LockedBox(false)
        let first = LockedBox(true)
        h.sig.offerSdpScript = {
            guard first.value else {
                return
            }
            first.value = false
            while !release.value {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            throw BandwidthRTCError.webSocketDisconnected
        }
        h.sig.holdRecoverSession = true
        let outcome = startPublish(h)
        await waitFor("publish()'s offer written") { h.sig.offerSdpCallCount == 1 }
        h.loseConnection()
        release.value = true
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        XCTAssertNil(outcome.value, "kept across the loss")

        await h.sut.disconnect()
        await waitFor("publish() settled") { outcome.value != nil }

        guard case .failure(let error)? = outcome.value else {
            XCTFail("publish() returned a stream after disconnect()")
            return
        }
        XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
    }
}
