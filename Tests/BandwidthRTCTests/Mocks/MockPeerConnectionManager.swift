import Foundation
import WebRTC
@testable import BandwidthRTC

/// Mock PeerConnectionManager for testing BandwidthRTC without real WebRTC.
final class MockPeerConnectionManager: @unchecked Sendable, PeerConnectionManagerProtocol {

    // MARK: - Callbacks (protocol requirement)

    var onStreamAvailable: ((RTCMediaStream, [MediaType], TrackMetadata?) -> Void)?
    var onStreamUnavailable: ((String) -> Void)?
    var onSubscribingIceConnectionStateChange: ((RTCIceConnectionState) -> Void)?
    var onPublishingIceConnectionStateChange: ((RTCIceConnectionState) -> Void)?
    var onDtmfSent: ((DtmfSentEvent) -> Void)?
    var onHeartbeat: (() -> Void)?

    // MARK: - Recovery support

    var waitForSubscribeIceConnectedCallCount = 0
    var shouldThrowOnWaitForSubscribeIce: Error? = nil
    /// Runs inside waitForSubscribeIceConnected, before it returns or throws.
    var onWaitForSubscribeIce: (() -> Void)?
    /// track id -> mid reported by subscribeMids().
    var subscribeMidsResult: [String: String] = [:]

    /// When true, waitForSubscribeIceConnected waits (after onWaitForSubscribeIce ran) until
    /// `releaseSubscribeIce` lets it return or throw. Stands in for new peers still connecting.
    var holdSubscribeIce: Bool {
        get {
            iceHoldLock.lock()
            defer {
                iceHoldLock.unlock()
            }
            return holdsSubscribeIce
        }
        set {
            iceHoldLock.lock()
            holdsSubscribeIce = newValue
            iceHoldLock.unlock()
        }
    }
    private let iceHoldLock = NSLock()
    private var holdsSubscribeIce = false
    private var pendingSubscribeIce: CheckedContinuation<Void, Error>?

    func waitForSubscribeIceConnected() async throws {
        waitForSubscribeIceConnectedCallCount += 1
        onWaitForSubscribeIce?()
        if holdSubscribeIce {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                iceHoldLock.lock()
                pendingSubscribeIce = continuation
                iceHoldLock.unlock()
            }
        }
        if let error = shouldThrowOnWaitForSubscribeIce { throw error }
    }

    var isSubscribeIcePending: Bool {
        iceHoldLock.lock()
        defer {
            iceHoldLock.unlock()
        }
        return pendingSubscribeIce != nil
    }

    /// Lets a held waitForSubscribeIceConnected return, or throw `error`.
    func releaseSubscribeIce(throwing error: Error? = nil) {
        iceHoldLock.lock()
        let pending = pendingSubscribeIce
        pendingSubscribeIce = nil
        iceHoldLock.unlock()
        if let error {
            pending?.resume(throwing: error)
        } else {
            pending?.resume()
        }
    }

    var beginPeerReplacementCallCount = 0
    var closeRetiredPeerConnectionsCallCount = 0
    var shouldThrowOnBeginPeerReplacement: Error? = nil
    /// Order of peer lifecycle calls, to check that a recovery attaches new tracks before the
    /// previous peers close.
    var peerEvents: [String] = []
    /// Called with a short name for each peer lifecycle call as it happens
    /// ("beginPeerReplacement", "closeRetiredPeerConnections", "resetPeerConnections",
    /// "cleanup", "sendDtmf(<tone>)"), so a test can order them against signaling calls and
    /// the SDK's callbacks.
    var onPeerEvent: ((String) -> Void)?
    /// Runs inside answerInitialOffer, before it returns or throws. A test delivers the remote
    /// streams of a recovered subscribe offer from here, the way the real manager delivers them
    /// while the offer is applied.
    var onAnswerInitialOffer: ((PeerConnectionType) -> Void)?

    func beginPeerReplacement() throws {
        beginPeerReplacementCallCount += 1
        peerEvents.append("beginPeerReplacement")
        onPeerEvent?("beginPeerReplacement")
        if let error = shouldThrowOnBeginPeerReplacement { throw error }
    }

    func closeRetiredPeerConnections() {
        closeRetiredPeerConnectionsCallCount += 1
        peerEvents.append("closeRetiredPeerConnections")
        onPeerEvent?("closeRetiredPeerConnections")
    }

    func publishedStreamIds() -> [String] {
        return knownStreamIds.sorted()
    }

    func subscribeMids() -> [String: String] {
        return subscribeMidsResult
    }

    func makeRemoteStreamContainer(streamId: String) -> RTCMediaStream {
        return Self.sharedFactory.mediaStream(withStreamId: streamId)
    }

    /// A stand-in for a remote audio track; a local track from the shared factory, since tests
    /// cannot negotiate a real remote one.
    func makeTrack(id: String) -> RTCAudioTrack {
        let source = Self.sharedFactory.audioSource(with: nil)
        return Self.sharedFactory.audioTrack(with: source, trackId: id)
    }

    /// A stream as the subscribe peer would deliver it in didAdd: its own stream object (not the
    /// SDK's container) holding one track.
    func makeDeliveredStream(streamId: String, trackId: String) -> RTCMediaStream {
        let stream = Self.sharedFactory.mediaStream(withStreamId: streamId)
        stream.addAudioTrack(makeTrack(id: trackId))
        return stream
    }

    /// Delivers a remote stream the way the real manager does: on the main queue.
    func deliverRemoteStream(streamId: String, trackId: String, metadata: TrackMetadata? = nil) {
        let stream = makeDeliveredStream(streamId: streamId, trackId: trackId)
        DispatchQueue.main.async { [weak self] in
            self?.onStreamAvailable?(stream, [.audio], metadata)
        }
    }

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
    /// beginPeerReplacement() calls seen so far each time getCallStats ran.
    var getCallStatsBeginPeerReplacementCallCountArgs: [Int] = []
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
    /// The `trackMetadata` of the subscribe offer being applied (or last applied), as the SDK
    /// decoded it from the gateway's notification. Set before `onHandleSubscribeSdpOffer` runs.
    private(set) var handleSubscribeSdpOfferMetadataArg: [String: TrackMetadata]?
    var answerInitialOfferCallCount = 0
    var handlePublishSdpOfferCallCount = 0
    var handlePublishSdpOfferRevisionArg: Int? = nil
    var removeLocalTracksCallCount = 0
    var createPublishOfferCallCount = 0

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
        onPeerEvent?("resetPeerConnections")
        if let error = shouldThrowOnResetPeerConnections { throw error }
    }

    @discardableResult
    func reattachPublishedStreams() -> Int {
        reattachPublishedStreamsCallCount += 1
        return retainedStreamCount
    }

    /// When true, waitForPublishIceConnected waits for `releasePublishIce`.
    var holdPublishIce = false
    private var pendingPublishIce: CheckedContinuation<Void, Never>?

    var isPublishIcePending: Bool {
        iceHoldLock.lock()
        defer {
            iceHoldLock.unlock()
        }
        return pendingPublishIce != nil
    }

    /// Lets a held waitForPublishIceConnected return.
    func releasePublishIce() {
        iceHoldLock.lock()
        let pending = pendingPublishIce
        pendingPublishIce = nil
        iceHoldLock.unlock()
        pending?.resume()
    }

    func waitForPublishIceConnected() async throws {
        waitForPublishIceConnectedCallCount += 1
        if holdPublishIce {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                iceHoldLock.lock()
                pendingPublishIce = continuation
                iceHoldLock.unlock()
            }
        }
        if let error = shouldThrowOnWaitForIce { throw error }
        if waitForIceDelayMs > 0 {
            try? await Task.sleep(nanoseconds: waitForIceDelayMs * 1_000_000)
        }
    }

    /// The caller details passed with each subscribe answerInitialOffer, in order.
    private(set) var answerInitialSubscribeMetadataArgs: [(metadata: [String: TrackMetadata]?, streamMetadata: [String: TrackMetadata]?)] = []

    func answerInitialOffer(
        sdpOffer: String,
        pcType: PeerConnectionType,
        metadata: [String: TrackMetadata]?,
        streamMetadata: [String: TrackMetadata]?
    ) async throws -> String {
        answerInitialOfferCallCount += 1
        if pcType == .subscribe {
            answerInitialSubscribeMetadataArgs.append((metadata: metadata, streamMetadata: streamMetadata))
        }
        onAnswerInitialOffer?(pcType)
        if let error = shouldThrowOnAnswerInitialOffer { throw error }
        return answerInitialOfferResult
    }

    /// Stream ids returned from `addLocalTracks`, so `removeLocalTracks` can report whether a
    /// given id was ever actually published - mirroring the real manager's behavior for an
    /// unknown/already-removed stream.
    private(set) var knownStreamIds: Set<String> = []
    /// Every local stream `addLocalTracks` returned, by stream id, so a test can check that the
    /// object the application holds is the one still published.
    private(set) var localStreams: [String: RTCMediaStream] = [:]

    func addLocalTracks(audio: Bool) -> RTCMediaStream {
        addLocalTracksAudioArg = audio
        addLocalTracksCallCount += 1
        retainedStreamCount += 1
        let stream = Self.sharedFactory.mediaStream(withStreamId: "mock-\(UUID().uuidString)")
        knownStreamIds.insert(stream.streamId)
        localStreams[stream.streamId] = stream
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
        createPublishOfferCallCount += 1
        if holdCreatePublishOffer {
            holdCreatePublishOffer = false
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                iceHoldLock.lock()
                pendingCreatePublishOffer = continuation
                iceHoldLock.unlock()
            }
        }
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
        handleSubscribeSdpOfferMetadataArg = metadata
        onHandleSubscribeSdpOffer?()
        if holdSubscribeOffer {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                iceHoldLock.lock()
                pendingSubscribeOffer = continuation
                iceHoldLock.unlock()
            }
        }
        if let error = shouldThrowOnHandleSubscribeSdpOffer { throw error }
        return handleSubscribeSdpOfferResult
    }

    /// When true, handleSubscribeSdpOffer waits (after onHandleSubscribeSdpOffer ran) until
    /// `releaseSubscribeOffer` lets it return or throw. Stands in for a gateway offer that is
    /// still being applied, so its answer has not been sent.
    var holdSubscribeOffer: Bool {
        get {
            iceHoldLock.lock()
            defer {
                iceHoldLock.unlock()
            }
            return holdsSubscribeOffer
        }
        set {
            iceHoldLock.lock()
            holdsSubscribeOffer = newValue
            iceHoldLock.unlock()
        }
    }
    private var holdsSubscribeOffer = false
    private var pendingSubscribeOffer: CheckedContinuation<Void, Error>?

    var isSubscribeOfferPending: Bool {
        iceHoldLock.lock()
        defer {
            iceHoldLock.unlock()
        }
        return pendingSubscribeOffer != nil
    }

    /// Lets a held handleSubscribeSdpOffer return, or throw `error`.
    func releaseSubscribeOffer(throwing error: Error? = nil) {
        iceHoldLock.lock()
        let pending = pendingSubscribeOffer
        pendingSubscribeOffer = nil
        iceHoldLock.unlock()
        if let error {
            pending?.resume(throwing: error)
        } else {
            pending?.resume()
        }
    }

    /// When true, handlePublishSdpOffer waits for `releasePublishOffer`: a gateway publish offer
    /// still being applied.
    var holdPublishOffer = false
    private var pendingPublishOffer: CheckedContinuation<Void, Never>?

    var isPublishOfferPending: Bool {
        iceHoldLock.lock()
        defer {
            iceHoldLock.unlock()
        }
        return pendingPublishOffer != nil
    }

    func releasePublishOffer() {
        iceHoldLock.lock()
        let pending = pendingPublishOffer
        pendingPublishOffer = nil
        iceHoldLock.unlock()
        pending?.resume()
    }

    /// When true, createPublishOffer waits for `releaseCreatePublishOffer` (then sets itself
    /// false): holds a publish negotiation, such as the republish, before its offer is sent.
    var holdCreatePublishOffer = false
    private var pendingCreatePublishOffer: CheckedContinuation<Void, Never>?

    var isCreatePublishOfferPending: Bool {
        iceHoldLock.lock()
        defer {
            iceHoldLock.unlock()
        }
        return pendingCreatePublishOffer != nil
    }

    func releaseCreatePublishOffer() {
        iceHoldLock.lock()
        let pending = pendingCreatePublishOffer
        pendingCreatePublishOffer = nil
        iceHoldLock.unlock()
        pending?.resume()
    }

    func handlePublishSdpOffer(sdpOffer: String, sdpRevision: Int?) async throws -> String {
        handlePublishSdpOfferCallCount += 1
        handlePublishSdpOfferRevisionArg = sdpRevision
        if holdPublishOffer {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                iceHoldLock.lock()
                pendingPublishOffer = continuation
                iceHoldLock.unlock()
            }
        }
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
        onPeerEvent?("sendDtmf(\(tone))")
    }

    func cleanup() {
        cleanupCalled = true
        cleanupCallCount += 1
        onPeerEvent?("cleanup")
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
        getCallStatsBeginPeerReplacementCallCountArgs.append(beginPeerReplacementCallCount)
        if getCallStatsCompletes {
            completion(getCallStatsResult)
        }
    }
}
