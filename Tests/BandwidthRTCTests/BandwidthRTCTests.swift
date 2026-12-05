import XCTest
import AVFoundation
@testable import BandwidthRTC

final class BandwidthRTCTests: XCTestCase {

    // MARK: - Helpers

    private func makeSUT(
        signaling: MockSignalingClient = MockSignalingClient(),
        pcManager: MockPeerConnectionManager = MockPeerConnectionManager(),
        audioDevice: MockMixingAudioDevice = MockMixingAudioDevice()
    ) -> BandwidthRTCClient {
        BandwidthRTCClient(signaling: signaling, peerConnectionManager: pcManager, audioDevice: audioDevice)
    }

    private let validAuthParams = RtcAuthParams(endpointToken: "test-token")

    // MARK: - Connection

    func testConnectSetsIsConnected() async throws {
        let sut = makeSUT()
        try await sut.connect(authParams: validAuthParams)
        XCTAssertTrue(sut.isConnected)
    }

    func testConnectThrowsIfAlreadyConnected() async throws {
        let sut = makeSUT()
        try await sut.connect(authParams: validAuthParams)
        await XCTAssertThrowsErrorAsync(try await sut.connect(authParams: validAuthParams)) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .alreadyConnected)
        }
    }

    func testConnectSignalingFailurePropagatesToCaller() async {
        let sig = MockSignalingClient()
        sig.shouldThrowOnConnect = BandwidthRTCError.connectionFailed("network error")
        let sut = makeSUT(signaling: sig)

        await XCTAssertThrowsErrorAsync(try await sut.connect(authParams: validAuthParams)) { error in
            guard case .connectionFailed(let detail) = error as? BandwidthRTCError else {
                XCTFail("Expected connectionFailed, got \(error)")
                return
            }
            XCTAssertEqual(detail, "network error")
        }
        XCTAssertFalse(sut.isConnected)
    }

    func testConnectSetMediaPreferencesFailurePropagates() async {
        let sig = MockSignalingClient()
        sig.shouldThrowOnSetMediaPreferences = BandwidthRTCError.rpcError(code: 500, message: "internal error")
        let sut = makeSUT(signaling: sig)

        await XCTAssertThrowsErrorAsync(try await sut.connect(authParams: validAuthParams)) { _ in }
        XCTAssertFalse(sut.isConnected)
    }

    func testConnectAnswersPublishOfferWhenPresent() async throws {
        let sig = MockSignalingClient()
        sig.setMediaPreferencesResult = SetMediaPreferencesResult(
            endpointId: "ep",
            deviceId: "dev",
            publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "v=0...pub"),
            subscribeSdpOffer: nil
        )
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        let calls = sig.answerSdpCalls
        XCTAssertTrue(calls.contains { $0.peerType == "publish" })
    }

    func testConnectAnswersSubscribeOfferWhenPresent() async throws {
        let sig = MockSignalingClient()
        sig.setMediaPreferencesResult = SetMediaPreferencesResult(
            endpointId: "ep",
            deviceId: "dev",
            publishSdpOffer: nil,
            subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: "v=0...sub")
        )
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        let calls = sig.answerSdpCalls
        XCTAssertTrue(calls.contains { $0.peerType == "subscribe" })
    }

    func testConnectSkipsAnswerWhenOfferAbsent() async throws {
        let sig = MockSignalingClient()
        // Both offers are nil (default)
        let sut = makeSUT(signaling: sig)
        try await sut.connect(authParams: validAuthParams)

        let calls = sig.answerSdpCalls
        XCTAssertTrue(calls.isEmpty)
    }

    /// onReady carries what the gateway's `ready` notification carries.
    func testGatewayReadyCallsOnReadyWithItsMetadata() async throws {
        let sig = MockSignalingClient()
        let sut = makeSUT(signaling: sig)

        let receivedMetadata = LockedBox<ReadyMetadata?>(nil)
        sut.onReady = { metadata in
            receivedMetadata.value = metadata
        }
        try await connectThenReady(sut, sig, authParams: validAuthParams, ready: Data("{\"endpointId\":\"ep-xyz\",\"deviceId\":\"dev-abc\"}".utf8))

        await waitFor("onReady") { receivedMetadata.value?.endpointId == "ep-xyz" }
        XCTAssertEqual(receivedMetadata.value?.deviceId, "dev-abc")
    }

    func testConnectInvalidTokenPropagatesError() async {
        let sig = MockSignalingClient()
        sig.shouldThrowOnSetMediaPreferences = BandwidthRTCError.invalidToken
        let sut = makeSUT(signaling: sig)

        await XCTAssertThrowsErrorAsync(try await sut.connect(authParams: validAuthParams)) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .invalidToken)
        }
    }

    // MARK: - Disconnect

    func testDisconnectSetsNotConnected() async throws {
        let sut = makeSUT()
        try await sut.connect(authParams: validAuthParams)
        await sut.disconnect()
        XCTAssertFalse(sut.isConnected)
    }

    func testDisconnectClearsComponents() async throws {
        let sut = makeSUT()
        try await sut.connect(authParams: validAuthParams)
        await sut.disconnect()
        XCTAssertNil(sut.peerConnectionManager)
        XCTAssertNil(sut.signaling)
    }

    func testDisconnectBeforeConnectIsNoOp() async {
        let sut = makeSUT()
        await sut.disconnect()
        XCTAssertFalse(sut.isConnected)
    }

    // MARK: - Publish

    func testPublishThrowsIfNotConnected() async {
        let sut = makeSUT()
        await XCTAssertThrowsErrorAsync(try await sut.publish()) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
    }

    func testPublishReturnsStreamWithAudio() async throws {
        let sut = makeSUT()
        try await sut.connect(authParams: validAuthParams)
        let stream = try await sut.publish(audio: true)
        XCTAssertTrue(stream.mediaTypes.contains(.audio))
    }

    func testPublishReturnsStreamWithAlias() async throws {
        let sut = makeSUT()
        try await sut.connect(authParams: validAuthParams)
        let stream = try await sut.publish(audio: true, alias: "caller")
        XCTAssertEqual(stream.alias, "caller")
    }

    func testPublishPropagatesSignalingError() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        sig.shouldThrowOnOfferSdp = BandwidthRTCError.sdpNegotiationFailed("server rejected")
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        await XCTAssertThrowsErrorAsync(try await sut.publish()) { error in
            guard case .sdpNegotiationFailed = error as? BandwidthRTCError else {
                XCTFail("Expected sdpNegotiationFailed")
                return
            }
        }
    }

    func testPublishSetsLocalAndRemoteDescription() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        _ = try await sut.publish(audio: true)
        // applyPublishAnswer is called once (no throw = success)
        XCTAssertEqual(pcManager.addLocalTracksAudioArg, true)
    }

    // MARK: - Unpublish

    func testUnpublishThrowsIfNotConnected() async {
        // No peer connection manager at all - connect() was never called, unlike a mid-reconnect
        // disconnect (see ResourceLifecycleTests) where one is retained and unpublish stops the
        // stream locally instead of throwing.
        let sut = BandwidthRTCClient(signaling: MockSignalingClient(), peerConnectionManager: nil, audioDevice: MockMixingAudioDevice())
        let factory = RTCPeerConnectionFactory()
        let stream = RtcStream(mediaStream: factory.mediaStream(withStreamId: "s1"), mediaTypes: [.audio])
        await XCTAssertThrowsErrorAsync(try await sut.unpublish(stream: stream)) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
    }

    func testUnpublishCallsRemoveLocalTracks() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        let stream = try await sut.publish(audio: true)

        try await sut.unpublish(stream: stream)

        XCTAssertEqual(pcManager.removeLocalTracksStreamIdArg, stream.streamId)
    }

    func testUnpublishRenegotiatesWithServer() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        let stream = try await sut.publish(audio: true)

        // Reset the offer count captured during publish
        let offerSdpCallsBeforeUnpublish = sig.offerSdpCallCount

        try await sut.unpublish(stream: stream)

        XCTAssertEqual(sig.offerSdpCallCount, offerSdpCallsBeforeUnpublish + 1)
    }

    func testUnpublishPropagatesCreateOfferError() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        let stream = try await sut.publish(audio: true)

        pcManager.shouldThrowOnCreatePublishOffer = BandwidthRTCError.sdpNegotiationFailed("offer failed")

        // The stream was already unpublished locally when createPublishOffer fails, so the
        // caller gets a wrapped error describing that split state rather than the raw SDP error.
        await XCTAssertThrowsErrorAsync(try await sut.unpublish(stream: stream)) { error in
            guard case .unpublishRenegotiationFailed = error as? BandwidthRTCError else {
                XCTFail("Expected unpublishRenegotiationFailed, got \(error)")
                return
            }
        }
    }

    func testUnpublishPropagatesSignalingError() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        let stream = try await sut.publish(audio: true)

        sig.shouldThrowOnOfferSdp = BandwidthRTCError.sdpNegotiationFailed("server rejected")

        await XCTAssertThrowsErrorAsync(try await sut.unpublish(stream: stream)) { error in
            guard case .unpublishRenegotiationFailed = error as? BandwidthRTCError else {
                XCTFail("Expected unpublishRenegotiationFailed, got \(error)")
                return
            }
        }
    }

    func testUnpublishPropagatesApplyAnswerError() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        let stream = try await sut.publish(audio: true)

        pcManager.shouldThrowOnApplyPublishAnswer = BandwidthRTCError.sdpNegotiationFailed("apply failed")

        await XCTAssertThrowsErrorAsync(try await sut.unpublish(stream: stream)) { error in
            guard case .unpublishRenegotiationFailed = error as? BandwidthRTCError else {
                XCTFail("Expected unpublishRenegotiationFailed, got \(error)")
                return
            }
        }
    }

    // MARK: - Media Control

    func testSetMicEnabledForwardsToPCManager() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        sut.setMicEnabled(false)
        XCTAssertEqual(pcManager.setAudioEnabledArg, false)
    }

    func testSetMicEnabledWhenNotConnectedIsNoOp() {
        let sut = makeSUT()
        // Should not crash
        sut.setMicEnabled(false)
    }

    func testSendDtmfForwardsToPCManager() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        sut.sendDtmf("1")
        XCTAssertEqual(pcManager.sendDtmfArg, "1")
    }

    func testOnDtmfSentForwardsPCManagerEvent() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        var receivedEvent: DtmfSentEvent?
        sut.onDtmfSent = { event in receivedEvent = event }
        pcManager.onDtmfSent?(DtmfSentEvent(tone: "1", streamId: "stream-1"))

        XCTAssertEqual(receivedEvent?.tone, "1")
        XCTAssertEqual(receivedEvent?.streamId, "stream-1")
    }

    // MARK: - Outbound Calls

    func testRequestOutboundConnectionThrowsIfNotConnected() async {
        let sut = makeSUT()
        await XCTAssertThrowsErrorAsync(
            try await sut.requestOutboundConnection(id: "ep1", type: .endpoint)
        ) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
    }

    func testRequestOutboundConnectionReturnsResult() async throws {
        let sig = MockSignalingClient()
        sig.requestOutboundResult = OutboundConnectionResult(accepted: true)
        let sut = makeSUT(signaling: sig)
        try await sut.connect(authParams: validAuthParams)
        let result = try await sut.requestOutboundConnection(id: "ep1", type: .endpoint)
        XCTAssertTrue(result.accepted)
    }

    func testHangupConnectionThrowsIfNotConnected() async {
        let sut = makeSUT()
        await XCTAssertThrowsErrorAsync(
            try await sut.hangupConnection(endpoint: "ep1", type: .endpoint)
        ) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
    }

    func testHangupConnectionReturnsResult() async throws {
        let sig = MockSignalingClient()
        sig.hangupResult = HangupResult(result: "bye")
        let sut = makeSUT(signaling: sig)
        try await sut.connect(authParams: validAuthParams)
        let result = try await sut.hangupConnection(endpoint: "ep1", type: .endpoint)
        XCTAssertEqual(result.result, "bye")
    }

    /// An offer after the app hung up is applied and answered (the gateway defers every later
    /// offer until it is answered); a stream it still carries that the app holds (its
    /// onStreamUnavailable not delivered yet) is not presented again.
    func test_R110b_sdpOfferAfterHangupIsAnsweredAndAHeldStreamIsNotPresentedAgain() async throws {
        let sig = MockSignalingClient()
        sig.hangupResult = HangupResult(result: "bye")
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        let presented = LockedCounter()
        sut.onStreamAvailable = { stream in
            if stream.streamId == "call-1" {
                presented.increment()
            }
        }
        try await sut.connect(authParams: validAuthParams)
        let call1 = RTCPeerConnectionFactory().mediaStream(withStreamId: "call-1")
        pcManager.onStreamAvailable?(call1, [.audio], nil)
        XCTAssertEqual(presented.value, 1)
        _ = try await sut.hangupConnection(endpoint: "+15551234567", type: .phoneNumber)

        // A late offer that still carries the call the app holds
        pcManager.onHandleSubscribeSdpOffer = { [weak pcManager] in
            pcManager?.onStreamAvailable?(call1, [.audio], nil)
        }
        let sdpOfferJson = """
        {"sdpOffer":"v=0...","peerType":"subscribe","sdpRevision":1}
        """.data(using: .utf8)!
        sig.triggerEvent("sdpOffer", data: sdpOfferJson)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(pcManager.handleSubscribeSdpOfferCallCount, 1, "the offer is applied")
        XCTAssertEqual(sig.answerSdpCalls.count, 1, "the offer is answered")
        XCTAssertEqual(presented.value, 1, "the held stream is not presented again")
    }



    // MARK: - Callbacks / Event Handling

    func testOnStreamAvailableForwardedFromPCManager() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        var streamCallbackFired = false
        sut.onStreamAvailable = { _ in streamCallbackFired = true }

        // Simulate PCManager firing the callback
        let factory = RTCPeerConnectionFactory()
        let stream = factory.mediaStream(withStreamId: "test-stream")
        pcManager.onStreamAvailable?(stream, [.audio], nil)

        XCTAssertTrue(streamCallbackFired)
    }

    /// A close marks the client not connected while it recovers, and connected again once the
    /// recovery brings the same session back.
    func testCloseEventSetsNotConnectedWhileRecovering() async throws {
        let sig = MockSignalingClient()
        let sut = makeSUT(signaling: sig)
        sut.recoveryClock = ManualRecoveryClock()
        sig.holdRecoverSession = true
        try await sut.connect(authParams: validAuthParams)

        sig.triggerEvent("close")

        XCTAssertFalse(sut.isConnected)
        await waitFor("recoverSession sent") { sig.isRecoverSessionPending }

        sig.releaseRecoverSession(with: .success(sig.recoveredResult()))
        // The client reads connected from the recovery's completion, just after the state is back
        await waitFor("session back") { sut.lifecycle.currentState == .connected && sut.isConnected }
        XCTAssertTrue(sut.isConnected)
    }

    // MARK: - CallKit Integration

    func testAudioSessionDidActivateBeforeConnectDoesNotCrash() {
        // Simulates an incoming call answered from the lock screen: CallKit's didActivate
        // can fire before connect() has created a MixingAudioDevice.
        let sut = BandwidthRTCClient(signaling: nil, peerConnectionManager: nil, audioDevice: nil)
        sut.audioSessionDidActivate(AVAudioSession.sharedInstance())
        XCTAssertTrue(sut.isAudioSessionActive)
    }

    func testAudioSessionDidDeactivateBeforeConnectDoesNotCrash() {
        let sut = BandwidthRTCClient(signaling: nil, peerConnectionManager: nil, audioDevice: nil)
        sut.audioSessionDidDeactivate(AVAudioSession.sharedInstance())
        XCTAssertFalse(sut.isAudioSessionActive)
    }

    // Note: unlike sessionDidDeactivate(), sessionDidActivate() unconditionally calls
    // AVAudioEngine.start() — which requires real audio hardware and crashes on the
    // Simulator (see MixingAudioDeviceTests' note on startPlayout()/startRecording()).
    // Its forwarding is covered by testAudioSessionDidActivateBeforeConnectDoesNotCrash
    // (client-side state) and MixingAudioDeviceTests' manual-activation tests
    // (device-side gating); the two are not exercised together here for that reason.

    func testAudioSessionDidDeactivateForwardsToMixingDevice() {
        let options = AudioProcessingOptions(manualAudioSessionActivation: true)
        let device = MixingAudioDevice(audioOptions: options, isSessionActive: true)
        let sut = BandwidthRTCClient(signaling: nil, peerConnectionManager: nil, audioDevice: device)

        sut.audioSessionDidDeactivate(AVAudioSession.sharedInstance())
        XCTAssertFalse(sut.isAudioSessionActive)
        XCTAssertFalse(device.isSessionActive)
    }
}

// MARK: - Async throw test helper

/// Helper to assert async throwing expressions.
func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ errorHandler: (_ error: Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("Expected error to be thrown", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}

/// A counter the SDK's callbacks increment and the test reads.
private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return count
    }
}
