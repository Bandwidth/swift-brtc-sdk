import Foundation
import WebRTC
@testable import BandwidthRTC

/// Mock PeerConnectionManager for testing BandwidthRTC without real WebRTC.
final class MockPeerConnectionManager: @unchecked Sendable, PeerConnectionManagerProtocol {

    // MARK: - Callbacks (protocol requirement)

    var onStreamAvailable: ((RTCMediaStream, [MediaType], TrackMetadata?) -> Void)?
    var onStreamUnavailable: ((String) -> Void)?
    var onSubscribingIceConnectionStateChange: ((RTCIceConnectionState) -> Void)?
    var onDtmfSent: ((DtmfSentEvent) -> Void)?

    // MARK: - Configuration

    var shouldThrowOnCreatePublishOffer: Error? = nil
    var shouldThrowOnApplyPublishAnswer: Error? = nil
    var shouldThrowOnAnswerInitialOffer: Error? = nil
    var shouldThrowOnHandleSubscribeSdpOffer: Error? = nil
    var shouldThrowOnHandlePublishSdpOffer: Error? = nil

    var answerInitialOfferResult: String = "mock-answer-sdp"
    var createPublishOfferResult: String = "mock-offer-sdp"
    var handleSubscribeSdpOfferResult: String = "mock-subscribe-answer"
    var handlePublishSdpOfferResult: String = "mock-publish-restart-answer"

    // MARK: - Concurrency support

    /// Optional delay (in milliseconds) to simulate ICE waiting on waitForPublishIceConnected.
    var waitForIceDelayMs: UInt64 = 0
    /// If set, waitForPublishIceConnected throws this error.
    var shouldThrowOnWaitForIce: Error? = nil

    // MARK: - Captured calls

    var addLocalTracksAudioArg: Bool? = nil
    var addLocalTracksCallCount = 0
    var setAudioEnabledArg: Bool? = nil
    var setAudioEnabledCallCount = 0
    var sendDtmfArg: String? = nil
    var sendDtmfDurationArg: Int? = nil
    var sendDtmfInterToneGapArg: Int? = nil
    var sendDtmfCallCount = 0
    var getCallStatsCallCount = 0
    var getCallStatsPreviousInboundBytesArgs: [Int] = []
    var getCallStatsResult = CallStatsSnapshot()
    /// cleanup() calls seen so far each time getCallStats ran; shows whether a read beat the teardown.
    var getCallStatsCleanupCallCountArgs: [Int] = []
    /// resetPeerConnections() calls seen so far each time getCallStats ran.
    var getCallStatsResetCallCountArgs: [Int] = []
    /// When false, getCallStats never calls its completion, like a read on a closed peer connection.
    var getCallStatsCompletes = true
    var cleanupCalled = false
    var cleanupCallCount = 0
    var waitForPublishIceConnectedCallCount = 0
    var resetPeerConnectionsCallCount = 0
    var reattachPublishedStreamsCallCount = 0
    var handleSubscribeSdpOfferCallCount = 0
    /// getCallStats() calls seen so far each time a subscribe offer was applied; shows whether a read beat it.
    var handleSubscribeSdpOfferGetCallStatsCallCountArgs: [Int] = []
    /// Runs while a subscribe offer is being applied, to stand in for what the offer does to the media.
    var onHandleSubscribeSdpOffer: (() -> Void)?
    var answerInitialOfferCallCount = 0
    var handlePublishSdpOfferCallCount = 0
    var handlePublishSdpOfferRevisionArg: Int? = nil
    var removeLocalTracksCallCount = 0

    // MARK: - WebRTC factory for creating stub objects

    private static let sharedFactory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory()
    }()

    // MARK: - PeerConnectionManagerProtocol

    @discardableResult
    func setupPublishingPeerConnection() throws -> RTCPeerConnection {
        // Not expected to be called when mock is injected before connect()
        fatalError("setupPublishingPeerConnection called on mock — inject mock before connect()")
    }

    @discardableResult
    func setupSubscribingPeerConnection() throws -> RTCPeerConnection {
        fatalError("setupSubscribingPeerConnection called on mock — inject mock before connect()")
    }

    /// Number of streams the mock pretends are retained; drives the replay path.
    var retainedStreamCount = 0
    var shouldThrowOnResetPeerConnections: Error? = nil

    func resetPeerConnections() throws {
        resetPeerConnectionsCallCount += 1
        if let error = shouldThrowOnResetPeerConnections { throw error }
    }

    @discardableResult
    func reattachPublishedStreams() -> Int {
        reattachPublishedStreamsCallCount += 1
        return retainedStreamCount
    }

    func waitForPublishIceConnected() async throws {
        waitForPublishIceConnectedCallCount += 1
        if let error = shouldThrowOnWaitForIce { throw error }
        if waitForIceDelayMs > 0 {
            try? await Task.sleep(nanoseconds: waitForIceDelayMs * 1_000_000)
        }
    }

    func answerInitialOffer(sdpOffer: String, pcType: PeerConnectionType) async throws -> String {
        answerInitialOfferCallCount += 1
        if let error = shouldThrowOnAnswerInitialOffer { throw error }
        return answerInitialOfferResult
    }

    /// Stream ids returned from `addLocalTracks`, so `removeLocalTracks` can report whether a
    /// given id was ever actually published - mirroring the real manager's behavior for an
    /// unknown/already-removed stream.
    private(set) var knownStreamIds: Set<String> = []

    func addLocalTracks(audio: Bool) -> RTCMediaStream {
        addLocalTracksAudioArg = audio
        addLocalTracksCallCount += 1
        retainedStreamCount += 1
        let stream = Self.sharedFactory.mediaStream(withStreamId: "mock-\(UUID().uuidString)")
        knownStreamIds.insert(stream.streamId)
        return stream
    }

    var removeLocalTracksStreamIdArg: String? = nil
    @discardableResult
    func removeLocalTracks(streamId: String) -> Bool {
        removeLocalTracksStreamIdArg = streamId
        removeLocalTracksCallCount += 1
        guard knownStreamIds.remove(streamId) != nil else { return false }
        retainedStreamCount = max(0, retainedStreamCount - 1)
        return true
    }

    func createPublishOffer() async throws -> String {
        if let error = shouldThrowOnCreatePublishOffer { throw error }
        return createPublishOfferResult
    }

    func applyPublishAnswer(localOffer: String, remoteAnswer: String) async throws {
        if let error = shouldThrowOnApplyPublishAnswer { throw error }
    }

    func handleSubscribeSdpOffer(
        sdpOffer: String,
        sdpRevision: Int?,
        metadata: [String: TrackMetadata]?,
        streamMetadata: [String: TrackMetadata]?
    ) async throws -> String {
        handleSubscribeSdpOfferCallCount += 1
        handleSubscribeSdpOfferGetCallStatsCallCountArgs.append(getCallStatsCallCount)
        onHandleSubscribeSdpOffer?()
        if let error = shouldThrowOnHandleSubscribeSdpOffer { throw error }
        return handleSubscribeSdpOfferResult
    }

    func handlePublishSdpOffer(sdpOffer: String, sdpRevision: Int?) async throws -> String {
        handlePublishSdpOfferCallCount += 1
        handlePublishSdpOfferRevisionArg = sdpRevision
        if let error = shouldThrowOnHandlePublishSdpOffer { throw error }
        return handlePublishSdpOfferResult
    }

    func setAudioEnabled(_ enabled: Bool) {
        setAudioEnabledArg = enabled
        setAudioEnabledCallCount += 1
    }

    func sendDtmf(_ tone: String, duration: Int, interToneGap: Int) {
        sendDtmfArg = tone
        sendDtmfDurationArg = duration
        sendDtmfInterToneGapArg = interToneGap
        sendDtmfCallCount += 1
    }

    func cleanup() {
        cleanupCalled = true
        cleanupCallCount += 1
        retainedStreamCount = 0
        knownStreamIds.removeAll()
    }

    func getCallStats(
        previousInboundBytes: Int,
        previousOutboundBytes: Int,
        previousTimestamp: TimeInterval,
        completion: @escaping (CallStatsSnapshot) -> Void
    ) {
        getCallStatsCallCount += 1
        getCallStatsPreviousInboundBytesArgs.append(previousInboundBytes)
        getCallStatsCleanupCallCountArgs.append(cleanupCallCount)
        getCallStatsResetCallCountArgs.append(resetPeerConnectionsCallCount)
        if getCallStatsCompletes {
            completion(getCallStatsResult)
        }
    }
}
