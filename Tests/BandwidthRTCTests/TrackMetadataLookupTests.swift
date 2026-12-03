import XCTest
import WebRTC
@testable import BandwidthRTC

/// Caller details (`TrackMetadata`) for the second call in one session.
///
/// The gateway sends each call's details keyed by the call's track id, the id in the subscribe
/// offer's `a=msid:<stream id> <track id>` line. When it brings the second call in on the media
/// section the first call used, the subscribe peer keeps the receiver it already has: the stream
/// it reports is the new call's (`call-2`), but the track in it keeps the first call's id
/// (`call-1-track`). A lookup by the reported track id then finds nothing for the second call.
///
/// Real WebRTC objects, no network: a sending peer made by the same factory stands in for the
/// gateway, and its offers are applied the way the gateway's are, through
/// `handleSubscribeSdpOffer`. Applying a remote description is local, so these run the same way
/// every time.
final class TrackMetadataLookupTests: XCTestCase {

    /// The streams the manager reported, with their details. Written on the main queue, read by
    /// the test.
    private final class Reported: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(streamId: String, trackIds: [String], metadata: TrackMetadata?)] = []

        func add(_ stream: RTCMediaStream, _ metadata: TrackMetadata?) {
            lock.lock()
            entries.append((stream.streamId, stream.audioTracks.map { $0.trackId }, metadata))
            lock.unlock()
        }

        func entry(for streamId: String) -> (streamId: String, trackIds: [String], metadata: TrackMetadata?)? {
            lock.lock()
            defer { lock.unlock() }
            return entries.last(where: { $0.streamId == streamId })
        }
    }

    /// Collects what a plain receiving peer reports.
    private final class StreamCatcher: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var streams: [RTCMediaStream] = []

        func stream(_ streamId: String) -> RTCMediaStream? {
            lock.lock()
            defer { lock.unlock() }
            return streams.last(where: { $0.streamId == streamId })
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

    private let call1Details = TrackMetadata(from: "+15550000001", fromType: "phoneNumber", autoAccepted: true, tags: "first")
    private let call2Details = TrackMetadata(from: "+15550000002", fromType: "phoneNumber", autoAccepted: false, tags: "second")

    private var factory: RTCPeerConnectionFactory!
    private var peers: [RTCPeerConnection] = []
    /// WebRTC holds a peer's delegate weakly, so the test keeps them
    private var catchers: [StreamCatcher] = []
    private var managers: [PeerConnectionManager] = []

    override func setUp() {
        super.setUp()
        factory = RTCPeerConnectionFactory()
    }

    override func tearDown() {
        for manager in managers {
            manager.cleanup()
        }
        managers = []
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

    private func makeTrack(_ trackId: String) -> RTCAudioTrack {
        return factory.audioTrack(with: factory.audioSource(with: nil), trackId: trackId)
    }

    private func offer(from peer: RTCPeerConnection) async throws -> RTCSessionDescription {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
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
        try await setLocal(offer, on: peer)
        return offer
    }

    private func setLocal(_ description: RTCSessionDescription, on peer: RTCPeerConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peer.setLocalDescription(description) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func setRemote(_ description: RTCSessionDescription, on peer: RTCPeerConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peer.setRemoteDescription(description) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func answer(from peer: RTCPeerConnection) async throws -> RTCSessionDescription {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let answer: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            peer.answer(for: constraints) { sdp, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let sdp else {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed("no answer"))
                    return
                }
                continuation.resume(returning: sdp)
            }
        }
        try await setLocal(answer, on: peer)
        return answer
    }

    /// The second call's offer as the gateway sends it: the same media section (mid 0) as the
    /// first call, now carrying the second call's stream and track ids. The sending peer reuses
    /// its transceiver (a new track and stream id on the same sender), which keeps the sender's
    /// first msid track id, so the offer is rewritten to the new call's track id the way the
    /// gateway writes it.
    private func secondCallOnTheSameSection(_ sender: RTCPeerConnection, rtpSender: RTCRtpSender) async throws -> RTCSessionDescription {
        rtpSender.track = makeTrack("call-2-track")
        rtpSender.streamIds = ["call-2"]
        let reused = try await offer(from: sender)
        let sdp = reused.sdp.replacingOccurrences(of: "call-1-track", with: "call-2-track")
        XCTAssertTrue(sdp.contains("a=msid:call-2 call-2-track"), "the offer names the second call's track")
        XCTAssertEqual(sdp.components(separatedBy: "\r\n").filter { $0.hasPrefix("m=audio") }.count, 1, "one media section, reused")
        return RTCSessionDescription(type: .offer, sdp: sdp)
    }

    private func waitUntil(_ description: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        if !condition() {
            XCTFail("Timed out waiting for: \(description)")
        }
    }

    private func assertDetails(_ actual: TrackMetadata?, equal expected: TrackMetadata, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotNil(actual, "the call's details were not found", file: file, line: line)
        XCTAssertEqual(actual?.from, expected.from, file: file, line: line)
        XCTAssertEqual(actual?.fromType, expected.fromType, file: file, line: line)
        XCTAssertEqual(actual?.autoAccepted, expected.autoAccepted, file: file, line: line)
        XCTAssertEqual(actual?.tags, expected.tags, file: file, line: line)
    }

    // MARK: - Tests

    /// Two calls in one session through the SDK's subscribe peer, the second on the first call's
    /// media section. Each stream must be reported with its own call's details.
    func testSecondCallOnAReusedReceiverTrackGetsItsOwnCallerDetails() async throws {
        let sut = PeerConnectionManager(options: nil, audioDevice: nil)
        managers.append(sut)
        try sut.setupSubscribingPeerConnection()
        let reported = Reported()
        sut.onStreamAvailable = { stream, _, metadata in
            reported.add(stream, metadata)
        }
        let gateway = try makePeer(delegate: nil)
        let rtpSender = try XCTUnwrap(gateway.add(makeTrack("call-1-track"), streamIds: ["call-1"]))

        // Call 1
        let firstOffer = try await offer(from: gateway)
        let firstAnswer = try await sut.handleSubscribeSdpOffer(
            sdpOffer: firstOffer.sdp,
            sdpRevision: 1,
            metadata: ["call-1-track": call1Details]
        )
        try await setRemote(RTCSessionDescription(type: .answer, sdp: firstAnswer), on: gateway)
        await waitUntil("call 1 reported") { reported.entry(for: "call-1") != nil }
        assertDetails(reported.entry(for: "call-1")?.metadata, equal: call1Details)

        // Call 2, on the same media section
        let secondOffer = try await secondCallOnTheSameSection(gateway, rtpSender: rtpSender)
        _ = try await sut.handleSubscribeSdpOffer(
            sdpOffer: secondOffer.sdp,
            sdpRevision: 2,
            metadata: ["call-2-track": call2Details]
        )
        await waitUntil("call 2 reported") { reported.entry(for: "call-2") != nil }

        let second = try XCTUnwrap(reported.entry(for: "call-2"))
        assertDetails(second.metadata, equal: call2Details)
    }

    /// The gateway also lists a call's details under its stream id (an additive entry that older
    /// SDKs ignore). With only that entry, each stream is still reported with its own call's
    /// details, for the first call and for the second on the reused media section.
    func testCallerDetailsListedUnderTheStreamIdAreFoundForEachCall() async throws {
        let sut = PeerConnectionManager(options: nil, audioDevice: nil)
        managers.append(sut)
        try sut.setupSubscribingPeerConnection()
        let reported = Reported()
        sut.onStreamAvailable = { stream, _, metadata in
            reported.add(stream, metadata)
        }
        let gateway = try makePeer(delegate: nil)
        let rtpSender = try XCTUnwrap(gateway.add(makeTrack("call-1-track"), streamIds: ["call-1"]))

        let firstOffer = try await offer(from: gateway)
        let firstAnswer = try await sut.handleSubscribeSdpOffer(
            sdpOffer: firstOffer.sdp,
            sdpRevision: 1,
            metadata: ["call-1": call1Details]
        )
        try await setRemote(RTCSessionDescription(type: .answer, sdp: firstAnswer), on: gateway)
        await waitUntil("call 1 reported") { reported.entry(for: "call-1") != nil }
        assertDetails(reported.entry(for: "call-1")?.metadata, equal: call1Details)

        let secondOffer = try await secondCallOnTheSameSection(gateway, rtpSender: rtpSender)
        _ = try await sut.handleSubscribeSdpOffer(
            sdpOffer: secondOffer.sdp,
            sdpRevision: 2,
            metadata: ["call-2": call2Details]
        )
        await waitUntil("call 2 reported") { reported.entry(for: "call-2") != nil }
        assertDetails(reported.entry(for: "call-2")?.metadata, equal: call2Details)
    }

    /// Both entries, as a gateway with the additive entry sends them: the details are found once
    /// and the second call still gets its own.
    func testCallerDetailsListedUnderBothIdsAreFoundForEachCall() async throws {
        let sut = PeerConnectionManager(options: nil, audioDevice: nil)
        managers.append(sut)
        try sut.setupSubscribingPeerConnection()
        let reported = Reported()
        sut.onStreamAvailable = { stream, _, metadata in
            reported.add(stream, metadata)
        }
        let gateway = try makePeer(delegate: nil)
        let rtpSender = try XCTUnwrap(gateway.add(makeTrack("call-1-track"), streamIds: ["call-1"]))

        let firstOffer = try await offer(from: gateway)
        let firstAnswer = try await sut.handleSubscribeSdpOffer(
            sdpOffer: firstOffer.sdp,
            sdpRevision: 1,
            metadata: ["call-1-track": call1Details, "call-1": call1Details]
        )
        try await setRemote(RTCSessionDescription(type: .answer, sdp: firstAnswer), on: gateway)
        await waitUntil("call 1 reported") { reported.entry(for: "call-1") != nil }
        assertDetails(reported.entry(for: "call-1")?.metadata, equal: call1Details)

        let secondOffer = try await secondCallOnTheSameSection(gateway, rtpSender: rtpSender)
        _ = try await sut.handleSubscribeSdpOffer(
            sdpOffer: secondOffer.sdp,
            sdpRevision: 2,
            metadata: ["call-2-track": call2Details, "call-2": call2Details]
        )
        await waitUntil("call 2 reported") { reported.entry(for: "call-2") != nil }
        assertDetails(reported.entry(for: "call-2")?.metadata, equal: call2Details)
    }

    /// Settles the platform question the test above rests on, with no SDK code: when an offer
    /// reuses a media section for a new stream and track id, which track id does the receiving
    /// peer report? This asserts the hypothesis that it keeps the first call's id
    /// (`call-1-track`), not the offer's new msid track id (`call-2-track`). If this fails, the
    /// receiver reports the new id on this platform, and the lookup by track id would have found
    /// the second call's details.
    func testReusedMediaSectionKeepsTheFirstTrackIdForTheNewStream() async throws {
        let catcher = StreamCatcher()
        catchers.append(catcher)
        let receiver = try makePeer(delegate: catcher)
        let gateway = try makePeer(delegate: nil)
        let rtpSender = try XCTUnwrap(gateway.add(makeTrack("call-1-track"), streamIds: ["call-1"]))

        let firstOffer = try await offer(from: gateway)
        try await setRemote(firstOffer, on: receiver)
        let firstAnswer = try await answer(from: receiver)
        try await setRemote(firstAnswer, on: gateway)
        await waitUntil("call 1 reported") { catcher.stream("call-1") != nil }
        XCTAssertEqual(catcher.stream("call-1")?.audioTracks.map { $0.trackId }, ["call-1-track"])

        let secondOffer = try await secondCallOnTheSameSection(gateway, rtpSender: rtpSender)
        try await setRemote(secondOffer, on: receiver)
        await waitUntil("call 2 reported") { catcher.stream("call-2") != nil }

        XCTAssertEqual(
            catcher.stream("call-2")?.audioTracks.map { $0.trackId },
            ["call-1-track"],
            "the receiver keeps the first call's track id for the second call's stream"
        )
        XCTAssertEqual(receiver.transceivers.count, 1, "the second call reused the first call's transceiver")
    }
}
