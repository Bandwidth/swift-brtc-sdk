import XCTest
import WebRTC
@testable import BandwidthRTC

/// The stream facade with real WebRTC objects, no network: a sending peer's offer is applied to
/// receiving peers created by the same factory, the way the gateway's subscribe offer is applied
/// to the SDK's subscribe peer. Settles two platform questions the facade design depends on:
/// does an `RTCMediaStream` stay usable after the peer that created it is closed, and does a
/// factory-made container accept a remote track, so that a recovery can move the new remote track
/// into the stream the application already holds.
final class FacadeLoopbackTests: XCTestCase {

    /// Collects the remote streams a receiving peer reports.
    private final class StreamCatcher: NSObject, RTCPeerConnectionDelegate {
        private let lock = NSLock()
        private var streams: [RTCMediaStream] = []

        var added: [RTCMediaStream] {
            lock.lock()
            defer {
                lock.unlock()
            }
            return streams
        }

        func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
            lock.lock()
            streams.append(stream)
            lock.unlock()
        }

        func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
        func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    }

    private let callStreamId = "call-stream-1"
    private var factory: RTCPeerConnectionFactory!
    private var peers: [RTCPeerConnection] = []
    /// WebRTC holds a peer's delegate weakly, so the test keeps them
    private var catchers: [StreamCatcher] = []

    override func setUp() {
        super.setUp()
        factory = RTCPeerConnectionFactory()
    }

    override func tearDown() {
        for peer in peers {
            peer.close()
        }
        peers = []
        catchers = []
        factory = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func makePeer(delegate: RTCPeerConnectionDelegate?) throws -> RTCPeerConnection {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let peer = try XCTUnwrap(factory.peerConnection(with: config, constraints: constraints, delegate: delegate))
        peers.append(peer)
        return peer
    }

    /// An offer from a peer sending one audio track in the call stream.
    private func makeSenderOffer() async throws -> RTCSessionDescription {
        let sender = try makePeer(delegate: nil)
        let source = factory.audioSource(with: nil)
        let track = factory.audioTrack(with: source, trackId: "sender-audio")
        _ = sender.add(track, streamIds: [callStreamId])
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RTCSessionDescription, Error>) in
            sender.offer(for: constraints) { sdp, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let sdp else {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed("no offer"))
                    return
                }
                continuation.resume(returning: sdp)
            }
        }
    }

    /// A new receiving peer that applies `offer`, and the remote stream it reports.
    private func receive(_ offer: RTCSessionDescription) async throws -> (peer: RTCPeerConnection, stream: RTCMediaStream) {
        let catcher = StreamCatcher()
        catchers.append(catcher)
        let peer = try makePeer(delegate: catcher)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peer.setRemoteDescription(offer) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        await waitFor("remote stream reported") { !catcher.added.isEmpty }
        let stream = try XCTUnwrap(catcher.added.first)
        return (peer, stream)
    }

    // MARK: - Tests

    /// A stream created by a peer connection stays usable after that peer is closed.
    func testRemoteStreamStaysUsableAfterItsPeerCloses() async throws {
        let offer = try await makeSenderOffer()
        let (peer, stream) = try await receive(offer)
        XCTAssertEqual(stream.streamId, callStreamId)
        XCTAssertEqual(stream.audioTracks.count, 1)

        peer.close()

        // Reading it, and changing its tracks, after the close
        XCTAssertEqual(stream.streamId, callStreamId)
        XCTAssertEqual(stream.audioTracks.count, 1)
        let local = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "after-close")
        stream.addAudioTrack(local)
        XCTAssertEqual(stream.audioTracks.count, 2)
        stream.removeAudioTrack(local)
        XCTAssertEqual(stream.audioTracks.count, 1)
    }

    /// The recovery path with real objects: the application's stream is a factory-made container
    /// holding the first peer's remote track; a second peer (the recovered subscribe peer) brings
    /// a new remote track, which is moved into the same container before the first peer closes.
    func testFactoryContainerAcceptsRemoteTracksAndOutlivesTheirPeers() async throws {
        let registry = CallStreamRegistry()
        let factory: RTCPeerConnectionFactory = self.factory
        let makeContainer: (String) -> RTCMediaStream = { streamId in
            factory.mediaStream(withStreamId: streamId)
        }
        let offer = try await makeSenderOffer()

        // The first subscribe peer delivers the call stream
        let (firstPeer, firstStream) = try await receive(offer)
        let firstTrack = try XCTUnwrap(firstStream.audioTracks.first)
        let added = registry.attach(
            streamId: firstStream.streamId,
            track: firstTrack,
            mediaTypes: [.audio],
            metadata: nil,
            makeContainer: makeContainer
        )
        guard case .added(let appStream) = added else {
            XCTFail("Expected a new call stream, got \(added)")
            return
        }
        XCTAssertFalse(appStream.mediaStream === firstStream, "the application gets the SDK's container, not the peer's stream")
        XCTAssertEqual(appStream.streamId, callStreamId)
        XCTAssertEqual(appStream.mediaStream.audioTracks.count, 1)
        XCTAssertTrue(appStream.mediaStream.audioTracks.first?.isEqual(firstTrack) == true)

        // The recovered subscribe peer delivers the same call stream with a new track, attached
        // while the first peer is still open
        let (_, secondStream) = try await receive(offer)
        let secondTrack = try XCTUnwrap(secondStream.audioTracks.first)
        let rewired = registry.attach(
            streamId: secondStream.streamId,
            track: secondTrack,
            mediaTypes: [.audio],
            metadata: nil,
            makeContainer: makeContainer
        )
        guard case .recovered(let event) = rewired else {
            XCTFail("Expected the held stream to be rewired, got \(rewired)")
            return
        }

        // Then the first peer closes
        firstPeer.close()

        XCTAssertEqual(event.stream, appStream)
        XCTAssertTrue(event.stream.mediaStream === appStream.mediaStream)
        XCTAssertEqual(appStream.mediaStream.streamId, callStreamId)
        XCTAssertEqual(appStream.mediaStream.audioTracks.count, 1)
        XCTAssertTrue(appStream.mediaStream.audioTracks.first?.isEqual(secondTrack) == true)
        XCTAssertEqual(secondTrack.readyState, .live)
        XCTAssertEqual(registry.heldStreamIds(), [callStreamId])

        // Releasing the stream empties the container and leaves it readable
        XCTAssertTrue(registry.release(callStreamId))
        XCTAssertEqual(appStream.mediaStream.audioTracks.count, 0)
        XCTAssertEqual(appStream.mediaStream.streamId, callStreamId)
    }

    /// A rewire whose new track has the same id as the old one (the gateway may reuse the msid
    /// track id on the recovered peer) leaves the container holding the new track object.
    func testRewireWithTheSameTrackIdLeavesTheNewTrackInTheContainer() {
        let registry = CallStreamRegistry()
        let factory: RTCPeerConnectionFactory = self.factory
        let makeContainer: (String) -> RTCMediaStream = { streamId in
            factory.mediaStream(withStreamId: streamId)
        }
        let oldTrack = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "call-track")
        let newTrack = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "call-track")
        XCTAssertFalse(oldTrack.isEqual(newTrack), "two distinct native tracks sharing one id")

        guard case .added(let appStream) = registry.attach(
            streamId: callStreamId, track: oldTrack, mediaTypes: [.audio], metadata: nil, makeContainer: makeContainer
        ) else {
            XCTFail("Expected a new call stream")
            return
        }
        guard case .recovered(let event) = registry.attach(
            streamId: callStreamId, track: newTrack, mediaTypes: [.audio], metadata: nil, makeContainer: makeContainer
        ) else {
            XCTFail("Expected the held stream to be rewired")
            return
        }

        XCTAssertTrue(event.stream.mediaStream === appStream.mediaStream)
        XCTAssertEqual(appStream.mediaStream.audioTracks.count, 1)
        XCTAssertTrue(appStream.mediaStream.audioTracks.first?.isEqual(newTrack) == true)
        XCTAssertEqual(registry.heldTrackIds(), [callStreamId: "call-track"])
    }

    /// A rewire whose new track has a different id leaves only the new track in the container.
    func testRewireWithADifferentTrackIdLeavesOnlyTheNewTrackInTheContainer() {
        let registry = CallStreamRegistry()
        let factory: RTCPeerConnectionFactory = self.factory
        let makeContainer: (String) -> RTCMediaStream = { streamId in
            factory.mediaStream(withStreamId: streamId)
        }
        let oldTrack = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "call-track-a")
        let newTrack = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "call-track-b")

        guard case .added(let appStream) = registry.attach(
            streamId: callStreamId, track: oldTrack, mediaTypes: [.audio], metadata: nil, makeContainer: makeContainer
        ) else {
            XCTFail("Expected a new call stream")
            return
        }
        guard case .recovered(let event) = registry.attach(
            streamId: callStreamId, track: newTrack, mediaTypes: [.audio], metadata: nil, makeContainer: makeContainer
        ) else {
            XCTFail("Expected the held stream to be rewired")
            return
        }

        XCTAssertEqual(event.trackIds, ["call-track-a": "call-track-b"])
        XCTAssertEqual(appStream.mediaStream.audioTracks.count, 1)
        XCTAssertTrue(appStream.mediaStream.audioTracks.first?.isEqual(newTrack) == true)
    }

    /// The application's stream stays usable after the manager that made it is cleaned up: a
    /// session that ends delivers onStreamUnavailable after the teardown, and empties the
    /// container only once that callback returns.
    func testContainerStaysUsableAfterTheManagerIsCleanedUp() {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        let container = manager.makeRemoteStreamContainer(streamId: callStreamId)
        let track = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "call-track")
        container.addAudioTrack(track)

        manager.cleanup()

        XCTAssertEqual(container.streamId, callStreamId)
        XCTAssertEqual(container.audioTracks.count, 1)
        container.removeAudioTrack(track)
        XCTAssertEqual(container.audioTracks.count, 0)
    }

    /// R-38 on the real manager: a subscribe offer whose revision is not higher than the last one
    /// applied is rejected (so it is not answered). A recovery rebuilds the subscribe peer and
    /// starts the count again, so a first offer after the recovery, whose revision starts again,
    /// is accepted.
    func test_R38_staleSubscribeOfferIsRejectedAndARebuiltPeerAcceptsAFreshFirstOffer() async throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer {
            manager.cleanup()
        }
        try manager.resetPeerConnections()

        let first = try await makeSenderOffer()
        _ = try await manager.handleSubscribeSdpOffer(sdpOffer: first.sdp, sdpRevision: 5, metadata: nil)
        XCTAssertEqual(manager.subscribeSdpRevision, 5)

        do {
            _ = try await manager.handleSubscribeSdpOffer(sdpOffer: first.sdp, sdpRevision: 5, metadata: nil)
            XCTFail("An offer that is not newer must be rejected")
        } catch {
            XCTAssertEqual(error as? BandwidthRTCError, .sdpNegotiationFailed("Stale SDP offer"))
        }
        XCTAssertEqual(manager.subscribeSdpRevision, 5)

        try manager.beginPeerReplacement()
        XCTAssertEqual(manager.subscribeSdpRevision, 0, "a rebuilt subscribe peer starts the count again")
        let fromNewPod = try await makeSenderOffer()
        _ = try await manager.handleSubscribeSdpOffer(sdpOffer: fromNewPod.sdp, sdpRevision: 1, metadata: nil)
        XCTAssertEqual(manager.subscribeSdpRevision, 1)
    }

    /// The gateway's side of a publishing peer: it only receives audio, as the gateway does.
    private func makeGatewayPublishSide() throws -> RTCPeerConnection {
        let gateway = try makePeer(delegate: nil)
        let initParams = RTCRtpTransceiverInit()
        initParams.direction = .recvOnly
        _ = gateway.addTransceiver(of: .audio, init: initParams)
        return gateway
    }

    /// An offer from `peer`, set as its local description. `iceRestart` asks for new ICE
    /// credentials, as the gateway's ICE-restart offer on the publishing peer does.
    private func makeOffer(from peer: RTCPeerConnection, iceRestart: Bool = false) async throws -> RTCSessionDescription {
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: iceRestart ? ["IceRestart": "true"] : nil,
            optionalConstraints: nil
        )
        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            peer.offer(for: constraints) { sdp, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let sdp else {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed("no offer"))
                    return
                }
                continuation.resume(returning: sdp)
            }
        }
        try await apply(offer, to: peer, local: true)
        return offer
    }

    private func apply(_ description: RTCSessionDescription, to peer: RTCPeerConnection, local: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let done: (Error?) -> Void = { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
            if local {
                peer.setLocalDescription(description, completionHandler: done)
            } else {
                peer.setRemoteDescription(description, completionHandler: done)
            }
        }
    }

    /// The `a=ice-ufrag` value of an SDP: it identifies which offer a peer has applied.
    private func iceUfrag(_ sdp: String?) -> String? {
        guard let sdp else {
            return nil
        }
        for line in sdp.components(separatedBy: CharacterSet.newlines) where line.hasPrefix("a=ice-ufrag:") {
            return String(line.dropFirst("a=ice-ufrag:".count))
        }
        return nil
    }

    /// R-101 on the real manager, in the recovery's order: the pair is replaced, the recovered
    /// publish offer is answered on the new publishing peer, and then the gateway's next publish
    /// offer (an ICE restart that arrived during the rebuild) is applied. It goes to the new
    /// publishing peer, never to the retired one, which keeps the offer it had.
    func test_R101_publishOfferDuringTheRebuildIsAppliedToTheNewPublishingPeerOnTheRealManager() async throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer {
            manager.cleanup()
        }
        try manager.resetPeerConnections()

        // The session before the loss: the first publish offer answered
        let firstPod = try makeGatewayPublishSide()
        let firstOffer = try await makeOffer(from: firstPod)
        let firstAnswer = try await manager.answerInitialOffer(sdpOffer: firstOffer.sdp, pcType: .publish)
        try await apply(RTCSessionDescription(type: .answer, sdp: firstAnswer), to: firstPod, local: false)
        let retired = try XCTUnwrap(manager.publishingPC)

        // The recovery: a new pair, and the recovered publish offer answered on it
        try manager.beginPeerReplacement()
        let current = try XCTUnwrap(manager.publishingPC)
        XCTAssertFalse(current === retired, "the recovery builds a new publishing peer")
        let newPod = try makeGatewayPublishSide()
        let recoveredOffer = try await makeOffer(from: newPod)
        let recoveredAnswer = try await manager.answerInitialOffer(sdpOffer: recoveredOffer.sdp, pcType: .publish)
        try await apply(RTCSessionDescription(type: .answer, sdp: recoveredAnswer), to: newPod, local: false)

        // The gateway's next publish offer, sent during the rebuild
        let restartOffer = try await makeOffer(from: newPod, iceRestart: true)
        let restartUfrag = try XCTUnwrap(iceUfrag(restartOffer.sdp))
        XCTAssertNotEqual(restartUfrag, iceUfrag(recoveredOffer.sdp), "an ICE restart brings new credentials")
        let answer = try await manager.handlePublishSdpOffer(sdpOffer: restartOffer.sdp, sdpRevision: 2)

        XCTAssertFalse(answer.isEmpty)
        XCTAssertTrue(manager.publishingPC === current, "the publishing peer is still the new one")
        XCTAssertEqual(iceUfrag(current.remoteDescription?.sdp), restartUfrag, "applied to the new publishing peer")
        XCTAssertEqual(iceUfrag(retired.remoteDescription?.sdp), iceUfrag(firstOffer.sdp), "the retired peer keeps the offer it had")
        XCTAssertNotEqual(retired.signalingState, .closed, "the retired peer stays open until the recovery completes")
        XCTAssertEqual(manager.publishSdpRevision, 2)

        manager.closeRetiredPeerConnections()
        XCTAssertEqual(retired.signalingState, .closed)
        XCTAssertNotEqual(current.signalingState, .closed)
    }

    /// The number of `m=audio` sections in an SDP.
    private func audioSectionCount(_ sdp: String) -> Int {
        return sdp.components(separatedBy: CharacterSet.newlines).filter { $0.hasPrefix("m=audio") }.count
    }

    /// R-117 f on the real manager, in the order a publish held across a recovery now sees: the
    /// session's publishing peer is answered, the recovery builds a new pair and answers the
    /// recovered publish offer on it, the held publish fails without a step on any peer, and the
    /// application's retry adds its track. The retry's offer has exactly one audio section, the
    /// one the recovered publish offer set up.
    func test_R117f_retryAfterAPublishHeldAcrossARecoveryOffersOneAudioSection() async throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer {
            manager.cleanup()
        }
        try manager.resetPeerConnections()

        // The session before the loss: the publish offer answered
        let firstGateway = try makeGatewayPublishSide()
        let firstOffer = try await makeOffer(from: firstGateway)
        let firstAnswer = try await manager.answerInitialOffer(sdpOffer: firstOffer.sdp, pcType: .publish)
        try await apply(RTCSessionDescription(type: .answer, sdp: firstAnswer), to: firstGateway, local: false)

        // The recovery: a new pair, and the recovered publish offer answered on it
        try manager.beginPeerReplacement()
        let newGateway = try makeGatewayPublishSide()
        let recoveredOffer = try await makeOffer(from: newGateway)
        let recoveredAnswer = try await manager.answerInitialOffer(sdpOffer: recoveredOffer.sdp, pcType: .publish)
        try await apply(RTCSessionDescription(type: .answer, sdp: recoveredAnswer), to: newGateway, local: false)
        manager.closeRetiredPeerConnections()

        // The held publish took no step on a peer; the application's retry
        let retried = manager.addLocalTracks(audio: true)
        let offer = try await manager.createPublishOffer()
        XCTAssertEqual(audioSectionCount(offer), 1, "the retry's offer has one audio section:\n\(offer)")
        XCTAssertEqual(manager.publishedStreamIds(), [retried.streamId])
    }

    /// R-26 on the real manager: caller details given with the initial subscribe offer (the
    /// setMediaPreferences or recoverSession answer) reach the stream it reports, listed by track
    /// id or by stream id.
    func test_R26_detailsWithTheInitialSubscribeOfferReachTheReportedStream() async throws {
        let details = TrackMetadata(from: "+15550000026", fromType: "phoneNumber", autoAccepted: false, tags: "held")
        for byStreamId in [false, true] {
            let manager = PeerConnectionManager(options: nil, audioDevice: nil)
            try manager.setupSubscribingPeerConnection()
            let reported = LockedBox<TrackMetadata?>(nil)
            let seen = LockedBox(false)
            manager.onStreamAvailable = { _, _, metadata in
                reported.value = metadata
                seen.value = true
            }
            let offer = try await makeSenderOffer()
            _ = try await manager.answerInitialOffer(
                sdpOffer: offer.sdp,
                pcType: .subscribe,
                metadata: byStreamId ? nil : ["sender-audio": details],
                streamMetadata: byStreamId ? [callStreamId: details] : nil
            )
            await waitFor("stream reported") { seen.value }
            XCTAssertEqual(reported.value?.from, details.from, "by stream id: \(byStreamId)")
            XCTAssertEqual(reported.value?.autoAccepted, false, "by stream id: \(byStreamId)")
            XCTAssertEqual(reported.value?.tags, details.tags, "by stream id: \(byStreamId)")
            manager.cleanup()
        }
    }

    /// The real manager makes the container from its own factory, empty, with the call's id.
    func testManagerMakesAnEmptyContainerWithTheStreamId() {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer {
            manager.cleanup()
        }

        let container = manager.makeRemoteStreamContainer(streamId: callStreamId)

        XCTAssertEqual(container.streamId, callStreamId)
        XCTAssertEqual(container.audioTracks.count, 0)
    }
}
