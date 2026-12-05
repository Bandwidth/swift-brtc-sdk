import XCTest
import WebRTC
@testable import BandwidthRTC

/// Tests for concurrency safety, thread-safety of callbacks, and concurrent access patterns.
/// Ensures the SDK behaves deterministically under simultaneous operations.
final class ConcurrencyTests: XCTestCase {

    // MARK: - Helpers

    private func makeSUT(
        signaling: MockSignalingClient = MockSignalingClient(),
        pcManager: MockPeerConnectionManager = MockPeerConnectionManager(),
        audioDevice: MockMixingAudioDevice = MockMixingAudioDevice()
    ) -> BandwidthRTCClient {
        BandwidthRTCClient(signaling: signaling, peerConnectionManager: pcManager, audioDevice: audioDevice)
    }

    private let validAuthParams = RtcAuthParams(endpointToken: "test-token")

    // MARK: - Concurrent Connect Attempts

    func testDoubleConnectSecondCallThrowsAlreadyConnected() async throws {
        let sut = makeSUT()
        try await sut.connect(authParams: validAuthParams)

        // Second connect should throw alreadyConnected
        await XCTAssertThrowsErrorAsync(try await sut.connect(authParams: validAuthParams)) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .alreadyConnected)
        }
    }

    func testConcurrentConnectAndDisconnect() async throws {
        // Verify that concurrent connect and disconnect don't crash
        let sig = MockSignalingClient()
        sig.connectDelayMs = 50
        let sut = makeSUT(signaling: sig)

        let authParams = validAuthParams
        let connectReturned = LockedBox(false)
        let disconnectReturned = LockedBox(false)
        Task {
            try? await sut.connect(authParams: authParams)
            connectReturned.value = true
        }

        // Start disconnect slightly after
        try? await Task.sleep(nanoseconds: 20_000_000)
        Task {
            await sut.disconnect()
            disconnectReturned.value = true
        }

        // Each call must return. The wait is bounded, so a call that never returns fails this
        // test instead of holding up the whole test run.
        await waitFor("connect() returned", timeout: 5) { connectReturned.value }
        await waitFor("disconnect() returned", timeout: 5) { disconnectReturned.value }

        // After both complete, the client should be in a consistent state
        // (either connected or disconnected — no crash)
        // The key assertion is that we didn't crash or deadlock
    }

    func testRapidConnectDisconnectCycles() async throws {
        let sut = makeSUT()
        // Rapidly cycle connect/disconnect 5 times
        for _ in 0..<5 {
            let sig = MockSignalingClient()
            let pcManager = MockPeerConnectionManager()
            let client = makeSUT(signaling: sig, pcManager: pcManager)
            try await client.connect(authParams: validAuthParams)
            XCTAssertTrue(client.isConnected)
            await client.disconnect()
            XCTAssertFalse(client.isConnected)
        }
    }

    // MARK: - Concurrent Publish Operations

    func testPublishAfterDisconnectThrowsNotConnected() async throws {
        let sut = makeSUT()
        try await sut.connect(authParams: validAuthParams)
        await sut.disconnect()

        await XCTAssertThrowsErrorAsync(try await sut.publish()) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
    }

    func testPublishWhileICEWaiting() async throws {
        let pcManager = MockPeerConnectionManager()
        pcManager.waitForIceDelayMs = 100  // Simulate slow ICE
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        // publish() should still succeed after waiting
        let stream = try await sut.publish(audio: true)
        XCTAssertTrue(stream.mediaTypes.contains(.audio))
        XCTAssertEqual(pcManager.waitForPublishIceConnectedCallCount, 1)
    }

    func testPublishWhenICETimesOut() async throws {
        let pcManager = MockPeerConnectionManager()
        pcManager.shouldThrowOnWaitForIce = BandwidthRTCError.publishFailed("ICE connection timed out after 10s")
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        await XCTAssertThrowsErrorAsync(try await sut.publish()) { error in
            guard case .publishFailed = error as? BandwidthRTCError else {
                XCTFail("Expected publishFailed, got \(error)")
                return
            }
        }
    }

    // MARK: - Concurrent Media Control

    func testSetMicEnabledMultipleTimesRapidly() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        // Rapidly toggle mic on/off
        for i in 0..<10 {
            sut.setMicEnabled(i % 2 == 0)
        }

        // Last call was i=9, so enabled = false
        XCTAssertEqual(pcManager.setAudioEnabledArg, false)
        XCTAssertEqual(pcManager.setAudioEnabledCallCount, 10)
    }

    func testSendDtmfMultipleTonesRapidly() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        let tones = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "*", "#"]
        for tone in tones {
            sut.sendDtmf(tone)
        }

        // Last tone should be recorded
        XCTAssertEqual(pcManager.sendDtmfArg, "#")
        XCTAssertEqual(pcManager.sendDtmfCallCount, 12)
    }

    func testMediaControlBeforeConnectDoesNotCrash() {
        let sut = makeSUT()
        // These should be safe no-ops when not connected
        sut.setMicEnabled(true)
        sut.setMicEnabled(false)
        sut.sendDtmf("1")
        // No crash = pass
    }

    // MARK: - Concurrent Callback Delivery

    func testOnStreamAvailableFromMultipleSources() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        var receivedStreamIds: [String] = []
        let lock = NSLock()
        sut.onStreamAvailable = { stream in
            lock.lock()
            receivedStreamIds.append(stream.streamId)
            lock.unlock()
        }

        // Simulate multiple streams arriving
        let factory = RTCPeerConnectionFactory()
        for i in 0..<5 {
            let stream = factory.mediaStream(withStreamId: "stream-\(i)")
            pcManager.onStreamAvailable?(stream, [.audio], nil)
        }

        // All callbacks should fire
        XCTAssertEqual(receivedStreamIds.count, 5)
    }

    func testOnStreamUnavailableCallback() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        var removedIds: [String] = []
        sut.onStreamUnavailable = { id in
            removedIds.append(id)
        }

        // onStreamUnavailable is reported only for a stream the application was given
        let factory = RTCPeerConnectionFactory()
        for streamId in ["stream-1", "stream-2"] {
            pcManager.onStreamAvailable?(factory.mediaStream(withStreamId: streamId), [.audio], nil)
        }
        pcManager.onStreamUnavailable?("stream-1")
        pcManager.onStreamUnavailable?("stream-2")
        pcManager.onStreamUnavailable?("never-announced")

        XCTAssertEqual(removedIds, ["stream-1", "stream-2"])
    }

    // MARK: - Concurrent Event Handling

    func testMultipleEventsDoNotCrash() async throws {
        let sig = MockSignalingClient()
        let sut = makeSUT(signaling: sig)
        try await sut.connect(authParams: validAuthParams)

        // Fire several events rapidly
        sig.triggerEvent("ready", data: "{}".data(using: .utf8)!)
        sig.triggerEvent("established")
        sig.triggerEvent("ready", data: "{}".data(using: .utf8)!)

        // Give events time to process
        try await Task.sleep(nanoseconds: 50_000_000)

        // Still connected, no crash
        XCTAssertTrue(sut.isConnected)
    }

    func testCloseEventDuringActiveCallbacksDoesNotDeadlock() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        sut.recoveryClock = ManualRecoveryClock()
        let readyCount = LockedBox(0)
        sut.onReady = { _ in readyCount.value += 1 }
        try await sut.connect(authParams: validAuthParams)

        // Fire ready then close in quick succession
        sig.triggerEvent("ready", data: "{}".data(using: .utf8)!)
        sig.triggerEvent("close")

        // The close starts a recovery, which the default mocks let succeed
        await waitFor("session recovered") {
            sut.lifecycle.currentState == .connected && sig.recoverSessionCalls.count == 1 && sut.isConnected
        }
        XCTAssertTrue(sut.isConnected)
        // The ready on the established session reached the app; the recovery adds none
        XCTAssertEqual(readyCount.value, 1)
    }

    // MARK: - ICE State Change Callback Safety

    /// A disconnect is usually transient and libwebrtc reconnects by itself: nothing changes.
    func test_R131_subscribeICEDisconnectedChangesNothing() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        var remoteDisconnectedCalled = false
        sut.onRemoteDisconnected = {
            remoteDisconnectedCalled = true
        }

        pcManager.onSubscribingIceConnectionStateChange?(.disconnected)

        XCTAssertFalse(remoteDisconnectedCalled)
        XCTAssertTrue(sut.isConnected)
        XCTAssertTrue(sut.hasActiveCall)
        XCTAssertEqual(sut.lifecycle.currentState, .connected)
        XCTAssertEqual(sig.connectCalledCount, 1)
    }

    /// A failed peer is a lost connection: a recovery starts, and onRemoteDisconnected (no longer
    /// called) does not fire.
    func test_R131_subscribeICEFailedStartsRecovery() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        sut.recoveryClock = ManualRecoveryClock()
        sig.holdRecoverSession = true
        try await sut.connect(authParams: validAuthParams)

        var remoteDisconnectedCalled = false
        sut.onRemoteDisconnected = {
            remoteDisconnectedCalled = true
        }

        pcManager.onSubscribingIceConnectionStateChange?(.failed)

        XCTAssertEqual(sut.lifecycle.currentState, .recovering)
        XCTAssertFalse(remoteDisconnectedCalled)
        await waitFor("recoverSession sent") { sig.isRecoverSessionPending }
        XCTAssertEqual(sig.connectRecoverAttempts, [nil, 1])

        sig.releaseRecoverSession(with: .success(sig.recoveredResult()))
        await waitFor("session back") { sut.lifecycle.currentState == .connected }
        XCTAssertFalse(remoteDisconnectedCalled)
    }

    func test_R131_subscribeICEConnectedDoesNotTriggerRemoteDisconnected() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        var remoteDisconnectedCalled = false
        sut.onRemoteDisconnected = {
            remoteDisconnectedCalled = true
        }

        pcManager.onSubscribingIceConnectionStateChange?(.connected)
        XCTAssertFalse(remoteDisconnectedCalled)
    }

    // MARK: - Thread Safety of MockSignalingClient

    func testMockSignalingClientThreadSafety() async {
        let sig = MockSignalingClient()
        // Access properties from multiple concurrent tasks
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask {
                    if i % 2 == 0 {
                        try? await sig.connect(authParams: RtcAuthParams(endpointToken: "tok-\(i)"), options: nil, recoverAttempt: nil)
                    } else {
                        await sig.disconnect()
                    }
                }
            }
        }
        // No crash or data race = pass
        // Connect count + disconnect count should equal 20
        XCTAssertEqual(sig.connectCalledCount + sig.disconnectCalledCount, 20)
    }

    // MARK: - Concurrent Stats Access

    func testGetCallStatsWhenNotConnected() {
        let sut = makeSUT()
        let expectation = expectation(description: "stats returned")

        sut.getCallStats(previousSnapshot: nil) { snapshot in
            // Should return empty snapshot without crash
            XCTAssertEqual(snapshot.packetsReceived, 0)
            XCTAssertEqual(snapshot.packetsSent, 0)
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 1.0)
    }

    func testGetCallStatsWhileConnected() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)

        let statsExpectation = expectation(description: "stats returned")
        sut.getCallStats(previousSnapshot: nil) { snapshot in
            // Mock returns default snapshot
            XCTAssertEqual(snapshot.packetsReceived, 0)
            statsExpectation.fulfill()
        }

        await fulfillment(of: [statsExpectation], timeout: 1.0)
    }

    // MARK: - Concurrent Outbound Connection Requests

    func testConcurrentOutboundConnectionRequests() async throws {
        let sig = MockSignalingClient()
        sig.requestOutboundResult = OutboundConnectionResult(accepted: true)
        let sut = makeSUT(signaling: sig)
        try await sut.connect(authParams: validAuthParams)

        // Fire multiple outbound connection requests concurrently
        await withTaskGroup(of: OutboundConnectionResult?.self) { group in
            for i in 0..<5 {
                group.addTask {
                    try? await sut.requestOutboundConnection(id: "ep-\(i)", type: .endpoint)
                }
            }

            var results: [OutboundConnectionResult] = []
            for await result in group {
                if let result { results.append(result) }
            }
            XCTAssertEqual(results.count, 5)
            XCTAssertTrue(results.allSatisfy { $0.accepted })
        }

        XCTAssertEqual(sig.requestOutboundCalls.count, 5)
    }

    // MARK: - Concurrent Hangup Requests

    func testHangupWhileNotConnectedThrows() async {
        let sut = makeSUT()
        await XCTAssertThrowsErrorAsync(
            try await sut.hangupConnection(endpoint: "ep1", type: .endpoint)
        ) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
    }
}
