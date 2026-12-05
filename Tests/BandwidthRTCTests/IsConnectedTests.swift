import XCTest
@testable import BandwidthRTC

/// `isConnected` follows the session: true while it is established, false while a lost
/// connection is being recovered, and false from the moment `disconnect()` is called.
final class IsConnectedTests: XCTestCase {

    /// disconnect() reads the final call stats before it tears the session down. With that read
    /// held, `isConnected` is already false: it does not wait for the teardown.
    func testIsConnectedIsFalseFromTheMomentDisconnectIsCalled() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        XCTAssertTrue(h.sut.isConnected)
        // The final read of disconnect() never completes and gives up after this timeout
        h.sut.callStatsReadTimeout = 5
        h.pcm.getCallStatsCompletes = false
        let readsBefore = h.pcm.getCallStatsCallCount
        let sut = h.sut
        let returned = LockedBox(false)
        Task {
            await sut.disconnect()
            returned.value = true
        }

        await waitFor("disconnect() reading the final call stats") { h.pcm.getCallStatsCallCount > readsBefore }
        XCTAssertFalse(returned.value, "disconnect() is still in its final read")
        XCTAssertFalse(sut.isConnected, "false from the moment disconnect() is called")

        await waitFor("disconnect() returned", timeout: 20) { returned.value }
        XCTAssertFalse(sut.isConnected)
    }

    /// A connect() made while disconnect() is still tearing the session down (held in its final
    /// call-stats read) is refused with `alreadyConnected`, as it always was.
    func testConnectWhileDisconnectIsStillTearingDownIsRefusedWithAlreadyConnected() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.sut.callStatsReadTimeout = 5
        h.pcm.getCallStatsCompletes = false
        let readsBefore = h.pcm.getCallStatsCallCount
        let sut = h.sut
        let returned = LockedBox(false)
        Task {
            await sut.disconnect()
            returned.value = true
        }
        await waitFor("disconnect() reading the final call stats") { h.pcm.getCallStatsCallCount > readsBefore }
        XCTAssertFalse(returned.value)

        do {
            try await sut.connect(authParams: h.authParams)
            XCTFail("connect() went through while disconnect() was tearing the session down")
        } catch {
            XCTAssertEqual(error as? BandwidthRTCError, .alreadyConnected)
        }
        await waitFor("disconnect() returned", timeout: 20) { returned.value }
    }

    /// Once disconnect() has returned, connect() starts a new session.
    func testConnectAfterDisconnectHasReturnedStartsANewSession() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        await h.sut.disconnect()
        XCTAssertFalse(h.sut.isConnected)

        // A new session on the same instance (the teardown dropped the injected mocks)
        h.sut.signaling = h.sig
        h.sut.peerConnectionManager = h.pcm
        try await h.connect()
        XCTAssertTrue(h.sut.isConnected)
    }

    /// disconnect() during a recovery returns at once and leaves the leave owed to the attempts
    /// that go on; a connect() then starts a new session, as before (see also
    /// RecoveryLeaveAfterDisconnectTests, connect() while the leave is owed).
    func testConnectAfterDisconnectDuringARecoveryStartsANewSession() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.sig.holdRecoverSession = true
        h.loseConnection()
        await waitFor("attempt 1 waiting for its recoverSession reply") { h.sig.isRecoverSessionPending }

        await h.sut.disconnect()
        XCTAssertFalse(h.sut.isConnected)
        h.sig.holdRecoverSession = false
        h.sut.webSocketFactory = { _ in
            return (MockWebSocket(), nil)
        }
        try await h.connect()

        XCTAssertTrue(h.sut.isConnected)
        XCTAssertFalse(h.sig.isRecoverSessionPending, "the waiting attempt was abandoned")
    }

    /// disconnect() while connect() is still setting the session up, with connect() resuming
    /// only after disconnect() has returned: connect() fails with `notConnected` and the session
    /// is left down (`isConnected` false). The setup's last reply has arrived, but connect() has
    /// not acted on it yet when the teardown runs. That moment is held here by letting
    /// disconnect() tear down a different signaling client than the one connect() is waiting on.
    func testConnectStillInSetupWhenDisconnectReturnsFailsAndLeavesTheSessionDown() async throws {
        let h = RecoveryHarness()
        h.sig.readyAfterSetup = nil
        // The setup answer carries both initial offers, so connect() answers them and the hold
        // on answerSdp keeps it at the end of its setup
        h.sig.setMediaPreferencesResult = SetMediaPreferencesResult(
            endpointId: "mock-endpoint",
            deviceId: "mock-device",
            publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "setup-publish-offer"),
            subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: "setup-subscribe-offer")
        )
        h.sig.holdAnswerSdp = true
        let sut = h.sut
        let authParams = h.authParams
        let outcome = LockedBox<Result<Void, Error>?>(nil)
        Task {
            do {
                try await sut.connect(authParams: authParams)
                outcome.value = .success(())
            } catch {
                outcome.value = .failure(error)
            }
        }
        await waitFor("connect() waiting for an answerSdp reply") { h.sig.isAnswerSdpPending }

        sut.signaling = MockSignalingClient()
        await sut.disconnect()
        h.sig.holdAnswerSdp = false
        h.sig.releaseAnswerSdp()

        await waitFor("connect() settled", timeout: 5) { outcome.value != nil }
        guard case .failure(let error)? = outcome.value else {
            XCTFail("connect() did not fail after disconnect(): \(String(describing: outcome.value))")
            return
        }
        XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        XCTAssertFalse(sut.isConnected, "the session is left down")
        XCTAssertEqual(sut.lifecycle.currentState, .idle)
    }

    /// While a lost connection is recovered `isConnected` is false, also once the peers are
    /// rebuilt and the published streams are being offered again; it is true again when the
    /// recovery has completed.
    func testIsConnectedIsFalseUntilTheRecoveryHasCompleted() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        _ = try await h.sut.publish(audio: true)
        let reached = LockedBox(false)
        let release = LockedBox(false)
        h.sig.offerSdpScript = {
            reached.value = true
            while !release.value {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        h.sig.holdRecoverSession = true

        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        XCTAssertFalse(h.sut.isConnected, "recovering")

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("republish in flight") { reached.value }
        XCTAssertFalse(h.sut.isConnected, "republishing")

        release.value = true
        await waitFor("recovery completed") { h.sut.isConnected }
    }
}
