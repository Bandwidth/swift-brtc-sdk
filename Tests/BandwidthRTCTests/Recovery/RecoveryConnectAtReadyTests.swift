import XCTest
@testable import BandwidthRTC

/// `connect()` and the session's first `ready` (R-136): `connect()` completes once the setup has
/// finished and the first `ready` has arrived, or with the recovery of a loss before that `ready`.
/// The gateway's `ready` is triggered by each test (`readyAfterSetup = nil`).
final class RecoveryConnectAtReadyTests: XCTestCase {

    private let gatewayReady = Data("{\"endpointId\":\"ep-ready\",\"deviceId\":\"dev-ready\"}".utf8)

    /// A harness whose gateway sends no `ready` by itself, and connect() started on it.
    private func connectWaitingForReady() async -> (RecoveryHarness, LockedBox<Result<Void, Error>?>) {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        h.sig.readyAfterSetup = nil
        let outcome = LockedBox<Result<Void, Error>?>(nil)
        let sut = h.sut
        let authParams = h.authParams
        Task {
            do {
                try await sut.connect(authParams: authParams)
                outcome.value = .success(())
            } catch {
                outcome.value = .failure(error)
            }
        }
        await waitFor("connect()'s setup finished") { sut.isConnected || outcome.value != nil }
        return (h, outcome)
    }

    /// (a) No loss: the setup has finished, and `connect()` has not returned; it returns when the
    /// gateway's first `ready` arrives, and `onReady` has fired once by then.
    func test_R136a_connectCompletesAtTheFirstReadyNotAtTheSetupAnswer() async throws {
        let (h, outcome) = await connectWaitingForReady()

        let returnedEarly = await eventually(timeout: 0.3) { outcome.value != nil }
        XCTAssertFalse(returnedEarly, "connect() returned before the session's ready")
        XCTAssertEqual(h.events.readyCount, 0)

        h.sig.triggerEvent("ready", data: gatewayReady)
        await waitFor("connect() returned") { outcome.value != nil }
        if case .failure(let error)? = outcome.value {
            XCTFail("connect() threw \(error)")
        }
        XCTAssertEqual(h.events.readyCount, 1, "onReady once")
        XCTAssertTrue(h.sut.isConnected)
    }

    /// (b) A loss after the setup reply and before `ready`: recovered inside `connect()`. The app
    /// gets `onReconnecting` and `onReconnected`; `connect()` returns once the recovery has
    /// completed, though no `ready` came; nothing goes to the error callback.
    func test_R136b_lossBeforeTheFirstReadyIsRecoveredInsideConnect() async throws {
        let (h, outcome) = await connectWaitingForReady()
        h.sig.holdRecoverSession = true

        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        XCTAssertNil(outcome.value, "connect() waits for the recovery")
        // onReconnecting is delivered on the main queue, not by the time recoverSession is sent
        await waitFor("onReconnecting") { h.reconnectingCount == 1 }

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("connect() returned") { outcome.value != nil }
        if case .failure(let error)? = outcome.value {
            XCTFail("connect() threw \(error); it settles with the recovery")
        }
        await waitFor("onReconnected") { h.reconnectedCount == 1 }
        XCTAssertEqual(h.events.readyCount, 0, "no ready came")
        XCTAssertEqual(h.events.errors, [])
        XCTAssertTrue(h.sut.isConnected)
    }

    /// (c) That recovery ends for good: `connect()` throws, and the terminal error is reported
    /// once.
    func test_R136c_recoveryOfALossBeforeTheFirstReadyEndsAndConnectThrows() async throws {
        let (h, outcome) = await connectWaitingForReady()
        h.gatewayCannotRecover()

        h.loseConnection()
        // Every attempt is refused; the clock is stepped to the end of the recovery window
        let ended = await h.advanceUntilTheSessionEnds()
        XCTAssertTrue(ended, "the session ended")
        await waitFor("connect() settled") { outcome.value != nil }

        guard case .failure(let error)? = outcome.value else {
            XCTFail("connect() returned for a session that ended")
            return
        }
        XCTAssertEqual(h.events.errors.first?.terminal, true)
        XCTAssertEqual(error as? BandwidthRTCError, h.events.errors.first, "the terminal error")
        XCTAssertFalse(h.sut.isConnected)
    }

    /// (d) A loss before the setup reply: `connect()` throws, with no recovery; the failed
    /// connect() is reported once (R-139 (g)).
    func test_R136d_lossBeforeTheSetupReplyFailsConnectAsBefore() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        h.sig.readyAfterSetup = nil
        h.sig.shouldThrowOnSetMediaPreferences = BandwidthRTCError.webSocketDisconnected

        do {
            try await h.connect()
            XCTFail("connect() returned with no setup")
        } catch {
            XCTAssertEqual(error as? BandwidthRTCError, .webSocketDisconnected)
        }
        XCTAssertEqual(h.connectAttempts, [nil], "no recovery connect")
        XCTAssertEqual(h.reconnectingCount, 0)
        await waitFor("the failed connect() reported") { !h.events.errors.isEmpty }
        XCTAssertEqual(h.events.errors.count, 1)
        XCTAssertEqual(h.events.errors.first?.code, .connectFailed)
    }

    /// (e) An action made once the setup has finished, while `connect()` still waits for `ready`,
    /// is sent at once.
    func test_R136e_actionWhileConnectWaitsForReadyIsSent() async throws {
        let (h, outcome) = await connectWaitingForReady()

        let published = try await h.sut.publish(audio: true)
        XCTAssertEqual(h.sig.offerSdpCallCount, 1, "sent while connect() waits")
        XCTAssertEqual(h.pcm.publishedStreamIds(), [published.streamId])
        XCTAssertNil(outcome.value, "connect() still waits for ready")

        h.sig.triggerEvent("ready", data: gatewayReady)
        await waitFor("connect() returned") { outcome.value != nil }
    }

    /// (g) `disconnect()` while `connect()` waits for `ready`: `connect()` throws `notConnected`.
    func test_R136g_disconnectWhileConnectWaitsForReadyThrowsNotConnected() async throws {
        let (h, outcome) = await connectWaitingForReady()

        await h.sut.disconnect()
        await waitFor("connect() settled") { outcome.value != nil }

        guard case .failure(let error)? = outcome.value else {
            XCTFail("connect() returned after disconnect()")
            return
        }
        XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
    }
}
