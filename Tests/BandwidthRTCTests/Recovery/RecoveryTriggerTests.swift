import XCTest
import WebRTC
@testable import BandwidthRTC

/// What starts a recovery, and what does not (catalogue section 1).
final class RecoveryTriggerTests: XCTestCase {

    // MARK: - Helpers

    /// Connects, runs `lose`, and checks that a recovery started at once: state recovering, the
    /// first recovery connect (`recover=1`) made at t0 with `recoverSession` as its first RPC, and
    /// nothing reported to the application yet. Then lets the recovery finish.
    private func assertLossStartsRecovery(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ lose: (RecoveryHarness) -> Void
    ) async throws {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect()

        lose(h)

        await waitFor("recoverSession sent", file: file, line: line) { h.sig.isRecoverSessionPending }
        XCTAssertEqual(h.state, .recovering, file: file, line: line)
        XCTAssertFalse(h.sut.isConnected, file: file, line: line)
        XCTAssertEqual(h.connectAttempts, [nil, 1], file: file, line: line)
        XCTAssertEqual(h.events.connects.last, ConnectRecord(attempt: 1, at: 0), file: file, line: line)
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [1], file: file, line: line)
        XCTAssertEqual(h.events.errors, [], file: file, line: line)
        XCTAssertEqual(h.events.unavailable, [], file: file, line: line)
        XCTAssertEqual(h.events.recovered.count, 0, file: file, line: line)

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        // The client reads connected from the recovery's completion, just after the state is back
        await waitFor("session back", file: file, line: line) { h.state == .connected && h.sut.isConnected }
        XCTAssertTrue(h.sut.isConnected, file: file, line: line)
    }

    // MARK: - Socket closes

    func test_R01_socketDiesWithoutCloseFrameStartsRecovery() async throws {
        // A close with no close frame (1006) reaches the client with no close code
        try await assertLossStartsRecovery { h in
            h.loseConnection(closeCode: nil)
        }
    }

    func test_R02_closeCode1000StartsRecovery() async throws {
        try await assertLossStartsRecovery { h in
            h.loseConnection(closeCode: 1000)
        }
    }

    func test_R03_closeCode1001StartsRecovery() async throws {
        try await assertLossStartsRecovery { h in
            h.loseConnection(closeCode: 1001)
        }
    }

    func test_R04_otherCloseCodesStartRecovery() async throws {
        for code in [1011, 4000] {
            try await assertLossStartsRecovery { h in
                h.loseConnection(closeCode: code)
            }
        }
    }

    /// A handshake status on the close of an established socket is still only a lost connection.
    func test_R04_closeCarryingAnHttpStatusStartsRecovery() async throws {
        for status in [403, 409, 503] {
            try await assertLossStartsRecovery { h in
                h.loseConnection(statusCode: status)
            }
        }
    }

    private func assertTerminalCloseEndsSession(code: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")

        h.loseConnection(closeCode: code)

        await waitFor("terminal error", file: file, line: line) { h.events.errors.count == 1 }
        XCTAssertEqual(h.events.errors, [.nonRetryableClose(code)], file: file, line: line)
        XCTAssertEqual(h.events.errors.first?.terminal, true, file: file, line: line)
        XCTAssertEqual(h.events.errors.first?.code, .connectionClosed, file: file, line: line)
        // Every call stream is reported ended, before the error
        XCTAssertEqual(Set(h.events.unavailable), ["call-1", "call-2"], file: file, line: line)
        XCTAssertEqual(h.events.unavailable.count, 2, file: file, line: line)
        let errorIndex = h.events.firstIndex(of: "error") ?? -1
        for streamId in ["call-1", "call-2"] {
            XCTAssertLessThan(h.events.firstIndex(of: "SU:\(streamId)") ?? Int.max, errorIndex, file: file, line: line)
        }
        // No connect of any kind
        XCTAssertEqual(h.connectAttempts, [nil], file: file, line: line)
        XCTAssertEqual(h.sig.recoverSessionCalls.count, 0, file: file, line: line)
        XCTAssertEqual(h.state, .idle, file: file, line: line)
        XCTAssertFalse(h.sut.isConnected, file: file, line: line)
        XCTAssertEqual(h.events.recovered.count, 0, file: file, line: line)
    }

    func test_R05_closeCode4401EndsTheSession() async throws {
        try await assertTerminalCloseEndsSession(code: 4401)
    }

    func test_R06_closeCode4409EndsTheSession() async throws {
        try await assertTerminalCloseEndsSession(code: 4409)
    }

    /// A "do not retry" close that arrives while a recovery is running ends the session too.
    func test_R05_closeCode4401DuringRecoveryEndsTheSession() async throws {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }

        // The recovery socket is closed with 4401, which also fails the request waiting on it
        h.loseConnection(closeCode: 4401)
        h.sig.releaseRecoverSession(with: .failure(BandwidthRTCError.webSocketDisconnected))

        await waitFor("terminal error") { h.events.errors.count == 1 }
        XCTAssertEqual(h.events.errors, [.nonRetryableClose(4401)])
        XCTAssertEqual(h.events.unavailable, ["call-1"])
        XCTAssertLessThan(h.events.firstIndex(of: "SU:call-1") ?? Int.max, h.events.firstIndex(of: "error") ?? -1)
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.state, .idle)
    }

    /// The signaling client reports a socket error with no close frame as a close with neither a
    /// close code nor an HTTP status, which the client treats like any other loss (R-01).
    func test_R07_socketErrorWithoutCloseEventIsReportedAsALoss() async throws {
        let ws = MockWebSocket()
        let sut = SignalingClient(webSocketFactory: { _ in (ws, nil) }, uniqueId: "r07")
        let received = LockedBox<Data?>(nil)
        let closed = expectation(description: "close event")
        await sut.onEvent("close") { data in
            received.value = data
            closed.fulfill()
        }
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "r07-token"), options: nil, recoverAttempt: nil)

        ws.enqueueError(URLError(.networkConnectionLost))
        await fulfillment(of: [closed], timeout: 10)

        let info = try JSONDecoder().decode(WebSocketCloseInfo.self, from: try XCTUnwrap(received.value))
        XCTAssertNil(info.closeCode)
        XCTAssertNil(info.statusCode)
        await sut.disconnect()
    }

    // MARK: - Heartbeat

    func test_R09_noHeartbeatForTheTimeoutStartsRecovery() async throws {
        let h = RecoveryHarness()
        try await h.connect()

        h.pcm.onHeartbeat?()
        await h.clock.waitForSleepers(1)
        XCTAssertEqual(h.clock.nextDeadline, 10)

        h.clock.advance(by: 9)
        XCTAssertEqual(h.state, .connected)
        XCTAssertEqual(h.connectAttempts, [nil])

        h.clock.advance(by: 1)
        await waitFor("recovery connect") { h.connectAttempts == [nil, 1] }
        XCTAssertEqual(h.events.connects.last, ConnectRecord(attempt: 1, at: 10))
        await waitFor("session back") { h.state == .connected && h.pcm.closeRetiredPeerConnectionsCallCount == 1 }
        XCTAssertEqual(h.events.errors, [])
    }

    /// Each heartbeat restarts the countdown, so a gateway that keeps sending them is never lost.
    func test_R09_heartbeatWithinTheTimeoutKeepsTheSessionUp() async throws {
        let h = RecoveryHarness()
        try await h.connect()

        h.pcm.onHeartbeat?()
        await h.clock.waitForSleepers(1)
        h.clock.advance(by: 6)

        h.pcm.onHeartbeat?()
        await waitFor("countdown restarted") { h.clock.nextDeadline == 16 }
        XCTAssertEqual(h.clock.sleeperCount, 1)

        h.clock.advance(by: 6)
        XCTAssertEqual(h.state, .connected)
        XCTAssertEqual(h.connectAttempts, [nil])

        h.clock.advance(by: 4)
        await waitFor("recovery connect") { h.connectAttempts == [nil, 1] }
        XCTAssertEqual(h.events.connects.last?.at, 16)
    }

    func test_R10_noHeartbeatEverMeansNoRecovery() async throws {
        let h = RecoveryHarness()
        try await h.connect()

        // Nothing is watching: the watch only starts at the first heartbeat
        XCTAssertEqual(h.clock.sleeperCount, 0)
        h.clock.advance(by: 1000)

        XCTAssertEqual(h.state, .connected)
        XCTAssertTrue(h.sut.isConnected)
        XCTAssertEqual(h.connectAttempts, [nil])
        XCTAssertEqual(h.events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") && $0 != "ready" }, [], "no stream event and no error")
        XCTAssertEqual(h.events.errors, [])
    }

    // MARK: - Peer connections

    func test_R11_publishPeerFailedStartsRecoveryAndDropsTheSocketWithoutLeave() async throws {
        try await assertLossStartsRecovery { h in
            h.pcm.onPublishingIceConnectionStateChange?(.failed)
        }
    }

    func test_R11_subscribePeerFailedStartsRecoveryAndDropsTheSocketWithoutLeave() async throws {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect()

        h.pcm.onSubscribingIceConnectionStateChange?(.failed)

        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        // The old socket was dropped, never closed with leave
        XCTAssertEqual(h.sig.disconnectCalledCount, 0)
        let timeline = h.events.timeline
        XCTAssertLessThan(timeline.firstIndex(of: "sig:abandon") ?? Int.max, timeline.firstIndex(of: "sig:connect(1)") ?? -1)
        XCTAssertEqual(h.events.remoteDisconnectedCount, 0)

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back") { h.state == .connected }
    }

    func test_R12_iceDisconnectedThenConnectedChangesNothing() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        let before = h.events.timeline

        for change in [h.pcm.onSubscribingIceConnectionStateChange, h.pcm.onPublishingIceConnectionStateChange] {
            change?(.disconnected)
            change?(.connected)
        }

        XCTAssertEqual(h.state, .connected)
        XCTAssertTrue(h.sut.isConnected)
        XCTAssertTrue(h.sut.callStreams.contains("call-1"), "the call stream is still held")
        XCTAssertEqual(h.events.timeline, before, "no callback, no signaling call")
        XCTAssertEqual(h.events.remoteDisconnectedCount, 0)
        XCTAssertEqual(h.connectAttempts, [nil])
        XCTAssertEqual(h.clock.sleeperCount, 0)
    }

    // MARK: - Application disconnect, and losses outside a session

    func test_R13_disconnectWhileConnectedLeavesAndDoesNotReconnect() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")

        await h.sut.disconnect()

        XCTAssertEqual(h.sig.disconnectCalledCount, 1, "leave sent")
        XCTAssertEqual(h.state, .idle)
        XCTAssertFalse(h.sut.isConnected)
        XCTAssertEqual(h.events.errors, [])

        // A close racing in behind disconnect() must not start anything
        h.loseConnection()
        h.pcm.onPublishingIceConnectionStateChange?(.failed)
        h.network.report(.lostOrChanged)
        XCTAssertEqual(h.state, .idle)
        XCTAssertEqual(h.connectAttempts, [nil])
        XCTAssertEqual(h.clock.sleeperCount, 0)
        XCTAssertEqual(h.events.errors, [])
    }

    func test_R14_closeDuringConnectFailsConnectWithoutRecovery() async throws {
        let h = RecoveryHarness()
        let sig = h.sig
        // The socket closes while connect() is setting the session up; the request waiting on it
        // fails, as the real signaling client fails every pending request on a close
        sig.shouldThrowOnSetMediaPreferences = BandwidthRTCError.webSocketDisconnected
        h.connectPolicy.set { [weak sig] _ in
            sig?.triggerEvent("close", data: closeData())
            return nil
        }

        await XCTAssertThrowsErrorAsync(try await h.connect()) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .webSocketDisconnected)
        }

        XCTAssertEqual(h.connectAttempts, [nil])
        XCTAssertEqual(h.state, .idle)
        XCTAssertFalse(h.sut.isConnected)
        // The failed connect() is reported once (R-139 (g))
        await waitFor("the failed connect() reported") { !h.events.errors.isEmpty }
        XCTAssertEqual(h.events.errors.count, 1)
        XCTAssertEqual(h.events.errors.first?.code, .connectFailed)
        XCTAssertEqual(h.clock.sleeperCount, 0)
    }

    // MARK: - OS network reports

    func test_R15_networkHandoverStartsRecoveryAtOnce() async throws {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect()
        XCTAssertTrue(h.network.isStarted)

        h.network.report(.lostOrChanged)

        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        // Without waiting for any other detector, and the window runs from this moment
        XCTAssertEqual(h.events.connects.last, ConnectRecord(attempt: 1, at: 0))
        XCTAssertEqual(h.state, .recovering)

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back") { h.state == .connected }
        XCTAssertEqual(h.events.errors, [])
    }

    /// "Network available" while connected is not a loss.
    func test_R15_networkAvailableWhileConnectedChangesNothing() async throws {
        let h = RecoveryHarness()
        try await h.connect()

        h.network.report(.available)

        XCTAssertEqual(h.state, .connected)
        XCTAssertEqual(h.connectAttempts, [nil])
    }

    /// A session ended by the gateway is fully torn down before the application hears about it,
    /// so a handler that calls connect() from onStreamUnavailable or onDisconnected starts a
    /// session the old one's teardown can no longer reach.
    func testTerminalCloseTearsTheSessionDownBeforeAnyCallback() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")

        let sut = h.sut
        let atUnavailable = LockedBox<(signalingGone: Bool, peersGone: Bool, state: ConnectionLifecycle.State)?>(nil)
        let atDisconnected = LockedBox<(signalingGone: Bool, peersGone: Bool, state: ConnectionLifecycle.State)?>(nil)
        let events = h.events
        sut.onStreamUnavailable = { streamId in
            atUnavailable.value = (signalingGone: sut.signaling == nil, peersGone: sut.peerConnectionManager == nil, state: sut.lifecycle.currentState)
            events.streamUnavailable(streamId)
        }
        sut.onDisconnected = { error in
            atDisconnected.value = (signalingGone: sut.signaling == nil, peersGone: sut.peerConnectionManager == nil, state: sut.lifecycle.currentState)
            events.error(error)
        }

        h.loseConnection(closeCode: 4401)
        await waitFor("terminal error") { h.events.errors.count == 1 }

        XCTAssertEqual(h.events.unavailable, ["call-1"])
        let unavailable = try XCTUnwrap(atUnavailable.value)
        XCTAssertTrue(unavailable.signalingGone, "the socket is gone before onStreamUnavailable")
        XCTAssertTrue(unavailable.peersGone, "the peers are gone before onStreamUnavailable")
        XCTAssertEqual(unavailable.state, .idle)
        let disconnected = try XCTUnwrap(atDisconnected.value)
        XCTAssertTrue(disconnected.signalingGone)
        XCTAssertTrue(disconnected.peersGone)
        XCTAssertEqual(disconnected.state, .idle)
        XCTAssertLessThan(h.events.firstIndex(of: "SU:call-1") ?? Int.max, h.events.firstIndex(of: "error") ?? -1)
    }

    /// The same for a session that ends because the recovery window ended with every attempt
    /// refused: onDisconnected runs once the old session is gone and the lifecycle is idle, so a
    /// connect() from it starts a new session instead of being queued behind the one that is
    /// ending.
    func testSessionEndedByTheWindowIsTornDownBeforeOnDisconnected() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.gatewayCannotRecover()

        let sut = h.sut
        let atDisconnected = LockedBox<(signalingGone: Bool, peersGone: Bool, state: ConnectionLifecycle.State)?>(nil)
        let events = h.events
        sut.onDisconnected = { error in
            atDisconnected.value = (signalingGone: sut.signaling == nil, peersGone: sut.peerConnectionManager == nil, state: sut.lifecycle.currentState)
            events.error(error)
        }

        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds(step: RecoveryHarness.defaultAttemptInterval)
        XCTAssertTrue(ended)
        XCTAssertEqual(h.connectsWithoutRecoverAfterTheFirst, 0)

        let disconnected = try XCTUnwrap(atDisconnected.value)
        XCTAssertTrue(disconnected.signalingGone)
        XCTAssertTrue(disconnected.peersGone)
        XCTAssertEqual(disconnected.state, .idle)
    }
}
