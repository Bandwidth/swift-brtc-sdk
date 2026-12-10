import XCTest
import WebRTC
@testable import BandwidthRTC

/// Restoring published streams and reusing the peer connection manager across lost connections.
/// The recovery behaviour itself (what starts one, the attempt loop, the end of the window, the
/// stream events) is covered scenario by scenario in Recovery/.
final class ReconnectTests: XCTestCase {

    // MARK: - Helpers

    private func makeSUT(
        signaling: MockSignalingClient = MockSignalingClient(),
        pcManager: MockPeerConnectionManager = MockPeerConnectionManager(),
        audioDevice: MockMixingAudioDevice = MockMixingAudioDevice()
    ) -> BandwidthRTCClient {
        let sut = BandwidthRTCClient(signaling: signaling, peerConnectionManager: pcManager, audioDevice: audioDevice)
        // Recovery timers run on a clock only the test moves
        sut.recoveryClock = ManualRecoveryClock()
        return sut
    }

    private let validAuthParams = RtcAuthParams(endpointToken: "test-token")

    // MARK: - Replay is a no-op on a first connect

    func testFirstConnectDoesNotReplayStreams() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)

        try await sut.connect(authParams: validAuthParams)

        XCTAssertEqual(pcManager.reattachPublishedStreamsCallCount, 0)
        XCTAssertEqual(sig.offerSdpCallCount, 0)
        await sut.disconnect()
    }

    // MARK: - Manager reuse across recoveries

    /// Each recovery builds a replacement peer pair on the same manager and closes the previous
    /// pair once the new one is up; the manager, and the published streams it retains, are never
    /// torn down.
    func testRepeatedRecoveriesReuseTheManagerAndCloseEachPreviousPair() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        _ = try await sut.publish()

        for recovery in 1...3 {
            sig.triggerEvent("close", data: closeData())
            await waitFor("recovery \(recovery)") {
                sut.lifecycle.currentState == .connected && pcManager.closeRetiredPeerConnectionsCallCount == recovery
            }
        }

        XCTAssertTrue(sut.peerConnectionManager === pcManager)
        XCTAssertEqual(pcManager.beginPeerReplacementCallCount, 3)
        XCTAssertEqual(pcManager.closeRetiredPeerConnectionsCallCount, 3)
        // Only the first connect resets the injected manager; recoveries replace, never reset
        XCTAssertEqual(pcManager.resetPeerConnectionsCallCount, 1)
        XCTAssertEqual(pcManager.cleanupCallCount, 0)
        XCTAssertEqual(pcManager.reattachPublishedStreamsCallCount, 3)
        XCTAssertEqual(sig.connectRecoverAttempts, [nil, 1, 2, 3])
        await sut.disconnect()
    }

    /// A loss while the published streams are being offered again, before the recovery completes,
    /// is part of the same recovery for the application (R-125 (a)): it is not swallowed, leaving
    /// the client on a dead socket, and a further attempt brings the session back.
    func test_R125a_lossWhileRepublishingIsRecoveredByAFurtherAttempt() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(signaling: sig, pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        _ = try await sut.publish()

        // The republish offer after the first recovery meets a second close
        let fired = LockedBox(false)
        sig.offerSdpScript = { [weak sig] in
            if !fired.value {
                fired.value = true
                sig?.triggerEvent("close", data: closeData())
            }
        }

        sig.triggerEvent("close", data: closeData())

        await waitFor("a second recovery") { sig.connectRecoverAttempts == [nil, 1, 2] }
        await waitFor("session back") {
            sut.lifecycle.currentState == .connected && pcManager.closeRetiredPeerConnectionsCallCount == 2
        }
        XCTAssertEqual(sig.recoverSessionCalls.map { $0.attempt }, [1, 2])
        await sut.disconnect()
    }

    // MARK: - Track re-acquisition (real PeerConnectionManager)

    func testReattachProducesLiveSendersOnTheNewPeerConnection() throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer { manager.cleanup() }
        try manager.setupPublishingPeerConnection()

        let stream = manager.addLocalTracks(audio: true)
        let streamId = stream.streamId
        let originalTrackId = stream.audioTracks[0].trackId

        // Reconnect: the peer connection the tracks were attached to is closed and replaced.
        try manager.resetPeerConnections()
        XCTAssertEqual(manager.publishingPC?.senders.count, 0)

        XCTAssertEqual(manager.reattachPublishedStreams(), 1)

        // Stream identity survives, so an RtcStream the application still holds stays valid.
        XCTAssertEqual(stream.streamId, streamId)
        XCTAssertEqual(stream.audioTracks.count, 1)

        // Whatever ended, what is attached is live and enabled - a dead track here would produce
        // a sender that never sends RTP.
        let attached = stream.audioTracks[0]
        XCTAssertEqual(attached.trackId, originalTrackId)
        XCTAssertEqual(attached.readyState, .live)
        XCTAssertTrue(attached.isEnabled)

        let senderTrackIds = manager.publishingPC?.senders.compactMap { $0.track?.trackId } ?? []
        XCTAssertEqual(senderTrackIds, [originalTrackId])
    }

    func testReattachReacquiresEndedTracks() throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer { manager.cleanup() }
        try manager.setupPublishingPeerConnection()

        let stream = manager.addLocalTracks(audio: true)
        let endedTrack = stream.audioTracks[0]
        let trackId = endedTrack.trackId

        try manager.resetPeerConnections()
        // The track ended while the session was down.
        manager.isTrackLive = { _ in false }

        XCTAssertEqual(manager.reattachPublishedStreams(), 1)

        // The dead track was replaced, not re-attached: re-attaching it would produce a sender
        // that never sends RTP, which the gateway sees as a connected-but-silent endpoint.
        XCTAssertEqual(stream.audioTracks.count, 1)
        let replacement = stream.audioTracks[0]
        XCTAssertFalse(replacement.isEqual(endedTrack))
        XCTAssertEqual(replacement.trackId, trackId)
        XCTAssertEqual(replacement.readyState, .live)
        XCTAssertTrue(replacement.isEnabled)

        let senderTracks = manager.publishingPC?.senders.compactMap { $0.track } ?? []
        XCTAssertEqual(senderTracks.count, 1)
        XCTAssertTrue(senderTracks[0].isEqual(replacement))
        XCTAssertFalse(senderTracks[0].isEqual(endedTrack))
    }

    /// Mirrors the JS SDK's republishStreams skipping a stream that was unpublished mid-reconnect
    /// (JS commit 3227406). Swift's reattach loop has no `await` inside it (unlike JS's
    /// getUserMedia-based re-acquisition), so there's no race window during the loop itself -
    /// this just confirms that a stream removed before reattach runs is not resurrected by it.
    func testReattachSkipsStreamRemovedWhileDisconnected() throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer { manager.cleanup() }
        try manager.setupPublishingPeerConnection()

        let stream1 = manager.addLocalTracks(audio: true)
        let stream2 = manager.addLocalTracks(audio: true)

        try manager.resetPeerConnections()

        // stream1 was unpublished while the session was down.
        XCTAssertTrue(manager.removeLocalTracks(streamId: stream1.streamId))

        XCTAssertEqual(manager.reattachPublishedStreams(), 1)
        let senderTrackIds = manager.publishingPC?.senders.compactMap { $0.track?.trackId } ?? []
        XCTAssertEqual(senderTrackIds, [stream2.audioTracks[0].trackId])
    }

    /// A track the application muted stays muted when it is attached to the new peer connection.
    func testReattachKeepsAMutedTrackMuted() throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer {
            manager.cleanup()
        }
        try manager.setupPublishingPeerConnection()
        let stream = manager.addLocalTracks(audio: true)
        manager.setAudioEnabled(false)

        try manager.resetPeerConnections()
        XCTAssertEqual(manager.reattachPublishedStreams(), 1)

        XCTAssertEqual(stream.audioTracks.map { $0.isEnabled }, [false])
    }

    /// A muted track that ended while disconnected is replaced by a track that is muted too.
    func testReacquiredTrackKeepsTheMuteState() throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer {
            manager.cleanup()
        }
        try manager.setupPublishingPeerConnection()
        let stream = manager.addLocalTracks(audio: true)
        let endedTrack = stream.audioTracks[0]
        manager.setAudioEnabled(false)

        try manager.resetPeerConnections()
        manager.isTrackLive = { _ in false }
        XCTAssertEqual(manager.reattachPublishedStreams(), 1)

        let replacement = stream.audioTracks[0]
        XCTAssertFalse(replacement.isEqual(endedTrack))
        XCTAssertFalse(replacement.isEnabled)
    }

    func testReattachWithNothingPublishedReturnsZero() throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer { manager.cleanup() }
        try manager.setupPublishingPeerConnection()

        XCTAssertEqual(manager.reattachPublishedStreams(), 0)
        XCTAssertEqual(manager.publishingPC?.senders.count, 0)
    }

    func testCleanupDropsRetainedStreams() throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        try manager.setupPublishingPeerConnection()
        _ = manager.addLocalTracks(audio: true)

        manager.cleanup()
        try manager.setupPublishingPeerConnection()
        XCTAssertEqual(manager.reattachPublishedStreams(), 0)
        manager.cleanup()
    }
}
