import XCTest
import WebRTC
@testable import BandwidthRTC

/// The signaling ping (R-08), and edge cases around the rebuild of the peers: disconnect() while
/// the recovered peers are being built, and which peer pair survives a failed
/// attempt.
final class RecoveryEdgeCaseTests: XCTestCase {

    // MARK: - R-08: signaling ping

    /// The `ping` requests sent on a socket so far.
    private func pingRequests(_ sent: [String]) -> [[String: Any]] {
        return sent.compactMap { text in
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  object["method"] as? String == "ping" else {
                return nil
            }
            return object
        }
    }

    /// A socket that answers every `ping` request as soon as it is sent, and is otherwise the
    /// mock socket.
    private final class PingAnsweringWebSocket: WebSocketProtocol, @unchecked Sendable {
        let inner = MockWebSocket()

        var response: URLResponse? {
            return inner.response
        }

        var closeCode: URLSessionWebSocketTask.CloseCode {
            return inner.closeCode
        }

        func receive() async throws -> URLSessionWebSocketTask.Message {
            return try await inner.receive()
        }

        func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping (Error?) -> Void) {
            inner.send(message, completionHandler: completionHandler)
            guard case .string(let text) = message,
                  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  object["method"] as? String == "ping",
                  let id = object["id"] as? String else {
                return
            }
            inner.enqueue(.string("{\"jsonrpc\":\"2.0\",\"id\":\"\(id)\",\"result\":{}}"))
        }

        func resume() {
            inner.resume()
        }

        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            inner.cancel(with: closeCode, reason: reason)
        }
    }

    /// A ping with no reply within the reply timeout cancels the socket. That surfaces as an
    /// ordinary close with no close code and no status, which the client treats as a lost
    /// connection and recovers.
    ///
    /// The timings are real but short. The outcome does not depend on them: the test waits for
    /// each step with a generous deadline. The only assumption is that the receive loop is
    /// waiting on the socket before the first ping, 0.2 s after connect; it starts at connect.
    func test_R08_pingWithNoReplyClosesTheSocketAndStartsRecovery() async throws {
        let ws = MockWebSocket()
        let sut = SignalingClient(
            webSocketFactory: { _ in (ws, nil) },
            uniqueId: "r08",
            pingInterval: 0.2,
            pingReplyTimeout: 0.2
        )
        let closePayload = LockedBox<Data?>(nil)
        await sut.onEvent("close") { data in
            closePayload.value = data
        }
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "r08-token"), options: nil, recoverAttempt: nil)

        // ping goes out as a request (it has an id), and nothing answers it
        await waitFor("ping sent") { !self.pingRequests(ws.sentStrings()).isEmpty }
        XCTAssertNotNil(pingRequests(ws.sentStrings()).first?["id"] as? String)

        await waitFor("socket cancelled") { ws.cancelCalled }
        XCTAssertEqual(ws.capturedCancelCode, .goingAway)
        await waitFor("close event") { closePayload.value != nil }
        let payload = try XCTUnwrap(closePayload.value)
        let info = try JSONDecoder().decode(WebSocketCloseInfo.self, from: payload)
        XCTAssertNil(info.closeCode)
        XCTAssertNil(info.statusCode)
        let stillConnected = await sut.isConnected
        XCTAssertFalse(stillConnected)

        // The client gets exactly that close event and starts a recovery
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect()
        h.sig.triggerEvent("close", data: payload)
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.events.connects.last, ConnectRecord(attempt: 1, at: 0))
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back") { h.state == .connected }
    }

    /// Any reply keeps the socket up. The second ping is only sent once the first one's reply
    /// window has passed, so seeing it proves the first one's check ran and did not cancel.
    ///
    /// Assumes the receive loop handles the reply within the 2 s reply timeout; the reply is
    /// queued on the socket as the ping is sent.
    func test_R08_answeredPingKeepsTheSocket() async throws {
        let ws = PingAnsweringWebSocket()
        let sut = SignalingClient(
            webSocketFactory: { _ in (ws, nil) },
            uniqueId: "r08-answered",
            pingInterval: 0.05,
            pingReplyTimeout: 2
        )
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "r08-token"), options: nil, recoverAttempt: nil)

        await waitFor("second ping sent") { self.pingRequests(ws.inner.sentStrings()).count >= 2 }

        XCTAssertFalse(ws.inner.cancelCalled)
        let stillConnected = await sut.isConnected
        XCTAssertTrue(stillConnected)
        await sut.disconnect()
    }

    // MARK: - disconnect() while the recovered peers are being built

    /// Connected in a call; the connection is lost, `recoverSession` answers recovered, and the
    /// rebuild is held while the new subscribe peer connects.
    private func rebuildInProgress() async throws -> RecoveryHarness {
        let h = RecoveryHarness()
        try await h.connect()
        try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.pcm.holdSubscribeIce = true

        h.loseConnection()
        await waitFor("rebuild waiting for the new peers") { h.pcm.isSubscribeIcePending }
        XCTAssertEqual(h.sig.recoverSessionCalls.count, 1)
        XCTAssertEqual(h.state, .recovering)
        return h
    }

    /// Runs disconnect() and fails the test if it does not return while the rebuild is held.
    private func disconnectReturnsAtOnce(_ h: RecoveryHarness, file: StaticString = #filePath, line: UInt = #line) async {
        let returned = LockedBox(false)
        Task {
            await h.sut.disconnect()
            returned.value = true
        }
        await waitFor("disconnect() returned", file: file, line: line) { returned.value }
    }

    /// R-66: disconnect() after recoverSession was answered recovered and before the new peers
    /// connect sends the leave at once on that socket, without waiting for the peers. Whatever the
    /// rebuild then does (`release` succeeds or fails it), nothing more is sent or reported.
    private func assertDisconnectDuringTheRebuildLeavesAtOnce(release: (RecoveryHarness) -> Void, file: StaticString = #filePath, line: UInt = #line) async throws {
        let h = try await rebuildInProgress()
        let offersBefore = h.sig.offerSdpCallCount
        let beforeDisconnect = h.events.timeline.count

        await disconnectReturnsAtOnce(h, file: file, line: line)
        XCTAssertFalse(h.sut.isConnected, file: file, line: line)
        await waitFor("leave sent without waiting for the new peers", file: file, line: line) { h.leavesSent == 1 }
        XCTAssertTrue(h.pcm.isSubscribeIcePending, "the new peers had not connected", file: file, line: line)

        release(h)
        let more = await eventually(timeout: 0.3) {
            h.leavesSent > 1 || h.sig.offerSdpCallCount > offersBefore || h.connectAttempts.count > 2
        }
        XCTAssertFalse(more, "nothing more sent: no second leave, no republish, no further attempt", file: file, line: line)
        XCTAssertEqual(h.connectAttempts, [nil, 1], file: file, line: line)
        XCTAssertEqual(h.appCallbacks(since: beforeDisconnect), [], "no callback after disconnect()", file: file, line: line)
        XCTAssertFalse(h.sut.isConnected, file: file, line: line)
    }

    func test_R66_disconnectDuringTheRebuildLeavesAtOnceAndNothingFollowsWhenThePeersConnect() async throws {
        try await assertDisconnectDuringTheRebuildLeavesAtOnce { h in
            h.pcm.releaseSubscribeIce()
        }
    }

    func test_R66_disconnectDuringTheRebuildLeavesAtOnceAndNothingFollowsWhenThePeersFail() async throws {
        try await assertDisconnectDuringTheRebuildLeavesAtOnce { h in
            h.pcm.releaseSubscribeIce(throwing: BandwidthRTCError.connectionFailed("subscribe ICE timed out"))
        }
    }

    // MARK: - Which peer pair survives a failed attempt

    /// The new pair was built but never connected: the attempt fails and the previous pair is not
    /// closed. It is closed once a later attempt succeeds.
    func test_R72_failedRebuildKeepsThePreviousPeerPair() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.pcm.holdSubscribeIce = true

        h.loseConnection()
        await waitFor("rebuild waiting for the new peers") { h.pcm.isSubscribeIcePending }
        h.pcm.holdSubscribeIce = false
        h.pcm.releaseSubscribeIce(throwing: BandwidthRTCError.connectionFailed("subscribe ICE timed out"))
        await h.clock.waitForSleepers(1)

        // Attempt 1 failed: the previous pair is still open
        XCTAssertEqual(h.pcm.peerEvents, ["beginPeerReplacement"])
        XCTAssertEqual(h.pcm.closeRetiredPeerConnectionsCallCount, 0)
        XCTAssertEqual(h.state, .recovering)

        let back = await h.advanceUntil { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertTrue(back)
        XCTAssertEqual(h.pcm.peerEvents, ["beginPeerReplacement", "beginPeerReplacement", "closeRetiredPeerConnections"])
        XCTAssertEqual(h.connectAttempts, [nil, 1, 2])
    }

    /// A loss flagged while the new pair connects (R-49) also fails the attempt, so the previous
    /// pair must still be open afterwards.
    func test_R49_attemptFailedByALossDuringTheRebuildKeepsThePreviousPeerPair() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let fired = LockedBox(false)
        let pcm = h.pcm
        pcm.onWaitForSubscribeIce = { [weak pcm] in
            if !fired.value {
                fired.value = true
                pcm?.onSubscribingIceConnectionStateChange?(.failed)
            }
        }

        h.loseConnection()
        await waitFor("attempt 1 failed") { fired.value && h.clock.sleeperCount == 1 }

        XCTAssertEqual(h.pcm.closeRetiredPeerConnectionsCallCount, 0, "the previous pair is closed only on success")

        let back = await h.advanceUntil { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertTrue(back)
        XCTAssertEqual(h.pcm.closeRetiredPeerConnectionsCallCount, 1)
    }

    /// A recovery that never succeeds leaves the previous pair to the session cleanup. After
    /// disconnect() the attempts go on to the end of the window (refused here); the cleanup closes
    /// the previous pair.
    func test_R67_previousPeerPairIsClosedByTheCleanupWhenTheRecoveryNeverSucceeds() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.pcm.shouldThrowOnWaitForSubscribeIce = BandwidthRTCError.connectionFailed("subscribe ICE timed out")
        // Attempt 1 is admitted and its rebuild fails; every later attempt is refused
        h.connectPolicy.set { attempt in
            guard let attempt, attempt > 1 else {
                return nil
            }
            return refusedConnect
        }
        let window = RecoveryHarness.defaultRecoveryWindow
        let pause = RecoveryHarness.defaultAttemptInterval

        h.loseConnection()
        await waitFor("attempt 1 failed") { h.pcm.waitForSubscribeIceConnectedCallCount == 1 && h.hasSleeperDue(within: pause) }
        await h.sut.disconnect()
        let reachedTheEnd = await h.advanceUntil(step: pause) { h.clock.elapsed >= window }
        XCTAssertTrue(reachedTheEnd, "the attempts go on after disconnect()")
        await waitFor("session cleaned up") { h.pcm.cleanupCallCount == 1 }

        XCTAssertEqual(h.pcm.closeRetiredPeerConnectionsCallCount, 0)
        XCTAssertEqual(h.pcm.cleanupCallCount, 1)
        XCTAssertEqual(h.recoveryConnects.map { $0.at }, RecoveryHarness.attemptTimes(window: window, pause: pause))
        XCTAssertEqual(h.leavesSent, 0)
    }
}
