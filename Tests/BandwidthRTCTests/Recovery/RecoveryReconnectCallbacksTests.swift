import XCTest
import WebRTC
@testable import BandwidthRTC

/// The session callbacks of a recovery, `onReconnecting` and `onReconnected` (catalogue section
/// 12, rows R-120 to R-125). `onReconnecting` fires once when a loss starts a recovery;
/// `onReconnected` fires once when that recovery completes, after the batch of
/// `onStreamUnavailable` / `onStreamRecovered` for the streams held at the loss and before the
/// `onStreamAvailable` of any stream that became new during the recovery. A loss before the
/// recovery completes is part of the same recovery. Neither fires after `disconnect()`.
///
/// On Swift the published streams are offered again after the new peers have connected and before
/// the recovery completes, so a loss during that republish is a loss before completion.
final class RecoveryReconnectCallbacksTests: XCTestCase {

    private let pause = RecoveryHarness.defaultAttemptInterval

    private let call2Details = TrackMetadata(from: "+15550000002", fromType: "phoneNumber", autoAccepted: false, tags: "call-2")

    /// The answer of a gateway that has no `recoverSession` method: JSON-RPC method not found.
    private static let methodNotFound = BandwidthRTCError.rpcError(code: -32601, message: "method not found")

    /// The gateway's answer to setMediaPreferences: an offer for each peer.
    private static let setupWithOffers = SetMediaPreferencesResult(
        endpointId: "mock-endpoint",
        deviceId: "mock-device",
        publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "setup-publish-offer"),
        subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: "setup-subscribe-offer")
    )

    // MARK: - Helpers

    /// A connected harness whose timeline also records "reconnecting" and "reconnected".
    private func harness(options: RtcOptions? = nil) async throws -> RecoveryHarness {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        try await h.connect(options: options)
        return h
    }

    /// The gateway's subscribe `sdpOffer` notification.
    private func gatewaySubscribeOffer(_ h: RecoveryHarness, revision: Int) throws {
        let notification: [String: Any] = [
            "peerType": "subscribe",
            "sdpOffer": "gateway-subscribe-offer-\(revision)",
            "sdpRevision": revision,
        ]
        h.sig.triggerEvent("sdpOffer", data: try JSONSerialization.data(withJSONObject: notification))
    }

    private func subscribeAnswers(_ h: RecoveryHarness) -> Int {
        return h.sig.answerSdpCalls.filter { $0.peerType == "subscribe" }.count
    }

    /// Runs `body` on the main queue and returns once it has run, the way the real peer
    /// connection manager delivers its stream callbacks.
    private func onMainQueue(_ body: @escaping () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                body()
                continuation.resume()
            }
        }
    }

    // MARK: - R-120: onReconnecting once, when a loss starts a recovery

    func test_R120_reconnectingOnceWhenALossStartsARecoveryWhateverTheAttempts() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        XCTAssertEqual(h.reconnectingCount, 0, "not on connect()")
        h.connectPolicy.set { attempt in
            if let attempt, attempt < 4 {
                return refusedConnect
            }
            return nil
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("onReconnecting") { h.reconnectingCount == 1 }
        // A further loss while recovering is part of the same recovery
        await waitFor("pausing after attempt 1") { h.recoveryConnects.count == 1 && h.hasSleeperDue(within: self.pause) }
        h.loseConnection()
        let back = await h.advanceUntil(step: pause) { h.state == .connected && h.reconnectedCount == 1 }
        XCTAssertTrue(back, "the recovery completed")

        XCTAssertEqual(h.connectAttempts, [nil, 1, 2, 3, 4])
        XCTAssertEqual(h.reconnectingCount, 1, "once for the loss, not once per attempt or per further loss")
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1", "reconnected"])
        // onReconnecting is queued on the main queue as the recovery starts, and the recovery does
        // not wait for it, so it may run once the first attempt has started. It has run before the
        // attempt that rebuilds the peers closes the previous ones: that rebuild waits for the main
        // queue to run what was queued before it.
        let timeline = h.events.timeline
        XCTAssertLessThan(
            timeline.firstIndex(of: "reconnecting") ?? Int.max,
            timeline.firstIndex(of: "pc:closeRetiredPeerConnections") ?? -1,
            "when the recovery starts, before the peers are rebuilt"
        )
    }

    /// Inside onReconnecting the session is recovering: the client reads not connected, and an
    /// action fails at once (R-117).
    func test_R120_whenOnReconnectingFiresTheSessionIsRecoveringAndAnActionFailsAtOnce() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.sig.holdRecoverSession = true
        let sut = h.sut
        let events = h.events
        let stateInside = LockedBox<ConnectionLifecycle.State?>(nil)
        let connectedInside = LockedBox<Bool?>(nil)
        sut.onReconnecting = {
            events.record("reconnecting")
            stateInside.value = sut.lifecycle.currentState
            connectedInside.value = sut.isConnected
        }

        h.loseConnection()
        await waitFor("onReconnecting") { h.reconnectingCount == 1 }
        XCTAssertEqual(stateInside.value, .recovering)
        XCTAssertEqual(connectedInside.value, false)
        await h.assertFailsAtOnce("acceptStream") {
            try await sut.acceptStream()
        }

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back") { h.state == .connected && h.reconnectedCount == 1 }
        XCTAssertEqual(h.sig.acceptStreamCallCount, 0, "the accept made while recovering is never sent")
    }

    /// A reserved close while connected ends the session with no recovery (R-05, R-06): no
    /// onReconnecting, and no onReconnected.
    func test_R120_noReconnectingOnAReservedCloseWhileConnected() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")

        h.loseConnection(closeCode: 4401)
        await waitFor("the session ended") { h.events.errors.count == 1 }

        XCTAssertEqual(h.reconnectingCount, 0)
        XCTAssertEqual(h.reconnectedCount, 0)
        XCTAssertEqual(h.connectAttempts, [nil], "no recovery connect")
    }

    // MARK: - R-121: onReconnected once per completed recovery

    /// (a) In a call that survives (R-22).
    func test_R121a_R22_reconnectedOnceWhenTheCallSurvives() async throws {
        let h = try await harness()
        let original = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])

        let lossIndex = h.events.timeline.count
        let readyBefore = h.events.readyCount
        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.reconnectedCount == 1 }
        let more = await eventually(timeout: 0.3) { h.reconnectedCount > 1 }

        XCTAssertFalse(more, "once")
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1", "reconnected"])
        XCTAssertEqual(h.events.recovered.first?.stream, original)
        XCTAssertEqual(h.events.readyCount, readyBefore, "no ready for the recovered session")
    }

    /// (b) In calls of which none survives (R-105): the held streams end and the session is back.
    func test_R121b_R105_reconnectedOnceWhenNoStreamSurvived() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.reconnectedCount == 1 }

        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-1", "SU:call-2", "reconnected"])
        XCTAssertEqual(h.events.errors, [])
    }

    /// (c) The gateway answers method-not-found and the ordinary setup on that connection
    /// completes (R-43).
    func test_R121c_R43_reconnectedOnceAfterTheOrdinarySetup() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.sig.setMediaPreferencesResult = Self.setupWithOffers
        h.sig.recoverSessionScript = { params in
            if params.attempt == 1 {
                throw Self.methodNotFound
            }
            return RecoveryHarness.recoveredResult()
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("session set up again") { h.state == .connected && h.reconnectedCount == 1 }

        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 2, "the ordinary setup on the recovery socket")
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-1", "reconnected"])
        XCTAssertEqual(h.events.errors, [])
    }

    /// (d) Idle, nothing held (R-20).
    func test_R121d_R20_reconnectedOnceWhenIdle() async throws {
        let h = try await harness()

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.reconnectedCount == 1 }

        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "reconnected"])
    }

    /// (e) The publish offer of the republish fails (R-28): not a failed attempt. onReconnected
    /// once, then the publish error. The republish runs before the recovery completes, so the
    /// client reads not connected during it (R-117 (d)); from onReconnected on it reads connected.
    func test_R121e_R28_reconnectedOnceWhenTheRepublishFails() async throws {
        let h = try await harness()
        try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.sig.shouldThrowOnOfferSdp = BandwidthRTCError.sdpNegotiationFailed("rejected")
        let sut = h.sut
        let events = h.events
        let connectedDuringTheRepublish = LockedBox<Bool?>(nil)
        let connectedInsideReconnected = LockedBox<Bool?>(nil)
        let record = h.sig.onCall
        h.sig.onCall = { call in
            record?(call)
            if call == "offerSdp(publish)", connectedDuringTheRepublish.value == nil {
                connectedDuringTheRepublish.value = sut.isConnected
            }
        }
        sut.onReconnected = {
            events.record("reconnected")
            connectedInsideReconnected.value = sut.isConnected
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("session back and the publish error") { h.reconnectedCount == 1 && h.events.errors.count == 1 }

        XCTAssertEqual(h.connectAttempts, [nil, 1], "no further attempt")
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1", "reconnected", "error"])
        let error = try XCTUnwrap(h.events.errors.first)
        guard case .publishFailed = error else {
            XCTFail("Expected publishFailed, got \(error)")
            return
        }
        XCTAssertEqual(connectedDuringTheRepublish.value, false, "not connected while the republish runs")
        XCTAssertEqual(connectedInsideReconnected.value, true, "connected from the completion on")
        XCTAssertTrue(h.sut.isConnected)
    }

    // MARK: - R-122: a recovery that fails gets no onReconnected

    func test_R122_failedRecoveryEndsWithTheTerminalErrorAndNoReconnected() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        h.connectPolicy.set { attempt in
            return attempt == nil ? nil : refusedConnect
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds()
        XCTAssertTrue(ended)

        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-1", "SU:call-2", "error"])
        h.assertEndedForGood(heldStreams: ["call-1", "call-2"])
        h.assertNothingFollowsTheEnd()
        XCTAssertEqual(h.reconnectedCount, 0, "never, for that session")
    }

    /// A stream the recovery's own answer presents as new (R-26), in a recovery whose rebuilds all
    /// fail: never announced, and no onStreamUnavailable for it (R-124).
    func test_R122_R124_R26_newStreamOfARecoveryThatFailsIsNeverAnnounced() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-9", trackId: "track-9", mid: "1"),
        ])
        h.pcm.shouldThrowOnWaitForSubscribeIce = BandwidthRTCError.connectionFailed("ice")

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds()
        XCTAssertTrue(ended)

        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-1", "error"])
        XCTAssertFalse(h.events.available.contains(where: { $0.streamId == "call-9" }))
        XCTAssertFalse(h.events.unavailable.contains("call-9"))
        XCTAssertFalse(h.sut.callStreams.contains("call-9"))
    }

    /// The application keeps the main queue busy while the session ends for good: a final close
    /// (4401) on the first recovery connection. The onReconnecting still waiting on the main
    /// queue is not delivered once the terminal onDisconnected has been (R-122).
    func test_R122_onReconnectingStillQueuedWhenTheSessionEndsForGoodIsNotDelivered() async throws {
        let h = try await harness()
        h.sig.holdRecoverSession = true
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        let blocked = LockedBox(false)
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            blocked.value = true
            release.wait()
        }
        await waitFor("main queue busy") { blocked.value }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        h.loseConnection(closeCode: 4401)
        h.sig.releaseRecoverSession(with: .failure(BandwidthRTCError.webSocketDisconnected))
        await waitFor("terminal error, with the main queue still busy") { h.events.errors.count == 1 }
        release.signal()
        let reconnecting = await eventually(timeout: 0.5) { h.reconnectingCount > 0 }

        XCTAssertFalse(reconnecting, "no onReconnecting after the session ended for good")
        XCTAssertEqual(h.events.errors, [.nonRetryableClose(4401)])
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["SU:call-1", "error"])
    }

    // MARK: - R-123: neither callback after disconnect()
    //
    // These tests pin the behaviour, not one mechanism: besides the check that the application has
    // left before each callback runs, the recovery delivers the leave instead of completing once
    // disconnect() is called, onReconnecting fires once per recovery, and a new session's connect()
    // reports neither. Without the check alone, the tests that fail are
    // RecoveryCallbackQueueTests.test_R123_disconnectAfterTheCompletionPointSuppressesTheCallbacksStillOnTheMainQueue
    // and test_R123d_R78_disconnectFromInsideTheBatchFiresNoReconnected. The two R123d tests of
    // a disconnect() during the rebuild and during the republish are held by more than the
    // mechanisms named here; what else holds them has not been identified.

    /// (a) disconnect() while connected: neither callback.
    func test_R123a_disconnectWhileConnectedFiresNeither() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")

        await h.sut.disconnect()
        h.loseConnection()
        let any = await eventually(timeout: 0.3) { h.reconnectingCount > 0 || h.reconnectedCount > 0 }

        XCTAssertFalse(any)
    }

    /// (b) disconnect() after onReconnecting; a quiet attempt then delivers the leave (R-66).
    func test_R123b_R66_disconnectAfterReconnectingThenTheLeaveIsDeliveredFiresNothingMore() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.sig.holdRecoverSession = true

        h.loseConnection()
        await waitFor("onReconnecting and attempt 1 waiting for its reply") { h.reconnectingCount == 1 && h.sig.isRecoverSessionPending }
        await h.sut.disconnect()
        let afterDisconnect = h.events.timeline.count
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("the leave delivered") { h.leavesSent == 1 && h.state == .idle }
        h.clock.advance(by: 1000)
        let more = await eventually(timeout: 0.3) { !h.appCallbacks(since: afterDisconnect).isEmpty }

        XCTAssertFalse(more)
        XCTAssertEqual(h.appCallbacks(since: afterDisconnect), [])
        XCTAssertEqual(h.reconnectedCount, 0)
    }

    /// (b) disconnect() after onReconnecting; no attempt is answered before the window ends (R-67).
    func test_R123b_R67_disconnectAfterReconnectingThenTheWindowEndsFiresNothingMore() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.connectPolicy.set { attempt in
            return attempt == nil ? nil : refusedConnect
        }

        h.loseConnection()
        await waitFor("onReconnecting") { h.reconnectingCount == 1 }
        await h.sut.disconnect()
        let afterDisconnect = h.events.timeline.count
        let finished = await h.advanceUntil(step: pause) { h.state == .idle }
        XCTAssertTrue(finished, "the quiet attempts ended with the window")

        XCTAssertEqual(h.appCallbacks(since: afterDisconnect), [])
        XCTAssertEqual(h.reconnectingCount, 1, "no further onReconnecting for the quiet attempts")
        XCTAssertEqual(h.reconnectedCount, 0)
    }

    /// (c) disconnect() from inside onReconnecting: that callback finishes and none follows.
    /// (e) connect() then starts a new session whose first connect fires neither, and a later
    /// loss of that session gives the pair again (R-114).
    func test_R123c_e_disconnectFromInsideReconnectingThenConnectFiresNeitherUntilTheNextLoss() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.sig.holdRecoverSession = true
        let sut = h.sut
        let events = h.events
        let disconnected = LockedBox(false)
        sut.onReconnecting = {
            events.record("reconnecting")
            disconnectAndWait(sut)
            disconnected.value = true
        }

        h.loseConnection()
        await waitFor("disconnect() returned inside onReconnecting") { disconnected.value && h.sig.isRecoverSessionPending }
        guard disconnected.value else {
            // A connect() now would wait for the held recovery: end it instead of hanging
            h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
            return
        }
        let afterDisconnect = h.events.timeline.count

        // The new session: its connects are admitted at once
        h.sig.holdRecoverSession = false
        h.sut.webSocketFactory = { _ in
            return (MockWebSocket(), nil)
        }
        try await h.connect()
        XCTAssertTrue(h.sut.isConnected)
        h.clock.advance(by: 1000)
        let any = await eventually(timeout: 0.3) {
            h.appCallbacks(since: afterDisconnect).contains { $0 == "reconnecting" || $0 == "reconnected" }
        }
        XCTAssertFalse(any, "nothing after disconnect(), and nothing on the new session's connect()")
        XCTAssertEqual(h.reconnectingCount, 1)
        XCTAssertEqual(h.reconnectedCount, 0)

        // A loss of the new session: the pair again
        h.recordReconnectCallbacks()
        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("the new session recovered") { h.state == .connected && h.reconnectedCount == 1 }
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "reconnected"])
    }

    /// (d) disconnect() while the new peers are rebuilt after `recovered: true`: no onReconnected.
    func test_R123d_disconnectDuringTheRebuildFiresNoReconnected() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.pcm.holdSubscribeIce = true

        h.loseConnection()
        await waitFor("rebuild waiting for the new peers") { h.pcm.isSubscribeIcePending }
        // onReconnecting is delivered on the main queue, not by the time the rebuild waits
        await waitFor("onReconnecting") { h.reconnectingCount == 1 }
        await h.sut.disconnect()
        let afterDisconnect = h.events.timeline.count
        h.pcm.releaseSubscribeIce()
        await waitFor("the session closed") { h.state == .idle }
        let more = await eventually(timeout: 0.3) { !h.appCallbacks(since: afterDisconnect).isEmpty }

        XCTAssertFalse(more)
        XCTAssertEqual(h.reconnectedCount, 0)
    }

    /// (d) disconnect() while the published streams are offered again (R-77): no onReconnected.
    func test_R123d_R77_disconnectDuringTheRepublishFiresNoReconnected() async throws {
        let h = try await harness()
        try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let reached = LockedBox(false)
        let release = LockedBox(false)
        h.sig.offerSdpScript = {
            reached.value = true
            while !release.value {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        h.loseConnection()
        await waitFor("republish in flight") { reached.value }
        XCTAssertEqual(h.reconnectingCount, 1)
        await h.sut.disconnect()
        let afterDisconnect = h.events.timeline.count
        release.value = true
        let more = await eventually(timeout: 1) { !h.appCallbacks(since: afterDisconnect).isEmpty }

        XCTAssertFalse(more)
        XCTAssertEqual(h.reconnectedCount, 0)
        XCTAssertEqual(h.state, .idle)
    }

    /// (d) disconnect() from inside a callback of the completion batch (R-78): no onReconnected.
    func test_R123d_R78_disconnectFromInsideTheBatchFiresNoReconnected() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let sut = h.sut
        let events = h.events
        sut.onStreamRecovered = { event in
            events.streamRecovered(event)
            disconnectAndWait(sut)
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("session closed") { h.state == .idle && h.events.recovered.count == 1 }
        let more = await eventually(timeout: 0.3) { h.reconnectedCount > 0 }

        XCTAssertFalse(more)
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1"])
    }

    /// (d) disconnect() from inside onReconnected (R-78): the held announcements are not delivered.
    func test_R123d_R78_disconnectFromInsideReconnectedStopsTheHeldAnnouncements() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-9", trackId: "track-9", mid: "1"),
        ])
        let sut = h.sut
        let events = h.events
        sut.onReconnected = {
            events.record("reconnected")
            disconnectAndWait(sut)
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("session closed from inside onReconnected") { h.state == .idle && h.reconnectedCount == 1 }
        let announced = await eventually(timeout: 0.3) { h.events.available.contains(where: { $0.streamId == "call-9" }) }

        XCTAssertFalse(announced, "nothing after disconnect()")
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1", "reconnected"])
    }

    /// (d) disconnect() started in a main-actor Task from inside onStreamRecovered, which returns
    /// at once (R-78), as an app on the main actor does. The Task starts only once the batch has
    /// been delivered, so the rest of the batch comes first; nothing comes after.
    func test_R123d_R78_disconnectStartedInAMainActorTaskFromTheBatchTakesEffectAfterTheBatch() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-9", trackId: "track-9", mid: "1"),
        ])
        let sut = h.sut
        let events = h.events
        let returnedAt = LockedBox<Int?>(nil)
        sut.onStreamRecovered = { event in
            events.streamRecovered(event)
            Task { @MainActor in
                await sut.disconnect()
                returnedAt.value = events.timeline.count
            }
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("disconnect() returned") { returnedAt.value != nil && h.state == .idle }
        let mark = try XCTUnwrap(returnedAt.value)
        let more = await eventually(timeout: 0.5) { !h.appCallbacks(since: mark).isEmpty }

        XCTAssertFalse(more, "nothing after disconnect()")
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1", "reconnected", "SA:call-9"])
    }

    /// (d) disconnect() started in a background Task from inside onStreamRecovered (R-78). It
    /// runs alongside the rest of the batch, so some of it may come first; once disconnect() has
    /// returned, nothing more is delivered.
    func test_R123d_R78_disconnectStartedInATaskFromTheBatchDeliversNothingAfterItReturns() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-9", trackId: "track-9", mid: "1"),
        ])
        let sut = h.sut
        let events = h.events
        let returnedAt = LockedBox<Int?>(nil)
        sut.onStreamRecovered = { event in
            events.streamRecovered(event)
            Task {
                await sut.disconnect()
                returnedAt.value = events.timeline.count
            }
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("disconnect() returned") { returnedAt.value != nil && h.state == .idle }
        let mark = try XCTUnwrap(returnedAt.value)
        let more = await eventually(timeout: 0.5) { !h.appCallbacks(since: mark).isEmpty }

        XCTAssertFalse(more, "nothing after disconnect() has returned")
        let seen = h.appCallbacks(since: lossIndex)
        XCTAssertEqual(Array(seen.prefix(2)), ["reconnecting", "SR:call-1"])
        // Which of the batch's later callbacks came before disconnect() ran depends on timing;
        // printed so the run shows it
        print("R-78 disconnect() in a Task from onStreamRecovered: callbacks \(seen)")
    }

    // MARK: - R-124: the batch, then onReconnected, then the held announcements

    /// Attempt 1 of the recovery rebuilds and brings back call-1 and a new stream, call-9, then
    /// fails before its peers connect (R-49). `restoredLater` is what attempt 2 brings back.
    private func heldStreamThroughAFailedAttempt(restoredLater: [RestoredStream]) async throws -> RecoveryHarness {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-9", trackId: "track-9", mid: "1", metadata: call2Details),
        ])
        let fired = LockedBox(false)
        let pcm = h.pcm
        pcm.onWaitForSubscribeIce = { [weak pcm, weak h] in
            if !fired.value {
                fired.value = true
                h?.gatewayRestores(restoredLater)
                pcm?.onSubscribingIceConnectionStateChange?(.failed)
            }
        }
        return h
    }

    /// A stream that became new during a failed attempt and was never announced goes with that
    /// attempt: the next attempt does not present it. When that attempt's answer offers it again
    /// (a call still up is always in the gateway's offer), it is a stream new to the SDK, announced
    /// once after onReconnected with the details of THAT answer, never as recovered.
    func test_R124_R49_aFailedAttemptsNeverAnnouncedStreamIsNotListedAndALaterOfferIsNewWithItsOwnDetails() async throws {
        let laterDetails = TrackMetadata(from: "+15550000009", fromType: "phoneNumber", autoAccepted: true, tags: "call-9-later")
        let h = try await heldStreamThroughAFailedAttempt(restoredLater: [
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered-2", mid: "0"),
            RestoredStream(streamId: "call-9", trackId: "track-9-recovered", mid: "1", metadata: laterDetails),
        ])

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        let back = await h.advanceUntil(step: pause) { h.state == .connected && h.reconnectedCount == 1 }
        XCTAssertTrue(back)
        await waitFor("call-9 announced") { h.events.available.contains(where: { $0.streamId == "call-9" }) }

        XCTAssertEqual(h.connectAttempts, [nil, 1, 2])
        XCTAssertEqual(
            h.sig.recoverSessionCalls.last?.subscribeStreams,
            [RecoverSessionSubscribeStream(streamId: "call-1", mid: "0")],
            "only the stream held at the loss; the failed attempt's stream is not listed"
        )
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1", "reconnected", "SA:call-9"])
        let call9 = h.events.available.last(where: { $0.streamId == "call-9" })
        XCTAssertEqual(call9?.from, laterDetails.from, "the details of the answer that offered it")
        XCTAssertEqual(call9?.tags, laterDetails.tags)
        XCTAssertEqual(call9?.autoAccepted, laterDetails.autoAccepted)
        XCTAssertEqual(call9?.mediaStream.audioTracks.map { $0.trackId }, ["track-9-recovered"])
    }

    /// A stream that became new during a failed attempt and was never announced is not listed in
    /// the next attempt's subscribeStreams, and when that attempt does not offer it again it gets
    /// nothing: no onStreamAvailable and no onStreamUnavailable.
    func test_R124_R49_aFailedAttemptsNeverAnnouncedStreamIsNotListedInTheNextAttempt() async throws {
        let h = try await heldStreamThroughAFailedAttempt(restoredLater: [
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered-2", mid: "0"),
        ])

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        let back = await h.advanceUntil(step: pause) { h.state == .connected && h.reconnectedCount == 1 }
        XCTAssertTrue(back)
        let announced = await eventually(timeout: 0.3) { h.events.available.contains(where: { $0.streamId == "call-9" }) }

        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [1, 2])
        XCTAssertEqual(h.sig.recoverSessionCalls.first?.subscribeStreams, [RecoverSessionSubscribeStream(streamId: "call-1", mid: "0")])
        XCTAssertEqual(
            h.sig.recoverSessionCalls.last?.subscribeStreams,
            [RecoverSessionSubscribeStream(streamId: "call-1", mid: "0")],
            "the streams held, captured at the loss: call-9 is not listed"
        )
        XCTAssertFalse(announced)
        XCTAssertFalse(h.events.unavailable.contains("call-9"))
        XCTAssertFalse(h.sut.callStreams.contains("call-9"))
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1", "reconnected"])
    }

    /// (i) A call offered on the recovery socket during the rebuild (R-100): its offer is applied
    /// and answered when it arrives, and only its announcement waits. An action from inside the
    /// held onStreamAvailable is sent.
    func test_R124_R100_batchThenReconnectedThenTheCallOfferedDuringTheRebuild() async throws {
        let h = try await harness(options: RtcOptions(autoAccept: false))
        let survivor = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.startCall(streamId: "call-3", trackId: "track-3", mid: "1")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.pcm.holdSubscribeIce = true
        let pcm = h.pcm
        let details = call2Details
        pcm.onHandleSubscribeSdpOffer = { [weak pcm] in
            pcm?.deliverRemoteStream(streamId: "call-2", trackId: "track-2", metadata: details)
        }
        let sut = h.sut
        let events = h.events
        sut.onStreamAvailable = { stream in
            events.streamAvailable(stream)
            if stream.streamId == "call-2" {
                Task {
                    try? await sut.acceptStream()
                }
            }
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("rebuild waiting for the new peers") { h.pcm.isSubscribeIcePending }
        let answersBefore = subscribeAnswers(h)
        try gatewaySubscribeOffer(h, revision: 2)
        await waitFor("the offer applied and answered at once") { self.subscribeAnswers(h) == answersBefore + 1 }
        await waitFor("call-2 held by the SDK") { h.sut.callStreams.contains("call-2") }
        XCTAssertFalse(h.events.available.contains(where: { $0.streamId == "call-2" }), "not announced while recovering")

        h.pcm.releaseSubscribeIce()
        await waitFor("call-2 announced") { h.events.available.contains(where: { $0.streamId == "call-2" }) }

        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-3", "SR:call-1", "reconnected", "SA:call-2"])
        XCTAssertEqual(h.events.recovered.first?.stream, survivor)
        let call2 = h.events.available.last(where: { $0.streamId == "call-2" })
        XCTAssertEqual(call2?.from, call2Details.from)
        XCTAssertEqual(call2?.tags, call2Details.tags)
        await waitFor("the accept made inside onStreamAvailable sent") { h.sig.acceptStreamCallCount == 1 }
    }

    /// (ii) A new stream id presented by the recovery's own answer (R-26).
    func test_R124_R26_batchThenReconnectedThenTheNewStreamOfTheRecoveryAnswer() async throws {
        let h = try await harness(options: RtcOptions(autoAccept: false))
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-3", trackId: "track-3", mid: "1")
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-9", trackId: "track-9", mid: "2"),
        ])

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("call-9 announced") { h.events.available.contains(where: { $0.streamId == "call-9" }) }

        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-3", "SR:call-1", "reconnected", "SA:call-9"])
    }

    /// (iii) A call in the setup answer's offer after method-not-found (R-43, R-119).
    func test_R124_R43_batchThenReconnectedThenTheCallOfTheSetupAnswer() async throws {
        let h = try await harness(options: RtcOptions(autoAccept: false))
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-3", trackId: "track-3", mid: "1")
        h.sig.setMediaPreferencesResult = Self.setupWithOffers
        h.sig.recoverSessionScript = { params in
            if params.attempt == 1 {
                throw Self.methodNotFound
            }
            return RecoveryHarness.recoveredResult()
        }
        h.gatewayRestores([RestoredStream(streamId: "call-9", trackId: "track-9", mid: "0")])

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("call-9 announced") { h.events.available.contains(where: { $0.streamId == "call-9" }) }

        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-1", "SU:call-3", "reconnected", "SA:call-9"])
    }

    /// A call offered while the published streams are offered again: the recovery has not
    /// completed yet, so its announcement waits for onReconnected.
    func test_R124_callOfferedDuringTheRepublishIsAnnouncedAfterReconnected() async throws {
        let h = try await harness()
        try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let pcm = h.pcm
        let record = h.sig.onCall
        let delivered = LockedBox(false)
        h.sig.onCall = { call in
            record?(call)
            guard call == "offerSdp(publish)", !delivered.value else {
                return
            }
            delivered.value = true
            pcm.onStreamAvailable?(pcm.makeDeliveredStream(streamId: "call-2", trackId: "track-2"), [.audio], nil)
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("call-2 announced") { h.events.available.contains(where: { $0.streamId == "call-2" }) }

        XCTAssertTrue(delivered.value, "call-2 arrived during the republish")
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1", "reconnected", "SA:call-2"])
    }

    /// A call offered during the rebuild whose stream ends before the recovery completes: never
    /// announced, and no onStreamUnavailable for a stream the application was never shown.
    func test_R124_R100_callOfferedDuringTheRebuildThatEndsFirstIsNeverAnnounced() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.pcm.holdSubscribeIce = true
        let pcm = h.pcm
        pcm.onHandleSubscribeSdpOffer = { [weak pcm] in
            pcm?.deliverRemoteStream(streamId: "call-2", trackId: "track-2")
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("rebuild waiting for the new peers") { h.pcm.isSubscribeIcePending }
        try gatewaySubscribeOffer(h, revision: 2)
        await waitFor("call-2 held by the SDK") { h.sut.callStreams.contains("call-2") }
        // The gateway's next offer removes call-2, before the recovery completes
        await onMainQueue {
            pcm.onStreamUnavailable?("call-2")
        }

        h.pcm.releaseSubscribeIce()
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }
        let announced = await eventually(timeout: 0.5) { h.events.available.contains(where: { $0.streamId == "call-2" }) }

        XCTAssertFalse(announced, "a stream that ended before the recovery completed is never announced")
        XCTAssertFalse(h.events.unavailable.contains("call-2"), "and gets no onStreamUnavailable")
        XCTAssertFalse(h.sut.callStreams.contains("call-2"))
        await waitFor("onReconnected") { h.reconnectedCount == 1 }
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1", "reconnected"])
    }

    /// The recovery's own offer brings call-1 back, and the gateway's next offer, applied before
    /// the recovery completes, removes call-1 (it ended during the outage) and adds call-2 (offered
    /// during the outage). call-1 gets onStreamUnavailable, not onStreamRecovered, and call-2 is
    /// announced after onReconnected with its details (R-100 (b), R-124, R-24).
    func test_R100b_R124_R24_callBroughtBackThenRemovedBeforeTheRecoveryCompletesIsReportedEnded() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.pcm.holdSubscribeIce = true
        let pcm = h.pcm
        let call2Details = TrackMetadata(from: "+15550000002", fromType: "phoneNumber", autoAccepted: true, tags: "call-2")
        pcm.onHandleSubscribeSdpOffer = { [weak pcm] in
            // What the subscribe peer reports for that offer, on the main queue
            DispatchQueue.main.async {
                pcm?.onStreamUnavailable?("call-1")
            }
            pcm?.deliverRemoteStream(streamId: "call-2", trackId: "track-2", metadata: call2Details)
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("rebuild waiting for the new peers") { h.pcm.isSubscribeIcePending }
        await waitFor("call-1 brought back by the recovery's offer") {
            h.sut.callStreams.heldTrackIds()["call-1"] == "track-1-recovered"
        }
        try gatewaySubscribeOffer(h, revision: 2)
        await waitFor("the gateway's offer applied") { h.pcm.handleSubscribeSdpOfferCallCount == 1 }
        h.pcm.releaseSubscribeIce()
        await waitFor("session back") {
            h.state == .connected && h.reconnectedCount == 1 && h.events.available.contains(where: { $0.streamId == "call-2" })
        }

        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-1", "reconnected", "SA:call-2"])
        XCTAssertEqual(h.events.recovered.count, 0, "no onStreamRecovered for a call that ended")
        XCTAssertFalse(h.sut.callStreams.contains("call-1"), "call-1 is no longer held")
        let call2 = h.events.available.last(where: { $0.streamId == "call-2" })
        XCTAssertEqual(call2?.from, call2Details.from)
        XCTAssertEqual(call2?.autoAccepted, true)
    }

    // MARK: - R-125: a further loss, before or after the recovery completes

    /// (a) A loss during the republish, before the recovery completes (R-49): part of the same
    /// recovery. No second onReconnecting, nothing reported for the interrupted completion, and
    /// one batch then onReconnected when the next attempt completes.
    func test_R125a_R49_lossDuringTheRepublishIsPartOfTheSameRecovery() async throws {
        let h = try await harness()
        try await h.publish()
        let original = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.startCall(streamId: "call-3", trackId: "track-3", mid: "1")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let fired = LockedBox(false)
        let sig = h.sig
        sig.offerSdpScript = { [weak sig] in
            if !fired.value {
                fired.value = true
                sig?.triggerEvent("close", data: closeData())
            }
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("session back after the second attempt") {
            h.state == .connected && h.reconnectedCount == 1 && h.connectAttempts.count == 3
        }
        let more = await eventually(timeout: 0.3) { h.reconnectedCount > 1 || h.events.recovered.count > 1 }

        XCTAssertFalse(more)
        XCTAssertTrue(fired.value, "the loss arrived during the republish")
        XCTAssertEqual(h.connectAttempts, [nil, 1, 2])
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-3", "SR:call-1", "reconnected"])
        // Against the stream as it was at the original loss
        XCTAssertEqual(h.events.recovered.first?.stream, original)
        XCTAssertEqual(h.events.recovered.first?.trackIds, ["track-1": "track-1-recovered"])
        XCTAssertEqual(h.events.errors, [])
    }

    /// (b) A loss after onReconnected (R-50): a new recovery with its own pair.
    func test_R125b_R50_lossAfterReconnectedIsANewRecoveryWithItsOwnPair() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("first recovery") { h.state == .connected && h.reconnectedCount == 1 }
        h.loseConnection()
        await waitFor("second recovery") { h.state == .connected && h.reconnectedCount == 2 }

        XCTAssertEqual(h.connectAttempts, [nil, 1, 2])
        XCTAssertEqual(
            h.appCallbacks(since: lossIndex),
            ["reconnecting", "SR:call-1", "reconnected", "reconnecting", "SR:call-1", "reconnected"]
        )
    }

    /// (b) A loss from inside the completion batch: the recovery has completed, so it is a new
    /// recovery; its onReconnecting comes after the first recovery's onReconnected, never before.
    func test_R125b_lossFromInsideTheCompletionBatchIsANewRecoveryAnnouncedAfterReconnected() async throws {
        let h = try await harness()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let events = h.events
        let lostOnce = LockedBox(false)
        h.sut.onStreamRecovered = { event in
            events.streamRecovered(event)
            if !lostOnce.value {
                lostOnce.value = true
                h.loseConnection()
            }
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("second recovery") { h.state == .connected && h.reconnectedCount == 2 }

        XCTAssertEqual(h.connectAttempts, [nil, 1, 2])
        XCTAssertEqual(
            h.appCallbacks(since: lossIndex),
            ["reconnecting", "SR:call-1", "reconnected", "reconnecting", "SR:call-1", "reconnected"]
        )
    }
}

// MARK: - Recording the session callbacks

extension RecoveryHarness {
    /// Records `onReconnecting` and `onReconnected` in the timeline as "reconnecting" and
    /// "reconnected". Not set by default, so the timelines of the other recovery tests are
    /// unchanged.
    func recordReconnectCallbacks() {
        let events = self.events
        sut.onReconnecting = {
            events.record("reconnecting")
        }
        sut.onReconnected = {
            events.record("reconnected")
        }
    }

    var reconnectingCount: Int {
        return events.timeline.filter { $0 == "reconnecting" }.count
    }

    var reconnectedCount: Int {
        return events.timeline.filter { $0 == "reconnected" }.count
    }
}
