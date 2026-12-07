import XCTest
import WebRTC
@testable import BandwidthRTC

/// A connection lost while the application's `connect()` is still running (scenario R-14), and the
/// application's `onReady` across a recovery (scenarios R-113 and R-108).
///
/// - Before the setup reply (the answer to `setMediaPreferences`) has reached the SDK, a close
///   makes `connect()` throw: no recovery and no callback.
/// - Once the setup reply has reached the SDK, a close the application did not ask for starts a
///   recovery like any other loss, and `connect()` settles with that recovery's outcome: it
///   returns when the recovery completes, and throws when it fails.
/// - `onReady` fires once per session, at the first `ready` the server sends for it, whichever
///   connection it arrives on; a later one is dropped.
final class RecoveryConnectWindowTests: XCTestCase {

    private let pause = RecoveryHarness.defaultAttemptInterval

    private let firstReady = Data("{\"endpointId\":\"ep-first\",\"deviceId\":\"dev-first\"}".utf8)
    private let recoveryReady = Data("{\"endpointId\":\"ep-recovery\",\"deviceId\":\"dev-recovery\"}".utf8)

    /// The server's setup reply with an offer for each peer, so connect() has answers to send.
    private static let setupWithOffers = SetMediaPreferencesResult(
        endpointId: "mock-endpoint",
        deviceId: "mock-device",
        publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "setup-publish-offer"),
        subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: "setup-subscribe-offer")
    )

    // MARK: - Helpers

    /// Records the metadata of every `onReady`, and counts it in the harness's events.
    private func recordReadyMetadata(_ h: RecoveryHarness) -> LockedBox<[ReadyMetadata]> {
        let received = LockedBox<[ReadyMetadata]>([])
        let events = h.events
        h.sut.onReady = { metadata in
            received.value.append(metadata)
            events.ready()
        }
        return received
    }

    /// Starts the application's `connect()` on its own task. The returned box holds its outcome
    /// once it has settled.
    private func startConnect(_ h: RecoveryHarness) -> LockedBox<Result<Void, Error>?> {
        let outcome = LockedBox<Result<Void, Error>?>(nil)
        Task {
            do {
                try await h.connect()
                outcome.value = .success(())
            } catch {
                outcome.value = .failure(error)
            }
        }
        return outcome
    }

    /// The setup has been answered, and `connect()` is answering its offers: its first `answerSdp`
    /// waits for a reply. Then the socket closes without the application asking, with `closeCode`
    /// (nil: no close frame). A closed socket fails every request still waiting for a reply; the
    /// held answer is failed that way here, after the close has been reported.
    private func closeDuringTheSetupAnswers(_ h: RecoveryHarness, closeCode: Int? = nil) async -> LockedBox<Result<Void, Error>?> {
        h.sig.setMediaPreferencesResult = Self.setupWithOffers
        h.sig.holdAnswerSdp = true
        let outcome = startConnect(h)
        await waitFor("connect() waiting for the reply to its first answer") { h.sig.isAnswerSdpPending }
        // The answers of the recovery that follows are not held
        h.sig.holdAnswerSdp = false
        h.loseConnection(closeCode: closeCode)
        h.sig.releaseAnswerSdp(throwing: BandwidthRTCError.webSocketDisconnected)
        return outcome
    }

    // MARK: - R-14 (b): a close after the setup reply starts a recovery

    /// `connect()` does not throw: a recovery starts (`onReconnecting`), and `connect()` returns
    /// when it completes. Nothing was sent to leave the session, and the setup is not made again.
    /// `connect()` stops answering its offers before the recovery's first attempt: no answer of
    /// its own goes out after the loss.
    func test_R14b_closeDuringTheSetupAnswersStartsARecoveryAndConnectReturnsWhenItCompletes() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()

        let outcome = await closeDuringTheSetupAnswers(h)
        await waitFor("connect() settled") { outcome.value != nil }

        switch outcome.value {
        case .success?:
            break
        case .failure(let error)?:
            XCTFail("connect() threw \(error); it should settle with the recovery's outcome")
        case nil:
            XCTFail("connect() never settled")
        }
        await waitFor("onReconnected") { h.reconnectedCount == 1 }
        XCTAssertEqual(h.reconnectingCount, 1)
        XCTAssertEqual(h.connectAttempts, [nil, 1], "one recovery connect")
        XCTAssertEqual(h.sig.recoverSessionCalls, [RecoverSessionParams(attempt: 1, publishStreamIds: [], subscribeStreams: [])])
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 1, "the setup is not made again")
        XCTAssertEqual(h.leavesSent, 0, "nothing sent to leave the session")
        XCTAssertEqual(h.events.errors, [])
        XCTAssertTrue(h.sut.isConnected)
        XCTAssertEqual(h.state, .connected)
        // connect() stopped at the failed publish answer: its subscribe answer never went out, and
        // the recovery's first connect came after connect() had stopped
        let timeline = h.events.timeline
        let recoveryConnect = timeline.firstIndex(of: "sig:connect(1)") ?? -1
        let answersBeforeTheRecovery = timeline.prefix(max(recoveryConnect, 0)).filter { $0.hasPrefix("sig:answerSdp") }
        XCTAssertEqual(answersBeforeTheRecovery, ["sig:answerSdp(publish)"])
    }

    /// The same, and the recovery fails: `connect()` throws once the session has ended, and the
    /// application gets the terminal error, as for any recovery that fails (scenario R-71).
    func test_R14b_closeDuringTheSetupAnswersThenTheRecoveryFailsConnectThrows() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        h.connectPolicy.set { attempt in
            return attempt == nil ? nil : refusedConnect
        }

        let outcome = await closeDuringTheSetupAnswers(h)
        await waitFor("a recovery attempt") { h.recoveryConnects.count >= 1 }
        XCTAssertNil(outcome.value, "connect() waits for the recovery's outcome")
        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended)
        await waitFor("connect() settled") { outcome.value != nil }

        switch outcome.value {
        case .success?:
            XCTFail("connect() returned for a session that ended")
        case .failure(let error)?:
            // The terminal error, the one onDisconnected gets (R-71)
            XCTAssertEqual((error as? BandwidthRTCError)?.terminal, true, "the terminal error, not \(error)")
            XCTAssertEqual(error as? BandwidthRTCError, h.events.errors.first)
        case nil:
            XCTFail("connect() never settled")
        }
        XCTAssertEqual(h.reconnectingCount, 1)
        XCTAssertEqual(h.reconnectedCount, 0)
        XCTAssertEqual(h.events.errors.count, 1, "the terminal error")
        XCTAssertEqual(h.events.errors.first?.terminal, true)
        XCTAssertEqual(h.connectsWithoutRecoverAfterTheFirst, 0)
        XCTAssertFalse(h.sut.isConnected)
    }

    // MARK: - R-14 (b) with R-05 / R-06: a reserved close after the setup reply ends the session

    /// A close with a code reserved for "do not come back" (scenarios R-05, R-06), after the setup
    /// reply and while connect() is answering its offers: the session ends, as it does for an
    /// established session. connect() throws; the terminal error is reported once; there is no
    /// recovery and nothing follows.
    private func assertReservedCloseDuringTheSetupAnswersEndsTheSession(
        closeCode: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()

        let outcome = await closeDuringTheSetupAnswers(h, closeCode: closeCode)
        await waitFor("connect() settled", file: file, line: line) { outcome.value != nil }
        await waitFor("the terminal error", file: file, line: line) { h.events.errors.count == 1 }

        assertConnectThrew(outcome, expected: .nonRetryableClose(closeCode), file: file, line: line)
        XCTAssertEqual(h.events.errors, [.nonRetryableClose(closeCode)], "the terminal error, once", file: file, line: line)
        XCTAssertEqual(h.events.errors.first?.terminal, true, file: file, line: line)
        XCTAssertEqual(h.connectAttempts, [nil], "no recovery connect", file: file, line: line)
        XCTAssertEqual(h.reconnectingCount, 0, "no recovery", file: file, line: line)
        XCTAssertEqual(h.state, .idle, file: file, line: line)
        XCTAssertFalse(h.sut.isConnected, file: file, line: line)
        h.assertNothingFollowsTheEnd(file: file, line: line)
    }

    func test_R14b_R05_closeCode4401DuringTheSetupAnswersEndsTheSessionAndConnectThrows() async {
        await assertReservedCloseDuringTheSetupAnswersEndsTheSession(closeCode: 4401)
    }

    func test_R14b_R06_closeCode4409DuringTheSetupAnswersEndsTheSessionAndConnectThrows() async {
        await assertReservedCloseDuringTheSetupAnswersEndsTheSession(closeCode: 4409)
    }

    /// The reserved close is reported as connect()'s last answer goes out, and that answer still
    /// completes: connect() has not finished, so it throws, and the session ends as above. It
    /// never returns with a closed connection.
    func test_R14b_R05_closeCode4401AsTheLastSetupAnswerGoesOutEndsTheSessionAndConnectThrows() async {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        h.sig.setMediaPreferencesResult = Self.setupWithOffers
        let sig = h.sig
        let record = sig.onCall
        let closed = LockedBox(false)
        sig.onCall = { [weak sig] call in
            record?(call)
            guard call == "answerSdp(subscribe)", !closed.value else {
                return
            }
            closed.value = true
            sig?.triggerEvent("close", data: closeData(closeCode: 4401))
        }

        let outcome = startConnect(h)
        await waitFor("connect() settled") { outcome.value != nil }
        await waitFor("the terminal error") { h.events.errors.count == 1 }

        XCTAssertTrue(closed.value, "the close came with the last answer")
        assertConnectThrew(outcome, expected: .nonRetryableClose(4401))
        XCTAssertEqual(h.events.errors, [.nonRetryableClose(4401)])
        XCTAssertEqual(h.connectAttempts, [nil], "no recovery connect")
        XCTAssertEqual(h.reconnectingCount, 0)
        XCTAssertEqual(h.state, .idle)
        XCTAssertFalse(h.sut.isConnected)
    }

    /// connect() settled by throwing `expected`, the terminal error onDisconnected gets.
    private func assertConnectThrew(
        _ outcome: LockedBox<Result<Void, Error>?>,
        expected: BandwidthRTCError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch outcome.value {
        case .success?:
            XCTFail("connect() returned for a session that ended", file: file, line: line)
        case .failure(let error)?:
            XCTAssertEqual(error as? BandwidthRTCError, expected, "connect() throws the terminal error onDisconnected got, not \(error)", file: file, line: line)
        case nil:
            XCTFail("connect() never settled", file: file, line: line)
        }
    }

    // MARK: - R-14 (a): a close before the setup reply fails connect()

    /// The socket closes before the setup reply has reached the SDK: `connect()` throws, and
    /// nothing else follows but the one report of the failed connect() (R-139 (g)). No recovery
    /// connect, no `onReconnecting`, no `onReady`.
    func test_R14a_closeBeforeTheSetupReplyFailsConnectWithNoRecoveryAndOneReport() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        // The socket closes while setMediaPreferences waits for its reply, which therefore fails
        h.sig.shouldThrowOnSetMediaPreferences = BandwidthRTCError.webSocketDisconnected
        let sig = h.sig
        let record = sig.onCall
        sig.onCall = { [weak sig] call in
            record?(call)
            if call == "setMediaPreferences" {
                sig?.triggerEvent("close", data: closeData())
            }
        }

        let outcome = startConnect(h)
        await waitFor("connect() settled") { outcome.value != nil }
        h.clock.advance(by: 1000)
        await waitFor("the failed connect() reported") { !h.events.errors.isEmpty }
        let more = await eventually(timeout: 0.3) { h.connectAttempts.count > 1 || h.appCallbacks(since: 0) != ["error"] }

        switch outcome.value {
        case .success?:
            XCTFail("connect() returned although its socket closed before the setup reply")
        case .failure(let error)?:
            XCTAssertEqual(error as? BandwidthRTCError, .webSocketDisconnected)
        case nil:
            XCTFail("connect() never settled")
        }
        XCTAssertFalse(more, "nothing follows")
        XCTAssertEqual(h.connectAttempts, [nil], "no recovery connect")
        XCTAssertEqual(h.appCallbacks(since: 0), ["error"], "the one report of the failed connect(), nothing else")
        XCTAssertEqual(h.events.errors.first?.code, .connectFailed)
        XCTAssertEqual(h.state, .idle)
        XCTAssertFalse(h.sut.isConnected)
    }

    // MARK: - R-113 (b) and R-108: onReady across a recovery

    /// The setup has finished and the session's `ready` has not arrived yet when the connection
    /// is lost. The server sends `ready` on the recovery's connection: that one reaches the
    /// application, once, with what it carries. A later one does not.
    func test_R113b_readyOnTheRecoveryConnectionIsTheSessionsOneOnReadyWhenNoneCameBefore() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        let received = recordReadyMetadata(h)
        h.sig.readyAfterSetup = nil
        let sut = h.sut
        let authParams = h.authParams
        let connect = Task {
            try await sut.connect(authParams: authParams)
        }
        await waitFor("the setup finished") { sut.isConnected }
        XCTAssertEqual(h.events.readyCount, 0)
        h.sig.holdRecoverSession = true

        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        h.sig.triggerEvent("ready", data: recoveryReady)
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back") { h.state == .connected && h.reconnectedCount == 1 }
        await waitFor("onReady") { h.events.readyCount == 1 }

        h.sig.triggerEvent("ready", data: firstReady)
        let again = await eventually(timeout: 0.3) { h.events.readyCount > 1 }
        XCTAssertFalse(again, "once per session")
        XCTAssertEqual(received.value.map { $0.endpointId }, ["ep-recovery"], "what the recovery connection's ready carries")
        XCTAssertEqual(h.events.errors, [])
        try await connect.value
    }

    /// The connection is lost inside `connect()`, after the setup reply and before the session's
    /// `ready`. `connect()` settles with the recovery's outcome, and the `ready` the server sends
    /// on the recovery's connection is the session's one `onReady`.
    func test_R113b_R14b_lossInsideConnectBeforeReadyGetsOnReadyOnceFromTheRecoveryConnection() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        let received = recordReadyMetadata(h)
        h.sig.readyAfterSetup = nil
        h.sig.holdRecoverSession = true

        let outcome = await closeDuringTheSetupAnswers(h)
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        XCTAssertNil(outcome.value, "connect() waits for the recovery")
        XCTAssertEqual(h.events.readyCount, 0)
        h.sig.triggerEvent("ready", data: recoveryReady)
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("connect() settled") { outcome.value != nil }
        await waitFor("session back") { h.state == .connected && h.reconnectedCount == 1 }
        await waitFor("onReady") { h.events.readyCount == 1 }

        if case .failure(let error)? = outcome.value {
            XCTFail("connect() threw \(error); it should settle with the recovery's outcome")
        }
        h.sig.triggerEvent("ready", data: firstReady)
        let again = await eventually(timeout: 0.3) { h.events.readyCount > 1 }
        XCTAssertFalse(again, "once per session")
        XCTAssertEqual(received.value.map { $0.endpointId }, ["ep-recovery"])
        XCTAssertEqual(h.events.errors, [])
    }

    /// The session had its `onReady`; a recovery's connection then brings another `ready`: no
    /// second `onReady`.
    func test_R108_readyOnTheRecoveryConnectionAfterTheSessionsOnReadyIsDropped() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        let received = recordReadyMetadata(h)
        h.sig.readyAfterSetup = firstReady
        try await h.connect()
        h.sig.triggerEvent("ready", data: firstReady)
        await waitFor("the session's onReady") { h.events.readyCount == 1 }
        h.sig.holdRecoverSession = true

        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        h.sig.triggerEvent("ready", data: recoveryReady)
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back") { h.state == .connected && h.reconnectedCount == 1 }
        let again = await eventually(timeout: 0.3) { h.events.readyCount > 1 }

        XCTAssertFalse(again, "no second onReady")
        XCTAssertEqual(received.value.map { $0.endpointId }, ["ep-first"])
    }
}
