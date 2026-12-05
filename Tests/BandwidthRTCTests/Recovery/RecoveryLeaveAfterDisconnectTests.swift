import XCTest
import WebRTC
@testable import BandwidthRTC

/// disconnect() during a recovery, and what the recovery request carries (catalogue rows R-66,
/// R-114, R-115 and R-116).
///
/// disconnect() during a recovery returns at once and nothing more reaches the application. The
/// recovery attempts go on quietly, with the same device id and a pause apart, inside what is left
/// of the window, only to deliver the leave: the first attempt whose recoverSession is answered
/// recovered sends the leave on that socket and closes it, with no rebuild of the peers. A new
/// connect() by the application while the leave is still owed stops those attempts at once and
/// starts a new session.
///
/// Every recoverSession carries the `autoAccept` this session's setMediaPreferences carried.
final class RecoveryLeaveAfterDisconnectTests: XCTestCase {

    // MARK: - Helpers

    private var window: TimeInterval {
        return RecoveryHarness.defaultRecoveryWindow
    }

    private var pause: TimeInterval {
        return RecoveryHarness.defaultAttemptInterval
    }

    /// In calls with two remote streams and one published stream.
    private func inTwoCallsPublishing(options: RtcOptions? = nil) async throws -> RecoveryHarness {
        let h = RecoveryHarness()
        try await h.connect(options: options)
        try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        return h
    }

    /// Polls for `timeout` and returns whether `condition` ever held. Used to check that something
    /// does NOT happen: a pass waits the whole timeout, and anything that does happen shows up long
    /// before it ends.
    private func happensWithin(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        return await eventually(timeout: timeout, condition)
    }

    /// The gateway's subscribe `sdpOffer` notification for a new call, call-9.
    private func gatewayOfferForANewCall(_ h: RecoveryHarness) {
        let json = "{\"peerType\":\"subscribe\",\"sdpOffer\":\"gateway-subscribe-offer-2\",\"sdpRevision\":2,\"trackMetadata\":{\"track-9\":{\"from\":\"+15550000009\",\"fromType\":\"phoneNumber\",\"autoAccepted\":true}}}"
        h.sig.triggerEvent("sdpOffer", data: Data(json.utf8))
    }

    // MARK: - R-66, R-115 (a): the leave delivered on a later attempt

    func test_R66_R115a_leaveDeliveredOnALaterAttemptAndNothingReported() async throws {
        let h = try await inTwoCallsPublishing()
        let idBefore = h.sut.uniqueId
        // Attempts 1 and 2 are refused; attempt 3 is admitted and recovered
        h.connectPolicy.set { attempt in
            guard let attempt, attempt < 3 else {
                return nil
            }
            return refusedConnect
        }
        h.loseConnection()
        await waitFor("pausing after attempt 1") { h.recoveryConnects.count == 1 && h.hasSleeperDue(within: self.pause) }
        let beforeDisconnect = h.events.timeline.count
        let answersBefore = h.sig.answerSdpCalls.count
        let offersBefore = h.sig.offerSdpCallCount
        let replacementsBefore = h.pcm.beginPeerReplacementCallCount

        await h.sut.disconnect()
        XCTAssertFalse(h.sut.isConnected)
        let delivered = await h.advanceUntil(step: pause) { h.leavesSent == 1 }
        XCTAssertTrue(delivered, "the attempts go on until one delivers the leave")

        XCTAssertEqual(h.recoveryConnects, [
            ConnectRecord(attempt: 1, at: 0),
            ConnectRecord(attempt: 2, at: pause),
            ConnectRecord(attempt: 3, at: 2 * pause),
        ], "the same pacing as before disconnect()")
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [3])
        XCTAssertEqual(h.signalingCalls(afterFirst: "sig:recoverSession(3)").first, "sig:disconnect", "the leave on that socket")
        XCTAssertEqual(h.sig.answerSdpCalls.count, answersBefore, "no rebuild: no answerSdp")
        XCTAssertEqual(h.sig.offerSdpCallCount, offersBefore, "no rebuild: no offerSdp")
        XCTAssertEqual(h.pcm.beginPeerReplacementCallCount, replacementsBefore, "no new peers")
        XCTAssertEqual(h.sut.uniqueId, idBefore)
        // Nothing after the leave, and nothing reported at any point
        let more = await happensWithin(0.3) { h.connectAttempts.count > 4 || h.leavesSent > 1 }
        XCTAssertFalse(more)
        XCTAssertEqual(h.appCallbacks(since: beforeDisconnect), [], "SA 0 / SU 0 / SR 0, no ready, no error")
        XCTAssertFalse(h.sut.isConnected)
    }

    /// An attempt answered method-not-found while only the leave is owed gets no setup and no
    /// leave: its socket is closed and the attempts stop.
    func test_R66_methodNotFoundWhileOnlyTheLeaveIsOwedGetsNoSetupAndNoLeave() async throws {
        let h = try await inTwoCallsPublishing()
        h.sig.holdRecoverSession = true
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        let beforeDisconnect = h.events.timeline.count
        let answersBefore = h.sig.answerSdpCalls.count
        let offersBefore = h.sig.offerSdpCallCount

        await h.sut.disconnect()
        h.sig.holdRecoverSession = false
        h.sig.releaseRecoverSession(with: .failure(BandwidthRTCError.rpcError(code: -32601, message: "method not found")))
        await waitFor("the attempt's socket closed") { h.signalingCalls(afterFirst: "sig:recoverSession(1)").contains("sig:abandon") }

        XCTAssertEqual(h.signalingCalls(afterFirst: "sig:recoverSession(1)").first, "sig:abandon", "the socket is closed, nothing sent on it")
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 1, "no setup")
        XCTAssertEqual(h.sig.answerSdpCalls.count, answersBefore)
        XCTAssertEqual(h.sig.offerSdpCallCount, offersBefore)
        // The attempts stop, however far the clock moves
        h.clock.advance(by: 1000)
        let more = await happensWithin(0.3) { h.connectAttempts.count > 2 || h.leavesSent > 0 }
        XCTAssertFalse(more, "no further connect and no leave")
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.leavesSent, 0)
        XCTAssertEqual(h.appCallbacks(since: beforeDisconnect), [], "no callback")
        XCTAssertFalse(h.sut.isConnected)
    }

    // MARK: - R-66: disconnect() as the rebuilt session is marked back

    /// disconnect() lands after the recovery has checked for a leave and before it marks the
    /// rebuilt session back (the test seam `beforeSessionMarkedBack` puts it there). The leave is
    /// sent once, and the session ends disconnected: it is not marked back afterwards, and nothing
    /// is reported.
    func test_R66_disconnectAsTheSessionComesBackLeavesOnceAndEndsDisconnected() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let sut = h.sut
        let events = h.events
        let disconnected = LockedBox(false)
        let afterDisconnect = LockedBox(0)
        sut.beforeSessionMarkedBack = {
            guard !disconnected.value else {
                return
            }
            // disconnect() does not need the recovery task, so blocking it here cannot deadlock
            disconnectAndWait(sut)
            afterDisconnect.value = events.timeline.count
            disconnected.value = true
        }

        h.loseConnection()
        await waitFor("disconnect() returned in the window") { disconnected.value }
        await waitFor("the session ended disconnected") { h.state == .idle && !h.sut.isConnected }
        h.clock.advance(by: 1000)
        let more = await eventually(timeout: 0.3) { !h.appCallbacks(since: afterDisconnect.value).isEmpty }

        XCTAssertFalse(more, "nothing reported after disconnect()")
        XCTAssertEqual(h.leavesSent, 1, "the leave sent once")
        XCTAssertEqual(h.state, .idle)
        XCTAssertFalse(h.sut.isConnected)
        XCTAssertEqual(h.connectAttempts, [nil, 1], "no further attempt")
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.errors, [])
    }

    // MARK: - R-115 (c): notifications on the recovery socket before the leave

    func test_R115c_notificationsOnTheRecoverySocketBeforeTheLeaveAreNotForwarded() async throws {
        let h = try await inTwoCallsPublishing()
        h.sig.holdRecoverSession = true
        let pcm = h.pcm
        pcm.onHandleSubscribeSdpOffer = { [weak pcm] in
            pcm?.deliverRemoteStream(streamId: "call-9", trackId: "track-9", metadata: TrackMetadata(from: "+15550000009", autoAccepted: true))
        }
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        let beforeDisconnect = h.events.timeline.count
        let readyBefore = h.events.readyCount

        await h.sut.disconnect()
        // The gateway sends ready, an offer for a new call and a hangup on the recovery socket
        h.sig.triggerEvent("ready", data: Data("{\"endpointId\":\"mock-endpoint\",\"deviceId\":\"mock-device\"}".utf8))
        gatewayOfferForANewCall(h)
        h.sig.triggerEvent("hangup", data: Data("{\"status\":\"completed\",\"message\":\"call ended\"}".utf8))
        let forwarded = await happensWithin(0.3) { !h.appCallbacks(since: beforeDisconnect).isEmpty }
        XCTAssertFalse(forwarded, "nothing forwarded: \(h.appCallbacks(since: beforeDisconnect))")
        XCTAssertEqual(h.leavesSent, 0, "the leave waits for recoverSession's answer")

        // The leave follows as R-66
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("leave sent") { h.leavesSent == 1 }
        let late = await happensWithin(0.3) { !h.appCallbacks(since: beforeDisconnect).isEmpty }
        XCTAssertFalse(late)
        XCTAssertEqual(h.events.readyCount, readyBefore)
        XCTAssertFalse(h.events.available.contains { $0.streamId == "call-9" })
        XCTAssertEqual(h.connectAttempts, [nil, 1])
    }

    // MARK: - R-115 (d): a reserved close ends the background attempts quietly

    /// Attempt 1 is refused and the application leaves in the pause; attempt 2's connect is closed
    /// by the gateway with `closeCode`. No further attempt, no leave, nothing reported.
    private func assertReservedCloseEndsTheBackgroundAttemptsQuietly(closeCode: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        let h = try await inTwoCallsPublishing()
        let sig = h.sig
        h.connectPolicy.set { [weak sig] attempt in
            switch attempt {
            case 1:
                return refusedConnect
            case 2:
                sig?.triggerEvent("close", data: closeData(closeCode: closeCode))
                return refusedConnect
            default:
                return nil
            }
        }
        h.loseConnection()
        await waitFor("pausing after attempt 1", file: file, line: line) { h.recoveryConnects.count == 1 && h.hasSleeperDue(within: self.pause) }
        let beforeDisconnect = h.events.timeline.count

        await h.sut.disconnect()
        let reachedAttempt2 = await h.advanceUntil(step: pause) { h.recoveryConnects.count >= 2 }
        XCTAssertTrue(reachedAttempt2, "the attempts go on after disconnect()", file: file, line: line)

        // No further attempt, however far the clock moves
        h.clock.advance(by: 1000)
        let more = await happensWithin(0.3) { h.recoveryConnects.count > 2 }
        XCTAssertFalse(more, "a reserved close ends the background attempts", file: file, line: line)
        XCTAssertEqual(h.connectAttempts, [nil, 1, 2], file: file, line: line)
        XCTAssertEqual(h.leavesSent, 0, file: file, line: line)
        XCTAssertEqual(h.appCallbacks(since: beforeDisconnect), [], "no streamUnavailable, no error", file: file, line: line)
        XCTAssertFalse(h.sut.isConnected, file: file, line: line)
    }

    func test_R115d_closeCode4401OnABackgroundAttemptEndsTheAttemptsQuietly() async throws {
        try await assertReservedCloseEndsTheBackgroundAttemptsQuietly(closeCode: 4401)
    }

    func test_R115d_closeCode4409OnABackgroundAttemptEndsTheAttemptsQuietly() async throws {
        try await assertReservedCloseEndsTheBackgroundAttemptsQuietly(closeCode: 4409)
    }

    // MARK: - R-114: connect() while the leave is still owed

    private enum LeaveOwed {
        /// In the pause after a refused attempt.
        case inAPause
        /// While an attempt's socket is opening.
        case socketOpening
        /// While an attempt's socket is open and waits for its recoverSession reply.
        case awaitingRecoverSession
    }

    private func assertConnectWhileTheLeaveIsOwedStartsANewSession(_ when: LeaveOwed, file: StaticString = #filePath, line: UInt = #line) async throws {
        let h = try await inTwoCallsPublishing(options: RtcOptions(autoAccept: false))
        let idBefore = h.sut.uniqueId
        switch when {
        case .inAPause:
            h.connectPolicy.set { attempt in
                return attempt == nil ? nil : refusedConnect
            }
        case .socketOpening:
            h.sig.socketOpen = false
            h.sig.holdConnect = { attempt in
                return attempt != nil
            }
        case .awaitingRecoverSession:
            h.sig.holdRecoverSession = true
        }

        h.loseConnection()
        switch when {
        case .inAPause:
            await waitFor("pausing after attempt 1", file: file, line: line) { h.recoveryConnects.count == 1 && h.hasSleeperDue(within: self.pause) }
        case .socketOpening:
            await waitFor("attempt 1's socket opening", file: file, line: line) { h.sig.isConnectPending }
        case .awaitingRecoverSession:
            await waitFor("attempt 1 waiting for its recoverSession reply", file: file, line: line) { h.sig.isRecoverSessionPending }
        }
        let beforeDisconnect = h.events.timeline.count
        await h.sut.disconnect()
        let connectsBefore = h.connectAttempts.count
        let readyBefore = h.events.readyCount

        // The new session's connects are admitted at once; the attempt in flight stays as it is
        h.connectPolicy.set { _ in
            return nil
        }
        h.sig.socketOpen = true
        h.sig.holdConnect = nil
        h.sig.holdRecoverSession = false
        // If the client ever built its own signaling client here, it gets a socket that goes
        // nowhere instead of the network
        h.sut.webSocketFactory = { _ in
            return (MockWebSocket(), nil)
        }
        let outcome = LockedBox<Result<Void, Error>?>(nil)
        let connect = Task {
            do {
                try await h.connect(options: RtcOptions(autoAccept: true))
                outcome.value = .success(())
            } catch {
                outcome.value = .failure(error)
            }
        }
        await waitFor("connect() settled on its own outcome", file: file, line: line) { outcome.value != nil }
        guard case .success = outcome.value else {
            XCTFail("Expected connect() to start a new session, got \(String(describing: outcome.value))", file: file, line: line)
            // Unblock whatever the connect() is waiting on, so the test does not leave it hanging
            h.sig.releaseConnect()
            h.sig.releaseRecoverSession(with: .failure(BandwidthRTCError.webSocketDisconnected))
            connect.cancel()
            return
        }

        // The background attempts stopped at once; the attempt in flight was abandoned
        XCTAssertFalse(h.sig.isConnectPending, "the opening socket was abandoned", file: file, line: line)
        XCTAssertFalse(h.sig.isRecoverSessionPending, "the waiting attempt was abandoned", file: file, line: line)
        XCTAssertEqual(h.leavesSent, 0, "no leave for the old session", file: file, line: line)
        // The first connect of a new session: no recover, the same id, setMediaPreferences
        XCTAssertEqual(Array(h.connectAttempts.dropFirst(connectsBefore)), [nil], file: file, line: line)
        XCTAssertEqual(h.sig.setMediaPreferencesAutoAcceptArgs, [false, true], file: file, line: line)
        XCTAssertEqual(h.sut.uniqueId, idBefore, file: file, line: line)
        XCTAssertTrue(h.sut.isConnected, file: file, line: line)

        // No further attempt of the old session, however far the clock moves
        h.clock.advance(by: 1000)
        let more = await happensWithin(0.3) { h.connectAttempts.count > connectsBefore + 1 }
        XCTAssertFalse(more, "no attempt of the old session after the new connect()", file: file, line: line)

        // ready once, for the new session
        h.sig.triggerEvent("ready", data: Data("{\"endpointId\":\"mock-endpoint\",\"deviceId\":\"mock-device\"}".utf8))
        await waitFor("ready for the new session", file: file, line: line) { h.events.readyCount > readyBefore }
        let again = await happensWithin(0.3) { h.events.readyCount > readyBefore + 1 }
        XCTAssertFalse(again, "ready once for the new session", file: file, line: line)

        // Nothing of the old session reached the application
        XCTAssertEqual(h.appCallbacks(since: beforeDisconnect).filter { $0 != "ready" }, [], file: file, line: line)
        XCTAssertEqual(h.events.unavailable, [], file: file, line: line)
        XCTAssertEqual(h.events.errors, [], file: file, line: line)

        // A later loss of the new session starts at recover=1, presenting none of the old streams
        h.loseConnection()
        await waitFor("the new session's first recovery", file: file, line: line) {
            h.state == .connected && h.connectAttempts.count == connectsBefore + 2
        }
        XCTAssertEqual(h.connectAttempts.last, 1, file: file, line: line)
        XCTAssertEqual(h.sig.recoverSessionCalls.last?.attempt, 1, file: file, line: line)
        XCTAssertEqual(h.sig.recoverSessionCalls.last?.subscribeStreams, [], file: file, line: line)
        XCTAssertEqual(h.events.unavailable, [], file: file, line: line)
        XCTAssertEqual(h.events.errors, [], file: file, line: line)
    }

    func test_R114a_connectInAPauseWhileTheLeaveIsOwedStartsANewSession() async throws {
        try await assertConnectWhileTheLeaveIsOwedStartsANewSession(.inAPause)
    }

    func test_R114b_connectWhileAnAttemptsSocketOpensStartsANewSession() async throws {
        try await assertConnectWhileTheLeaveIsOwedStartsANewSession(.socketOpening)
    }

    func test_R114c_connectWhileAnAttemptWaitsForRecoverSessionStartsANewSession() async throws {
        try await assertConnectWhileTheLeaveIsOwedStartsANewSession(.awaitingRecoverSession)
    }

    /// A valid audio offer from a real peer connection, as the gateway's setup answer carries
    /// one for each peer. `holder` keeps the peer that made it alive until the test closes it.
    private func realAudioOffer(factory: RTCPeerConnectionFactory, holder: LockedBox<[RTCPeerConnection]>) async throws -> String {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let peer = try XCTUnwrap(factory.peerConnection(with: config, constraints: constraints, delegate: nil))
        holder.value.append(peer)
        let transceiverInit = RTCRtpTransceiverInit()
        transceiverInit.direction = .recvOnly
        _ = peer.addTransceiver(of: .audio, init: transceiverInit)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            peer.offer(for: constraints) { sdp, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let sdp else {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed("no offer"))
                    return
                }
                continuation.resume(returning: sdp.sdp)
            }
        }
    }

    /// disconnect() during the recovery released the audio device; the peer connection manager
    /// built on it stayed for the background attempts. A connect() while the leave is still owed
    /// does not reuse that manager: the new session builds a new manager on a new device, which
    /// WebRTC initializes. Real WebRTC objects, no network: the setup answer carries real offers.
    func test_R114_connectAfterTheDeviceWasReleasedBuildsANewManagerOnANewDevice() async throws {
        let oldDevice = MixingAudioDevice()
        let h = RecoveryHarness(audioDevice: oldDevice)
        h.sig.holdRecoverSession = true
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        await h.sut.disconnect()
        XCTAssertNil(h.sut.mixingDevice, "released by disconnect()")

        let factory = RTCPeerConnectionFactory()
        let offerPeers = LockedBox<[RTCPeerConnection]>([])
        defer {
            for peer in offerPeers.value {
                peer.close()
            }
        }
        let publishOffer = try await realAudioOffer(factory: factory, holder: offerPeers)
        let subscribeOffer = try await realAudioOffer(factory: factory, holder: offerPeers)
        h.sig.setMediaPreferencesResult = SetMediaPreferencesResult(
            endpointId: "mock-endpoint",
            deviceId: "mock-device",
            publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: publishOffer),
            subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: subscribeOffer)
        )
        // Manual activation: the new device configures the audio session category but does not
        // activate it on the test machine
        let options = RtcOptions(audioProcessing: AudioProcessingOptions(manualAudioSessionActivation: true))

        try await h.connect(options: options)

        XCTAssertTrue(h.sut.isConnected)
        XCTAssertEqual(h.pcm.cleanupCallCount, 1, "the manager built on the released device is closed")
        XCTAssertFalse(h.sut.peerConnectionManager === h.pcm, "the new session has a new manager")
        let newDevice = try XCTUnwrap(h.sut.mixingDevice, "the new session has an audio device")
        XCTAssertFalse(newDevice === oldDevice, "not the released device")
        let initialized = await eventually { newDevice.isInitialized }
        XCTAssertTrue(initialized, "WebRTC initialized the new device")
        XCTAssertFalse(oldDevice.isInitialized)

        await h.sut.disconnect()
        XCTAssertNil(h.sut.mixingDevice)
    }

    // MARK: - R-116: recoverSession carries the session's autoAccept

    /// Every recorded recoverSession as the JSON object the signaling client sends.
    private func recoverSessionFields(_ h: RecoveryHarness) throws -> [[String: Any]] {
        return try h.sig.recoverSessionCalls.map { params -> [String: Any] in
            let data = try JSONEncoder().encode(params)
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    /// Two recoveries, the first with a refused attempt: every recoverSession carries `autoAccept`
    /// equal to what this session's setMediaPreferences carried, and nothing else joins the request.
    private func assertEveryRecoverSessionCarriesAutoAccept(options: RtcOptions?, expected: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let h = RecoveryHarness()
        try await h.connect(options: options)
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.sig.recoverSessionScript = { params in
            return params.attempt == 1 ? RecoveryHarness.cannotRecoverResult() : RecoveryHarness.recoveredResult()
        }

        h.loseConnection()
        let first = await h.advanceUntil(step: pause) { h.state == .connected && h.sig.recoverSessionCalls.count == 2 }
        XCTAssertTrue(first, file: file, line: line)
        h.loseConnection()
        await waitFor("second recovery", file: file, line: line) { h.state == .connected && h.sig.recoverSessionCalls.count == 3 }

        XCTAssertEqual(h.sig.setMediaPreferencesAutoAcceptArgs, [expected], file: file, line: line)
        let fields = try recoverSessionFields(h)
        XCTAssertEqual(fields.count, 3, file: file, line: line)
        for (index, request) in fields.enumerated() {
            XCTAssertEqual(request["autoAccept"] as? Bool, expected, "recoverSession \(index + 1): autoAccept missing or wrong; keys \(request.keys.sorted())", file: file, line: line)
            XCTAssertEqual(Set(request.keys), ["attempt", "autoAccept", "publishStreamIds", "subscribeStreams"], "nothing else joins the request", file: file, line: line)
        }
    }

    func test_R116_recoverSessionCarriesAutoAcceptFalse() async throws {
        try await assertEveryRecoverSessionCarriesAutoAccept(options: RtcOptions(autoAccept: false), expected: false)
    }

    func test_R116_recoverSessionCarriesAutoAcceptTrue() async throws {
        try await assertEveryRecoverSessionCarriesAutoAccept(options: RtcOptions(autoAccept: true), expected: true)
    }

    /// With no choice made by the application, recoverSession carries what setMediaPreferences
    /// carried for it.
    func test_R116_recoverSessionCarriesTheDefaultAutoAcceptWhenTheAppMadeNoChoice() async throws {
        try await assertEveryRecoverSessionCarriesAutoAccept(options: nil, expected: RtcOptions().autoAccept)
    }
}
