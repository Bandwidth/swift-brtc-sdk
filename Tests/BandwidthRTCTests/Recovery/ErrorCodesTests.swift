import XCTest
@testable import BandwidthRTC

/// R-139: the four error codes (`CONNECT_FAILED`, `CONNECTION_LOST`, `CONNECTION_CLOSED`,
/// `REPUBLISH_FAILED`), when each is set, on which error, and who gets it; and a `connect()` that
/// fails, by moment.
///
/// On this SDK `connect()` throws what it has always thrown, and `onDisconnected` also gets
/// `.connectionFailed("<what failed>")` when the session could not be set up: the thrown error and
/// the reported error can be different cases.
///
/// Case (h), the retries of the setup running out, applies only to an SDK that retries the setup
/// on its own. This one does not (a failed setup fails `connect()` once), so there is no test for
/// it here.
final class ErrorCodesTests: XCTestCase {

    // MARK: - Helpers

    private func startConnect(_ h: RecoveryHarness) -> LockedBox<Result<Void, Error>?> {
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
        return outcome
    }

    /// connect() fails with `thrown`; `onDisconnected` gets one `.connectionFailed`, which reads
    /// `CONNECT_FAILED` and is terminal; nothing else is reported and no recovery starts.
    private func assertConnectFailsAndIsReportedOnce(
        _ h: RecoveryHarness,
        thrown: BandwidthRTCError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await h.connect()
            XCTFail("connect() returned", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? BandwidthRTCError, thrown, "connect() throws what it throws today", file: file, line: line)
        }
        await waitFor("reported to onDisconnected", file: file, line: line) { !h.events.errors.isEmpty }
        let more = await eventually(timeout: 0.3) { h.events.errors.count > 1 }
        XCTAssertFalse(more, "reported once", file: file, line: line)
        guard case .connectionFailed? = h.events.errors.first else {
            XCTFail("reported \(h.events.errors), not .connectionFailed", file: file, line: line)
            return
        }
        XCTAssertEqual(h.events.errors.first?.code, .connectFailed, file: file, line: line)
        XCTAssertEqual(h.events.errors.first?.terminal, true, file: file, line: line)
        XCTAssertEqual(h.connectAttempts, [nil], "no recovery", file: file, line: line)
        XCTAssertEqual(h.reconnectingCount, 0, "no onReconnecting", file: file, line: line)
        XCTAssertEqual(h.events.readyCount, 0, "no onReady", file: file, line: line)
        XCTAssertFalse(h.sut.isConnected, "not connected", file: file, line: line)
    }

    // MARK: - By code

    /// (a) `CONNECT_FAILED` is the code of `.connectionFailed`, terminal. The errors a failed
    /// connect() throws in other cases carry no code.
    func test_R139a_connectFailedIsTheCodeOfConnectionFailedAndIsTerminal() {
        XCTAssertEqual(BandwidthRTCErrorCode.connectFailed.rawValue, "CONNECT_FAILED")
        XCTAssertEqual(BandwidthRTCError.connectionFailed("x").code, .connectFailed)
        XCTAssertTrue(BandwidthRTCError.connectionFailed("x").terminal)
        for thrownOnly: BandwidthRTCError in [.invalidToken, .endpointOccupied, .rpcError(code: -32000, message: "x"), .webSocketDisconnected, .sdpNegotiationFailed("x"), .notConnected, .alreadyConnected] {
            XCTAssertNil(thrownOnly.code, "\(thrownOnly)")
        }
    }

    /// (b) `CONNECTION_LOST`, terminal: the recovery window ends without a recovery.
    func test_R139b_connectionLostWhenTheRecoveryWindowEndsWithoutARecovery() async throws {
        XCTAssertEqual(BandwidthRTCErrorCode.connectionLost.rawValue, "CONNECTION_LOST")
        let h = RecoveryHarness()
        try await h.connect()
        h.gatewayCannotRecover()

        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds()

        XCTAssertTrue(ended)
        await waitFor("reported") { !h.events.errors.isEmpty }
        XCTAssertEqual(h.events.errors.count, 1)
        XCTAssertEqual(h.events.errors.first?.code, .connectionLost)
        XCTAssertEqual(h.events.errors.first?.terminal, true)
    }

    /// (c) `CONNECTION_CLOSED`, terminal: a reserved close on an established session.
    func test_R139c_connectionClosedOnAReservedClose() async throws {
        XCTAssertEqual(BandwidthRTCErrorCode.connectionClosed.rawValue, "CONNECTION_CLOSED")
        let h = RecoveryHarness()
        try await h.connect()

        h.sig.triggerEvent("close", data: closeData(closeCode: 4401))

        await waitFor("reported") { !h.events.errors.isEmpty }
        XCTAssertEqual(h.events.errors, [.nonRetryableClose(4401)])
        XCTAssertEqual(h.events.errors.first?.code, .connectionClosed)
        XCTAssertEqual(h.events.errors.first?.terminal, true)
    }

    /// (d) `REPUBLISH_FAILED`, not terminal: the session is back and a published stream could not
    /// be offered again; `onDisconnected` gets the report once and the session stays up.
    func test_R139d_republishFailedWhenAPublishedStreamCannotBeOfferedAgain() async throws {
        XCTAssertEqual(BandwidthRTCErrorCode.republishFailed.rawValue, "REPUBLISH_FAILED")
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        try await h.connect()
        try await h.publish()
        h.sig.offerSdpScript = {
            throw BandwidthRTCError.signalingError("republish refused")
        }

        h.loseConnection()
        await waitFor("reported") { !h.events.errors.isEmpty }
        let more = await eventually(timeout: 0.3) { h.events.errors.count > 1 }
        XCTAssertFalse(more, "once")
        XCTAssertEqual(h.events.errors.first?.code, .republishFailed)
        XCTAssertEqual(h.events.errors.first?.terminal, false)
        XCTAssertTrue(h.sut.isConnected, "the session stays up")
    }

    // MARK: - A connect() that fails, by moment

    /// (e) The upgrade is refused (403, 409). On the real signaling client the socket's connect
    /// returns before the upgrade is answered, so a refusal reaches connect() as it does in the
    /// real client: the socket closes with that HTTP status, and the setup request waiting on it
    /// fails with `webSocketDisconnected`. connect() throws that, and the one report is
    /// `CONNECT_FAILED`. For connect() this is the path of (g); only the close's status differs.
    func test_R139e_refusedUpgradeFailsConnectAndIsReportedAsConnectFailed() async throws {
        for statusCode in [403, 409] {
            let h = RecoveryHarness()
            h.recordReconnectCallbacks()
            h.sig.shouldThrowOnSetMediaPreferences = BandwidthRTCError.webSocketDisconnected
            let sig = h.sig
            let record = sig.onCall
            sig.onCall = { [weak sig] call in
                record?(call)
                if call == "setMediaPreferences" {
                    sig?.triggerEvent("close", data: closeData(closeCode: nil, statusCode: statusCode))
                }
            }
            await assertConnectFailsAndIsReportedOnce(h, thrown: .webSocketDisconnected)
        }
    }

    /// (f) The setup request is answered with an error.
    func test_R139f_setupAnsweredWithAnErrorFailsConnectAndIsReportedAsConnectFailed() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        let refused = BandwidthRTCError.rpcError(code: -32000, message: "setup refused")
        h.sig.shouldThrowOnSetMediaPreferences = refused
        await assertConnectFailsAndIsReportedOnce(h, thrown: refused)
    }

    /// (g) The connection closes before the setup is answered, with an ordinary code or a reserved
    /// one (4401): connect() fails, reported as `CONNECT_FAILED` (not `CONNECTION_CLOSED`).
    func test_R139g_closeBeforeTheSetupAnswerFailsConnectAndIsReportedAsConnectFailed() async throws {
        for closeCode: Int? in [nil, 4401] {
            let h = RecoveryHarness()
            h.recordReconnectCallbacks()
            h.sig.shouldThrowOnSetMediaPreferences = BandwidthRTCError.webSocketDisconnected
            let sig = h.sig
            let record = sig.onCall
            sig.onCall = { [weak sig] call in
                record?(call)
                if call == "setMediaPreferences" {
                    sig?.triggerEvent("close", data: closeData(closeCode: closeCode))
                }
            }
            await assertConnectFailsAndIsReportedOnce(h, thrown: .webSocketDisconnected)
        }
    }

    /// (i) Lost after the setup answer and before `ready`, and the recovery fails: connect()
    /// throws the terminal error, which is the one reported (`CONNECTION_LOST`), once.
    func test_R139i_lossBeforeReadyWhoseRecoveryFailsIsConnectionLostOnce() async throws {
        let h = RecoveryHarness()
        h.sig.readyAfterSetup = nil
        let outcome = startConnect(h)
        await waitFor("connect()'s setup finished") { h.sut.isConnected }
        h.gatewayCannotRecover()

        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds()
        XCTAssertTrue(ended)
        await waitFor("connect() settled") { outcome.value != nil }

        guard case .failure(let error)? = outcome.value else {
            XCTFail("connect() returned")
            return
        }
        await waitFor("reported") { !h.events.errors.isEmpty }
        let more = await eventually(timeout: 0.3) { h.events.errors.count > 1 }
        XCTAssertFalse(more, "once")
        XCTAssertEqual(error as? BandwidthRTCError, h.events.errors.first)
        XCTAssertEqual(h.events.errors.first?.code, .connectionLost)
    }

    /// (j) A reserved close after the setup answer and before `ready`: connect() throws that
    /// terminal error, which is the one reported (`CONNECTION_CLOSED`), once.
    func test_R139j_reservedCloseBeforeReadyIsConnectionClosedOnce() async throws {
        let h = RecoveryHarness()
        h.sig.readyAfterSetup = nil
        let outcome = startConnect(h)
        await waitFor("connect()'s setup finished") { h.sut.isConnected }

        h.sig.triggerEvent("close", data: closeData(closeCode: 4401))
        await waitFor("connect() settled") { outcome.value != nil }

        guard case .failure(let error)? = outcome.value else {
            XCTFail("connect() returned")
            return
        }
        XCTAssertEqual(error as? BandwidthRTCError, .nonRetryableClose(4401))
        await waitFor("reported") { !h.events.errors.isEmpty }
        let more = await eventually(timeout: 0.3) { h.events.errors.count > 1 }
        XCTAssertFalse(more, "once")
        XCTAssertEqual(h.events.errors, [.nonRetryableClose(4401)])
        XCTAssertEqual(h.events.errors.first?.code, .connectionClosed)
    }

    /// (k) The setup fails after the setup answer without a loss (an initial offer cannot be
    /// applied): connect() throws what it throws today, `CONNECT_FAILED` is reported once, the
    /// session the SDK had begun is ended (the leave is sent), and nothing is retried.
    func test_R139k_setupFailingAfterTheSetupAnswerWithoutALossIsConnectFailed() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        // The gateway sends `ready` once the initial offers are answered, which never happens here
        h.sig.readyAfterSetup = nil
        // The setup answer carries an initial offer, so connect() applies one and that fails
        h.sig.setMediaPreferencesResult = SetMediaPreferencesResult(
            endpointId: "mock-endpoint",
            deviceId: "mock-device",
            publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "setup-publish-offer"),
            subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: "setup-subscribe-offer")
        )
        let failure = BandwidthRTCError.sdpNegotiationFailed("initial offer could not be applied")
        h.pcm.shouldThrowOnAnswerInitialOffer = failure
        XCTAssertEqual(h.pcm.answerInitialOfferCallCount, 0)

        await assertConnectFailsAndIsReportedOnce(h, thrown: failure)
        XCTAssertGreaterThan(h.pcm.answerInitialOfferCallCount, 0, "an initial offer was applied")
        XCTAssertEqual(h.sig.disconnectCalledCount, 1, "the session it had begun is ended, with the leave")
    }

    // MARK: - Not reported: the application's own doing

    /// connect() called while connected throws `alreadyConnected` and reports nothing (R-140). It
    /// opens no connection, sends no new setup request and leaves the live connection open.
    func test_R139_R140_connectWhileConnectedIsNotReported() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let connectsBefore = h.sig.connectCalledCount
        let setupsBefore = h.sig.setMediaPreferencesCallCount
        let disconnectsBefore = h.sig.disconnectCalledCount

        do {
            try await h.connect()
            XCTFail("connect() while connected returned")
        } catch {
            XCTAssertEqual(error as? BandwidthRTCError, .alreadyConnected)
        }
        let reported = await eventually(timeout: 0.3) { !h.events.errors.isEmpty }
        XCTAssertFalse(reported, "nothing to onDisconnected")
        XCTAssertTrue(h.sut.isConnected, "the live session is untouched")
        XCTAssertEqual(h.sig.connectCalledCount, connectsBefore, "no new connection opened")
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, setupsBefore, "no new setup request sent")
        XCTAssertEqual(h.sig.disconnectCalledCount, disconnectsBefore, "the live connection is not closed")
    }

    /// A connect() the application abandons with disconnect() fails with `notConnected` and reports
    /// nothing.
    func test_R139_aConnectAbandonedWithDisconnectIsNotReported() async throws {
        let h = RecoveryHarness()
        h.sig.readyAfterSetup = nil
        let outcome = startConnect(h)
        await waitFor("connect()'s setup finished") { h.sut.isConnected }

        await h.sut.disconnect()
        await waitFor("connect() settled") { outcome.value != nil }

        guard case .failure(let error)? = outcome.value else {
            XCTFail("connect() returned after disconnect()")
            return
        }
        XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        let reported = await eventually(timeout: 0.3) { !h.events.errors.isEmpty }
        XCTAssertFalse(reported, "nothing to onDisconnected")
    }
}
