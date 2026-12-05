import Foundation
import WebRTC

/// Protocol abstracting PeerConnectionManager for testability.
protocol PeerConnectionManagerProtocol: AnyObject, Sendable {
    var onStreamAvailable: ((RTCMediaStream, [MediaType], TrackMetadata?) -> Void)? { get set }
    var onStreamUnavailable: ((String) -> Void)? { get set }
    var onSubscribingIceConnectionStateChange: ((RTCIceConnectionState) -> Void)? { get set }
    var onPublishingIceConnectionStateChange: ((RTCIceConnectionState) -> Void)? { get set }
    var onDtmfSent: ((DtmfSentEvent) -> Void)? { get set }
    /// Called on every heartbeat `PING` the gateway sends on a data channel.
    var onHeartbeat: (() -> Void)? { get set }

    func waitForSubscribeIceConnected() async throws
    func beginPeerReplacement() throws
    func closeRetiredPeerConnections()
    func publishedStreamIds() -> [String]
    func subscribeMids() -> [String: String]
    func makeRemoteStreamContainer(streamId: String) -> RTCMediaStream

    @discardableResult
    func setupPublishingPeerConnection() throws -> RTCPeerConnection
    @discardableResult
    func setupSubscribingPeerConnection() throws -> RTCPeerConnection

    func resetPeerConnections() throws
    @discardableResult
    func reattachPublishedStreams() -> Int

    func waitForPublishIceConnected() async throws
    func answerInitialOffer(
        sdpOffer: String,
        pcType: PeerConnectionType,
        metadata: [String: TrackMetadata]?,
        streamMetadata: [String: TrackMetadata]?
    ) async throws -> String
    func addLocalTracks(audio: Bool) -> RTCMediaStream
    @discardableResult
    func removeLocalTracks(streamId: String) -> Bool
    func createPublishOffer() async throws -> String
    func applyPublishAnswer(localOffer: String, remoteAnswer: String) async throws
    func handleSubscribeSdpOffer(
        sdpOffer: String,
        sdpRevision: Int?,
        metadata: [String: TrackMetadata]?,
        streamMetadata: [String: TrackMetadata]?
    ) async throws -> String
    func handlePublishSdpOffer(sdpOffer: String, sdpRevision: Int?) async throws -> String
    func setAudioEnabled(_ enabled: Bool)
    func sendDtmf(_ tone: String, duration: Int, interToneGap: Int)
    func cleanup()
    func getCallStats(
        previousInboundBytes: Int,
        previousOutboundBytes: Int,
        previousTimestamp: TimeInterval,
        completion: @escaping (CallStatsSnapshot) -> Void
    )
}

extension PeerConnectionManager: PeerConnectionManagerProtocol {}
