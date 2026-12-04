import XCTest
@testable import BandwidthRTC

/// A `publish()` that meets the media the application's own `disconnect()` released (before its
/// offer is written, or after its answer has arrived) fails with `publishFailed` and a message
/// saying so. One whose offer is written and waiting for its answer stays `notConnected`. A
/// `publish()` interrupted
/// by a lost connection is unchanged (`notConnected`, the signal to publish again once the session
/// is back: RecoveryNothingQueuedTests), and so is a `publish()` kept across a loss
/// (RecoveryWrittenPublishTests).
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

    /// Waiting for the publishing peer to connect when disconnect() is called.
    func test_publishWaitingForThePublishingPeerWhenDisconnectIsCalledFailsWithPublishFailed() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.pcm.holdPublishIce = true
        let outcome = startPublish(h)
        await waitFor("publish() waiting for the publishing peer") { h.pcm.isPublishIcePending }

        await h.sut.disconnect()
        h.pcm.releasePublishIce()
        await waitFor("publish() settled") { outcome.value != nil }

        assertCutByDisconnect(outcome)
        XCTAssertEqual(h.sig.offerSdpCallCount, 0)
    }

    /// Creating its offer when disconnect() is called.
    func test_publishCreatingItsOfferWhenDisconnectIsCalledFailsWithPublishFailed() async throws {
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
        XCTAssertEqual(h.sig.offerSdpCallCount, 0, "no offer written after disconnect()")
        XCTAssertTrue(h.pcm.cleanupCalled || h.pcm.publishedStreamIds().isEmpty, "its local capture is stopped")
    }

    /// Its offer written and waiting for the answer when disconnect() is called: the signaling
    /// client fails the waiting request as its socket closes. Unchanged: `notConnected`, as for a
    /// publish whose offer went out and whose answer did not come.
    func test_publishWaitingForTheAnswerWhenDisconnectIsCalledStillFailsWithNotConnected() async throws {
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

    /// The answer came, and the peers were released by disconnect() before it was applied: the
    /// publishing peer is gone.
    func test_publishApplyingTheAnswerAfterDisconnectReleasedThePeersFailsWithPublishFailed() async throws {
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
}
