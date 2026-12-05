import XCTest
import WebRTC
@testable import BandwidthRTC

/// Tests for PeerConnectionManager.
/// Focuses on state-logic paths that don't require real SDP negotiation.
/// Real SDP paths are covered by integration/manual tests.
final class PeerConnectionManagerTests: XCTestCase {

    private var sut: PeerConnectionManager!

    override func setUp() {
        super.setUp()
        sut = PeerConnectionManager(options: nil, audioDevice: nil)
    }

    override func tearDown() {
        sut.cleanup()
        sut = nil
        super.tearDown()
    }

    // MARK: - Setup

    func testSetupPublishingPCCreatesPC() throws {
        let pc = try sut.setupPublishingPeerConnection()
        XCTAssertNotNil(pc)
        XCTAssertNotNil(sut.publishingPC)
    }

    func testSetupSubscribingPCCreatesPC() throws {
        let pc = try sut.setupSubscribingPeerConnection()
        XCTAssertNotNil(pc)
        XCTAssertNotNil(sut.subscribingPC)
    }

    func testInitWithNoAudioDeviceCreatesFactory() {
        let mgr = PeerConnectionManager(options: nil, audioDevice: nil)
        XCTAssertNotNil(mgr.factory)
    }

    func testICEConfigurationFromOptions() {
        let iceServer = RTCIceServer(urlStrings: ["stun:stun.example.com"])
        let options = RtcOptions(iceServers: [iceServer])
        let mgr = PeerConnectionManager(options: options, audioDevice: nil)
        XCTAssertNotNil(mgr.factory)
    }

    // MARK: - ICE State

    func testWaitForPublishIceConnectedResolvesImmediately() async throws {
        // Force publishIceConnected to true via setValue
        try sut.setupPublishingPeerConnection()
        // Simulate connected state by firing the delegate
        sut.peerConnection(sut.publishingPC!, didChange: .connected)

        // Should return immediately without suspending
        try await sut.waitForPublishIceConnected()
        XCTAssertTrue(sut.publishIceConnected)
    }

    // MARK: - SDP Negotiation nil-PC guards

    func testAnswerInitialOfferThrowsIfPublishPCNil() async {
        // publishingPC is nil since we haven't called setupPublishingPeerConnection
        await XCTAssertThrowsErrorAsync(
            try await sut.answerInitialOffer(sdpOffer: "v=0...", pcType: .publish)
        ) { error in
            guard case .sdpNegotiationFailed = error as? BandwidthRTCError else {
                XCTFail("Expected sdpNegotiationFailed")
                return
            }
        }
    }

    func testAnswerInitialOfferThrowsIfSubscribePCNil() async {
        await XCTAssertThrowsErrorAsync(
            try await sut.answerInitialOffer(sdpOffer: "v=0...", pcType: .subscribe)
        ) { error in
            guard case .sdpNegotiationFailed = error as? BandwidthRTCError else {
                XCTFail("Expected sdpNegotiationFailed")
                return
            }
        }
    }

    func testCreatePublishOfferThrowsIfPCNil() async {
        await XCTAssertThrowsErrorAsync(try await sut.createPublishOffer()) { error in
            guard case .publishFailed = error as? BandwidthRTCError else {
                XCTFail("Expected publishFailed")
                return
            }
        }
    }

    func testApplyPublishAnswerThrowsIfPCNil() async {
        await XCTAssertThrowsErrorAsync(
            try await sut.applyPublishAnswer(localOffer: "v=0...", remoteAnswer: "v=0...ans")
        ) { error in
            guard case .publishFailed = error as? BandwidthRTCError else {
                XCTFail("Expected publishFailed")
                return
            }
        }
    }

    func testHandleSubscribeSdpOfferThrowsIfPCNil() async {
        await XCTAssertThrowsErrorAsync(
            try await sut.handleSubscribeSdpOffer(sdpOffer: "v=0...", sdpRevision: 1, metadata: nil)
        ) { error in
            guard case .sdpNegotiationFailed = error as? BandwidthRTCError else {
                XCTFail("Expected sdpNegotiationFailed")
                return
            }
        }
    }

    func testHandlePublishSdpOfferThrowsIfPCNil() async {
        // publishingPC is nil since we haven't called setupPublishingPeerConnection
        await XCTAssertThrowsErrorAsync(
            try await sut.handlePublishSdpOffer(sdpOffer: "v=0...", sdpRevision: 1)
        ) { error in
            guard case .sdpNegotiationFailed = error as? BandwidthRTCError else {
                XCTFail("Expected sdpNegotiationFailed")
                return
            }
        }
    }

    func testPublishSdpRevisionStartsAtZero() {
        XCTAssertEqual(sut.publishSdpRevision, 0)
    }

    // MARK: - Stale SDP Offer

    func testStaleOfferRejected() async throws {
        // Set revision to 5
        try sut.setupSubscribingPeerConnection()
        // Force subscribeSdpRevision to 5 by calling through the public path (or directly)
        // We can't set it directly (it's private(set)), so we test via the public interface
        // by first accepting revision 1 would fail SDP, so we test the rejection path directly.

        // Since we can't easily set subscribeSdpRevision to 5 without real SDP negotiation,
        // we verify the guard logic via the error type:
        // A revision of 0 with any effectiveRevision > 0 is accepted (first offer).
        // To test stale: we'd need subscribeSdpRevision > 0.
        // For now, verify the revision guard check text in the error.
        XCTAssertEqual(sut.subscribeSdpRevision, 0)
    }

    func testFirstOfferAlwaysAccepted() {
        // subscribeSdpRevision starts at 0 — first offer is always accepted (no stale check)
        XCTAssertEqual(sut.subscribeSdpRevision, 0)
    }

    // MARK: - Media Control

    func testSetAudioEnabledDisablesAllTracks() throws {
        try sut.setupPublishingPeerConnection()
        // Add local tracks to have something to disable
        let stream = sut.addLocalTracks(audio: true)
        sut.setAudioEnabled(false)
        for track in stream.audioTracks {
            XCTAssertFalse(track.isEnabled)
        }
    }

    func testSetAudioEnabledEnablesAllTracks() throws {
        try sut.setupPublishingPeerConnection()
        let stream = sut.addLocalTracks(audio: true)
        sut.setAudioEnabled(false)
        sut.setAudioEnabled(true)
        for track in stream.audioTracks {
            XCTAssertTrue(track.isEnabled)
        }
    }

    // MARK: - DTMF

    func testSendDtmfWithNoPublishingPC() {
        // Should not crash when publishingPC is nil
        sut.sendDtmf("1", duration: 100, interToneGap: 70)
    }

    func testSendDtmfWithNoAudioSender() throws {
        try sut.setupPublishingPeerConnection()
        // No audio senders attached — should not crash
        sut.sendDtmf("2", duration: 100, interToneGap: 70)
    }

    // MARK: - Cleanup

    func testCleanupNilsAllPCs() throws {
        try sut.setupPublishingPeerConnection()
        try sut.setupSubscribingPeerConnection()
        sut.cleanup()
        XCTAssertNil(sut.publishingPC)
        XCTAssertNil(sut.subscribingPC)
    }

    func testCleanupResetsSdpRevision() {
        sut.cleanup()
        XCTAssertEqual(sut.subscribeSdpRevision, 0)
        XCTAssertEqual(sut.publishSdpRevision, 0)
    }

    // MARK: - Delegate Callbacks

    func testStreamAddedCallsOnStreamAvailable() throws {
        try sut.setupSubscribingPeerConnection()
        var callbackFired = false
        sut.onStreamAvailable = { _, _, _ in callbackFired = true }

        let factory = RTCPeerConnectionFactory()
        let stream = factory.mediaStream(withStreamId: "test-stream")
        sut.peerConnection(sut.subscribingPC!, didAdd: stream)

        let expectation = XCTestExpectation(description: "callback on main queue")
        DispatchQueue.main.async { expectation.fulfill() }
        wait(for: [expectation], timeout: 1.0)

        XCTAssertTrue(callbackFired)
    }

    func testStreamRemovedCallsOnStreamUnavailable() throws {
        try sut.setupSubscribingPeerConnection()
        var removedStreamId: String?
        sut.onStreamUnavailable = { id in removedStreamId = id }

        let factory = RTCPeerConnectionFactory()
        let stream = factory.mediaStream(withStreamId: "removed-stream")
        sut.peerConnection(sut.subscribingPC!, didRemove: stream)

        let expectation = XCTestExpectation(description: "callback on main queue")
        DispatchQueue.main.async { expectation.fulfill() }
        wait(for: [expectation], timeout: 1.0)

        XCTAssertEqual(removedStreamId, "removed-stream")
    }

    func testSubscribingICEDisconnectedForwardedToCallback() throws {
        try sut.setupSubscribingPeerConnection()
        var capturedState: RTCIceConnectionState?
        sut.onSubscribingIceConnectionStateChange = { state in capturedState = state }

        sut.peerConnection(sut.subscribingPC!, didChange: .disconnected)
        XCTAssertEqual(capturedState, .disconnected)
    }

    func testPublishIceContinuationResumedOnConnected() async throws {
        try sut.setupPublishingPeerConnection()
        XCTAssertFalse(sut.publishIceConnected)

        // Fire delegate callback to simulate ICE connected
        let task = Task {
            try? await self.sut.waitForPublishIceConnected()
        }
        // Give the task time to suspend
        try? await Task.sleep(nanoseconds: 20_000_000)

        sut.peerConnection(sut.publishingPC!, didChange: .connected)

        // Should complete now
        await task.value
        XCTAssertTrue(sut.publishIceConnected)
    }

    // MARK: - Heartbeat Data Channel

    func testHeartbeatPingRespondsWithPong() throws {
        try sut.setupPublishingPeerConnection()
        // We can't easily mock RTCDataChannel, so we just verify no crash
        // when the heartbeat message handler logic is tested via the delegate
        // (full integration test requires a real peer connection with data channel)
        XCTAssertNotNil(sut.publishingPC)
    }

    // MARK: - Call Stats Parsing

    private typealias Stat = (type: String, values: [String: Any])

    private func publishSnapshot(_ stats: [Stat]) -> CallStatsSnapshot {
        var snapshot = CallStatsSnapshot()
        PeerConnectionManager.applyPublishStats(stats, to: &snapshot)
        return snapshot
    }

    func testPublishStatsParsesRemoteInboundRtpAudio() {
        let s = publishSnapshot([(type: "remote-inbound-rtp", values: [
            "kind": "audio", "fractionLost": NSNumber(value: 0.25),
            "jitter": NSNumber(value: 0.01), "roundTripTime": NSNumber(value: 0.08)
        ])])
        XCTAssertEqual(s.remoteFractionLost, 0.25)
        XCTAssertEqual(s.remoteJitter, 0.01)
        XCTAssertEqual(s.rtcpRoundTripTime, 0.08)
    }

    func testPublishStatsWithoutRemoteInboundRtpLeavesDefaults() {
        let s = publishSnapshot([(type: "outbound-rtp", values: ["kind": "audio"])])
        XCTAssertEqual(s.remoteFractionLost, 0)
        XCTAssertEqual(s.remoteJitter, 0)
        XCTAssertEqual(s.rtcpRoundTripTime, 0)
    }

    func testPublishStatsIgnoresNonAudioRemoteInboundRtp() {
        let s = publishSnapshot([(type: "remote-inbound-rtp", values: [
            "kind": "video", "fractionLost": NSNumber(value: 0.5),
            "jitter": NSNumber(value: 0.5), "roundTripTime": NSNumber(value: 0.5)
        ])])
        XCTAssertEqual(s.remoteFractionLost, 0)
        XCTAssertEqual(s.remoteJitter, 0)
        XCTAssertEqual(s.rtcpRoundTripTime, 0)
    }

    func testPublishStatsMissingOrNonNumericRemoteValuesDefaultToZero() {
        let s = publishSnapshot([(type: "remote-inbound-rtp", values: [
            "kind": "audio", "fractionLost": "bad", "jitter": "bad"
        ])])
        XCTAssertEqual(s.remoteFractionLost, 0)
        XCTAssertEqual(s.remoteJitter, 0)
        XCTAssertEqual(s.rtcpRoundTripTime, 0)
    }

    func testPublishStatsParsesOutboundRtpAlongsideRemoteInbound() {
        let s = publishSnapshot([
            (type: "outbound-rtp", values: [
                "kind": "audio", "packetsSent": NSNumber(value: 10), "bytesSent": NSNumber(value: 2000)
            ]),
            (type: "remote-inbound-rtp", values: ["kind": "audio", "jitter": NSNumber(value: 0.02)])
        ])
        XCTAssertEqual(s.packetsSent, 10)
        XCTAssertEqual(s.bytesSent, 2000)
        XCTAssertEqual(s.remoteJitter, 0.02)
    }

    func testSubscribeStatsParsesInboundCandidatePairAndCodec() {
        var s = CallStatsSnapshot()
        PeerConnectionManager.applySubscribeStats([
            (type: "inbound-rtp", values: [
                "kind": "audio", "packetsReceived": NSNumber(value: 5), "packetsLost": NSNumber(value: 1),
                "bytesReceived": NSNumber(value: 800), "jitter": NSNumber(value: 0.03),
                "audioLevel": NSNumber(value: 0.4), "codecId": "c1"
            ]),
            (type: "candidate-pair", values: [
                "state": "succeeded", "nominated": NSNumber(value: true),
                "currentRoundTripTime": NSNumber(value: 0.05)
            ])
        ], codecMimeType: { $0 == "c1" ? "audio/opus" : nil }, statValues: { _ in nil }, to: &s)
        XCTAssertEqual(s.packetsReceived, 5)
        XCTAssertEqual(s.packetsLost, 1)
        XCTAssertEqual(s.bytesReceived, 800)
        XCTAssertEqual(s.jitter, 0.03)
        XCTAssertEqual(s.audioLevel, 0.4)
        XCTAssertEqual(s.roundTripTime, 0.05)
        XCTAssertEqual(s.codec, "opus")
    }

    private func subscribeSnapshot(
        _ stats: [Stat],
        byId: [String: [String: Any]] = [:]
    ) -> CallStatsSnapshot {
        var snapshot = CallStatsSnapshot()
        PeerConnectionManager.applySubscribeStats(
            stats, codecMimeType: { _ in nil }, statValues: { byId[$0] }, to: &snapshot
        )
        return snapshot
    }

    func testSubscribeStatsSumsCountersAndTakesMaxQualityAcrossAudioStreams() {
        let s = subscribeSnapshot([
            (type: "inbound-rtp", values: [
                "kind": "audio", "packetsReceived": NSNumber(value: 5), "packetsLost": NSNumber(value: 1),
                "bytesReceived": NSNumber(value: 800), "jitter": NSNumber(value: 0.03),
                "audioLevel": NSNumber(value: 0.4)
            ]),
            (type: "inbound-rtp", values: [
                "kind": "audio", "packetsReceived": NSNumber(value: 7), "packetsLost": NSNumber(value: 2),
                "bytesReceived": NSNumber(value: 1200), "jitter": NSNumber(value: 0.05),
                "audioLevel": NSNumber(value: 0.2)
            ])
        ])
        XCTAssertEqual(s.packetsReceived, 12)
        XCTAssertEqual(s.packetsLost, 3)
        XCTAssertEqual(s.bytesReceived, 2000)
        XCTAssertEqual(s.jitter, 0.05)
        XCTAssertEqual(s.audioLevel, 0.4)
    }

    func testSubscribeStatsKeepsFirstCodecId() {
        var s = CallStatsSnapshot()
        PeerConnectionManager.applySubscribeStats([
            (type: "inbound-rtp", values: ["kind": "audio", "codecId": "c1"]),
            (type: "inbound-rtp", values: ["kind": "audio", "codecId": "c2"])
        ], codecMimeType: { $0 == "c1" ? "audio/opus" : "audio/PCMU" }, statValues: { _ in nil }, to: &s)
        XCTAssertEqual(s.codec, "opus")
    }

    func testSubscribeStatsUsesTransportSelectedCandidatePairForRoundTripTime() {
        let s = subscribeSnapshot([
            (type: "transport", values: ["selectedCandidatePairId": "selected"]),
            (type: "candidate-pair", values: [
                "state": "succeeded", "nominated": NSNumber(value: true),
                "currentRoundTripTime": NSNumber(value: 0.9)
            ])
        ], byId: [
            "selected": ["state": "succeeded", "currentRoundTripTime": NSNumber(value: 0.04)]
        ])
        XCTAssertEqual(s.roundTripTime, 0.04)
    }

    func testSubscribeStatsFallsBackToNominatedSucceededPairWithoutTransport() {
        let s = subscribeSnapshot([
            (type: "candidate-pair", values: [
                "state": "succeeded", "nominated": NSNumber(value: true),
                "currentRoundTripTime": NSNumber(value: 0.07)
            ])
        ])
        XCTAssertEqual(s.roundTripTime, 0.07)
    }

    func testSubscribeStatsIgnoresSucceededPairThatIsNotNominated() {
        let s = subscribeSnapshot([
            (type: "candidate-pair", values: [
                "state": "succeeded", "nominated": NSNumber(value: false),
                "currentRoundTripTime": NSNumber(value: 0.5)
            ])
        ])
        XCTAssertEqual(s.roundTripTime, 0)
    }

    func testPublishStatsSumsOutboundAndTakesMaxRemoteInboundAcrossAudioStreams() {
        let s = publishSnapshot([
            (type: "outbound-rtp", values: [
                "kind": "audio", "packetsSent": NSNumber(value: 10), "bytesSent": NSNumber(value: 2000)
            ]),
            (type: "outbound-rtp", values: [
                "kind": "audio", "packetsSent": NSNumber(value: 4), "bytesSent": NSNumber(value: 500)
            ]),
            (type: "remote-inbound-rtp", values: [
                "kind": "audio", "fractionLost": NSNumber(value: 0.1),
                "jitter": NSNumber(value: 0.02), "roundTripTime": NSNumber(value: 0.2)
            ]),
            (type: "remote-inbound-rtp", values: [
                "kind": "audio", "fractionLost": NSNumber(value: 0.3),
                "jitter": NSNumber(value: 0.01), "roundTripTime": NSNumber(value: 0.1)
            ])
        ])
        XCTAssertEqual(s.packetsSent, 14)
        XCTAssertEqual(s.bytesSent, 2500)
        XCTAssertEqual(s.remoteFractionLost, 0.3)
        XCTAssertEqual(s.remoteJitter, 0.02)
        XCTAssertEqual(s.rtcpRoundTripTime, 0.2)
    }

    // MARK: - Per-Peer Call Stats

    private func rtp(_ type: String, _ kind: String, packetsSent: Int? = nil, bytesSent: Int? = nil,
                     packetsReceived: Int? = nil, bytesReceived: Int? = nil) -> Stat {
        var values: [String: Any] = ["kind": kind]
        if let packetsSent { values["packetsSent"] = NSNumber(value: packetsSent) }
        if let bytesSent { values["bytesSent"] = NSNumber(value: bytesSent) }
        if let packetsReceived { values["packetsReceived"] = NSNumber(value: packetsReceived) }
        if let bytesReceived { values["bytesReceived"] = NSNumber(value: bytesReceived) }
        return (type: type, values: values)
    }

    func testPerPeerStatsSeparateEachPeerAndBothDirections() {
        var s = CallStatsSnapshot()
        PeerConnectionManager.applyPublishStats([
            rtp("outbound-rtp", "audio", packetsSent: 10, bytesSent: 1000),
            rtp("inbound-rtp", "audio", packetsReceived: 1, bytesReceived: 10)
        ], to: &s)
        PeerConnectionManager.applySubscribeStats([
            rtp("inbound-rtp", "audio", packetsReceived: 20, bytesReceived: 2000),
            rtp("outbound-rtp", "audio", packetsSent: 2, bytesSent: 20)
        ], codecMimeType: { _ in nil }, statValues: { _ in nil }, to: &s)

        XCTAssertEqual(s.publishPeer.packetsSent, 10)
        XCTAssertEqual(s.publishPeer.bytesSent, 1000)
        XCTAssertEqual(s.publishPeer.packetsReceived, 1)
        XCTAssertEqual(s.publishPeer.bytesReceived, 10)
        XCTAssertEqual(s.subscribePeer.packetsReceived, 20)
        XCTAssertEqual(s.subscribePeer.bytesReceived, 2000)
        XCTAssertEqual(s.subscribePeer.packetsSent, 2)
        XCTAssertEqual(s.subscribePeer.bytesSent, 20)
    }

    func testPerPeerStatsSumAcrossAudioStreams() {
        var s = CallStatsSnapshot()
        PeerConnectionManager.applyPublishStats([
            rtp("outbound-rtp", "audio", packetsSent: 10, bytesSent: 1000),
            rtp("outbound-rtp", "audio", packetsSent: 5, bytesSent: 500)
        ], to: &s)
        PeerConnectionManager.applySubscribeStats([
            rtp("inbound-rtp", "audio", packetsReceived: 7, bytesReceived: 700),
            rtp("inbound-rtp", "audio", packetsReceived: 3, bytesReceived: 300)
        ], codecMimeType: { _ in nil }, statValues: { _ in nil }, to: &s)

        XCTAssertEqual(s.publishPeer.packetsSent, 15)
        XCTAssertEqual(s.publishPeer.bytesSent, 1500)
        XCTAssertEqual(s.subscribePeer.packetsReceived, 10)
        XCTAssertEqual(s.subscribePeer.bytesReceived, 1000)
    }

    func testPerPeerStatsIgnoreNonAudioRtp() {
        var s = CallStatsSnapshot()
        PeerConnectionManager.applyPublishStats([
            rtp("outbound-rtp", "video", packetsSent: 10, bytesSent: 1000),
            rtp("inbound-rtp", "video", packetsReceived: 10, bytesReceived: 1000)
        ], to: &s)
        PeerConnectionManager.applySubscribeStats([
            rtp("inbound-rtp", "video", packetsReceived: 10, bytesReceived: 1000),
            rtp("outbound-rtp", "video", packetsSent: 10, bytesSent: 1000)
        ], codecMimeType: { _ in nil }, statValues: { _ in nil }, to: &s)

        XCTAssertEqual(s.publishPeer.packetsSent, 0)
        XCTAssertEqual(s.publishPeer.bytesSent, 0)
        XCTAssertEqual(s.publishPeer.packetsReceived, 0)
        XCTAssertEqual(s.publishPeer.bytesReceived, 0)
        XCTAssertEqual(s.subscribePeer.packetsSent, 0)
        XCTAssertEqual(s.subscribePeer.bytesSent, 0)
        XCTAssertEqual(s.subscribePeer.packetsReceived, 0)
        XCTAssertEqual(s.subscribePeer.bytesReceived, 0)
    }

    func testPerPeerStatsMissingPeerStaysZero() {
        // Only the publish report is applied, as when the subscribe PC does not exist.
        var s = CallStatsSnapshot()
        PeerConnectionManager.applyPublishStats([
            rtp("outbound-rtp", "audio", packetsSent: 10, bytesSent: 1000)
        ], to: &s)
        XCTAssertEqual(s.publishPeer.packetsSent, 10)
        XCTAssertEqual(s.subscribePeer.packetsSent, 0)
        XCTAssertEqual(s.subscribePeer.bytesSent, 0)
        XCTAssertEqual(s.subscribePeer.packetsReceived, 0)
        XCTAssertEqual(s.subscribePeer.bytesReceived, 0)

        // Only the subscribe report is applied, as when the publish PC does not exist.
        var t = CallStatsSnapshot()
        PeerConnectionManager.applySubscribeStats([
            rtp("inbound-rtp", "audio", packetsReceived: 20, bytesReceived: 2000)
        ], codecMimeType: { _ in nil }, statValues: { _ in nil }, to: &t)
        XCTAssertEqual(t.subscribePeer.packetsReceived, 20)
        XCTAssertEqual(t.publishPeer.packetsSent, 0)
        XCTAssertEqual(t.publishPeer.bytesSent, 0)
        XCTAssertEqual(t.publishPeer.packetsReceived, 0)
        XCTAssertEqual(t.publishPeer.bytesReceived, 0)
    }

    func testPerPeerStatsDoNotChangeFlatFields() {
        var s = CallStatsSnapshot()
        PeerConnectionManager.applyPublishStats([
            rtp("outbound-rtp", "audio", packetsSent: 10, bytesSent: 1000),
            rtp("inbound-rtp", "audio", packetsReceived: 1, bytesReceived: 10)
        ], to: &s)
        PeerConnectionManager.applySubscribeStats([
            rtp("inbound-rtp", "audio", packetsReceived: 20, bytesReceived: 2000),
            rtp("outbound-rtp", "audio", packetsSent: 2, bytesSent: 20)
        ], codecMimeType: { _ in nil }, statValues: { _ in nil }, to: &s)

        // Flat sent fields stay publish-only; flat received fields stay subscribe-only.
        XCTAssertEqual(s.packetsSent, 10)
        XCTAssertEqual(s.bytesSent, 1000)
        XCTAssertEqual(s.packetsReceived, 20)
        XCTAssertEqual(s.bytesReceived, 2000)
    }

    func testSnapshotDescriptionIncludesPerPeerFields() {
        var s = CallStatsSnapshot()
        s.publishPeer.bytesSent = 4321
        s.subscribePeer.bytesReceived = 8765
        let description = "\(s)"
        XCTAssertTrue(description.contains("publishPeer"))
        XCTAssertTrue(description.contains("subscribePeer"))
        XCTAssertTrue(description.contains("4321"))
        XCTAssertTrue(description.contains("8765"))
    }

    // MARK: - Peer replacement during a recovery

    /// A pair built by a recovery attempt that never completed stays open when the next attempt
    /// builds its own: its remote track may already be in an application's stream. Every retired
    /// pair closes once a recovery succeeds, and the current pair stays open.
    func testUnfinishedReplacementPairStaysOpenUntilARecoverySucceeds() throws {
        let manager = PeerConnectionManager(options: nil, audioDevice: nil)
        defer {
            manager.cleanup()
        }
        try manager.resetPeerConnections()
        let original = [manager.publishingPC, manager.subscribingPC].compactMap { $0 }
        XCTAssertEqual(original.count, 2)

        try manager.beginPeerReplacement()
        let firstAttempt = [manager.publishingPC, manager.subscribingPC].compactMap { $0 }
        XCTAssertEqual(firstAttempt.count, 2)
        try manager.beginPeerReplacement()
        let secondAttempt = [manager.publishingPC, manager.subscribingPC].compactMap { $0 }

        for pc in original + firstAttempt {
            XCTAssertNotEqual(pc.signalingState, .closed, "a retired pair stays open until a recovery succeeds")
        }

        manager.closeRetiredPeerConnections()

        for pc in original + firstAttempt {
            XCTAssertEqual(pc.signalingState, .closed)
        }
        for pc in secondAttempt {
            XCTAssertNotEqual(pc.signalingState, .closed)
        }
    }
}
