import Foundation
import WebRTC

/// Manages the dual RTCPeerConnection architecture for BRTC.
/// - Publishing peer connection: sends local audio to the gateway.
/// - Subscribing peer connection: receives remote audio from the gateway.
final class PeerConnectionManager: NSObject, @unchecked Sendable {
    private let log = Logger.shared

    // MARK: - Peer Connection Factory (per-instance, supports custom audio device)

    private static var sslInitialized = false
    let factory: RTCPeerConnectionFactory

    // MARK: - Configuration

    private let rtcConfiguration: RTCConfiguration

    // MARK: - Peer Connections

    private(set) var publishingPC: RTCPeerConnection?
    private(set) var subscribingPC: RTCPeerConnection?

    // MARK: - Data Channels

    private var publishHeartbeatDC: RTCDataChannel?
    private var publishDiagnosticsDC: RTCDataChannel?
    private var subscribeHeartbeatDC: RTCDataChannel?
    private var subscribeDiagnosticsDC: RTCDataChannel?

    // MARK: - Stream Tracking

    private var publishedStreams: [String: RTCMediaStream] = [:]

    /// A peer pair a recovery has replaced but not yet closed; see `beginPeerReplacement()`.
    private struct RetiredPeers {
        let peerConnections: [RTCPeerConnection]
        let dataChannels: [RTCDataChannel]
    }
    /// Every pair replaced since the last successful recovery, oldest first.
    private var retiredPeers: [RetiredPeers] = []
    private var subscribedTrackMetadata: [String: TrackMetadata] = [:]
    /// Stream id to the track id the subscribe offers named for it (`a=msid:<stream> <track>`).
    /// A reported stream's details are found through this, not through the reported track's id:
    /// on a reused media section the receiver keeps an earlier call's track id.
    private var offeredTrackIds: [String: String] = [:]
    /// Caller details the gateway listed by stream id (`streamMetadata` on the offer).
    private var subscribedStreamMetadata: [String: TrackMetadata] = [:]
    private(set) var subscribeSdpRevision: Int = 0
    /// SDP revision for gateway-initiated ICE restarts on the publishing connection. Tracked
    /// separately from `subscribeSdpRevision` since the two peer connections renegotiate
    /// independently and each needs its own stale-offer check.
    private(set) var publishSdpRevision: Int = 0

    // MARK: - Callbacks

    var onStreamAvailable: ((RTCMediaStream, [MediaType], TrackMetadata?) -> Void)?
    var onStreamUnavailable: ((String) -> Void)?
    var onPublishingIceConnectionStateChange: ((RTCIceConnectionState) -> Void)?
    var onSubscribingIceConnectionStateChange: ((RTCIceConnectionState) -> Void)?
    var onDtmfSent: ((DtmfSentEvent) -> Void)?

    /// Called on every heartbeat `PING` the gateway sends on a data channel.
    var onHeartbeat: (() -> Void)?

    // ICE connected flag — used to await publish PC readiness before offerSdp
    private(set) var publishIceConnected = false
    /// Same for the subscribe peer; a recovery is complete only once both peers are connected.
    private(set) var subscribeIceConnected = false

    /// Whether a retained track can be re-attached as-is. A seam for tests, which have no way to
    /// synthesize an ended local audio track.
    var isTrackLive: (RTCMediaStreamTrack) -> Bool = { $0.readyState == .live }

    // MARK: - Init

    init(options: RtcOptions?, audioDevice: (any RTCAudioDevice)? = nil) {
        if !Self.sslInitialized {
            RTCInitializeSSL()
            Self.sslInitialized = true
        }
        if let audioDevice {
            self.factory = RTCPeerConnectionFactory(
                encoderFactory: nil,
                decoderFactory: nil,
                audioDevice: audioDevice
            )
        } else {
            self.factory = RTCPeerConnectionFactory()
        }

        let config = RTCConfiguration()
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.sdpSemantics = .unifiedPlan
        config.iceServers = options?.iceServers ?? []

        if let policy = options?.iceTransportPolicy {
            config.iceTransportPolicy = policy
        } else {
            config.iceTransportPolicy = .all
        }

        self.rtcConfiguration = config
        super.init()
    }

    // MARK: - Peer Connection Setup

    @discardableResult
    func setupPublishingPeerConnection() throws -> RTCPeerConnection {
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: nil
        )

        guard let pc = factory.peerConnection(
            with: rtcConfiguration,
            constraints: constraints,
            delegate: self
        ) else {
            throw BandwidthRTCError.connectionFailed("Failed to create publishing peer connection")
        }

        // Don't pre-create data channels — all data channels (__heartbeat__, __diagnostics__)
        // are created by the server in-band via the SDP and received via
        // the ondatachannel / didOpen delegate callback.

        self.publishingPC = pc
        log.debug("Publishing peer connection created")
        return pc
    }

    @discardableResult
    func setupSubscribingPeerConnection() throws -> RTCPeerConnection {
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: nil
        )

        guard let pc = factory.peerConnection(
            with: rtcConfiguration,
            constraints: constraints,
            delegate: self
        ) else {
            throw BandwidthRTCError.connectionFailed("Failed to create subscribing peer connection")
        }

        // Don't pre-create data channels on the subscribe PC.
        // The server's SDP includes an m=application section that handles
        // data channel setup in-band. Pre-creating negotiated (out-of-band)
        // data channels conflicts with the server's SDP and causes
        // setRemoteDescription to hang in WebRTC M114.

        self.subscribingPC = pc
        log.debug("Subscribing peer connection created (no pre-created data channels)")
        return pc
    }

    /// Wait for the publish peer connection's ICE to reach connected/completed.
    /// This ensures the server is ready to accept offerSdp after the initial handshake.
    /// Throws `BandwidthRTCError.publishFailed` if ICE does not connect within 10 seconds.
    func waitForPublishIceConnected() async throws {
        if publishIceConnected {
            log.debug("Publish ICE already connected, skipping wait")
            return
        }
        // Poll until ICE is connected/completed — avoids a single stored continuation
        // being overwritten if multiple callers wait concurrently.
        let timeoutSeconds: TimeInterval = 10
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !publishIceConnected {
            if Date() >= deadline {
                throw BandwidthRTCError.publishFailed("ICE connection timed out after \(Int(timeoutSeconds))s")
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Wait for the subscribe peer connection's ICE to reach connected/completed, polling like
    /// `waitForPublishIceConnected`. Throws `BandwidthRTCError.connectionFailed` after 10 seconds.
    func waitForSubscribeIceConnected() async throws {
        let timeoutSeconds: TimeInterval = 10
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !subscribeIceConnected {
            if Date() >= deadline {
                throw BandwidthRTCError.connectionFailed("Subscribe ICE connection timed out after \(Int(timeoutSeconds))s")
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    // MARK: - Initial SDP Handshake

    /// Answer an initial SDP offer from the server (no tracks attached).
    /// Called during connect/init for both publish and subscribe PCs.
    func answerInitialOffer(
        sdpOffer: String,
        pcType: PeerConnectionType,
        metadata: [String: TrackMetadata]? = nil,
        streamMetadata: [String: TrackMetadata]? = nil
    ) async throws -> String {
        // A subscribe offer can carry a call already (a session in a call): its details are kept
        // for the stream the offer adds, as for a later offer
        if pcType == .subscribe {
            if let metadata {
                subscribedTrackMetadata.merge(metadata) { _, new in new }
            }
            if let streamMetadata {
                subscribedStreamMetadata.merge(streamMetadata) { _, new in new }
            }
            offeredTrackIds.merge(Self.msidTrackIds(in: sdpOffer)) { _, new in new }
        }
        let pc: RTCPeerConnection?
        switch pcType {
        case .publish: pc = publishingPC
        case .subscribe: pc = subscribingPC
        }

        guard let pc else {
            throw BandwidthRTCError.sdpNegotiationFailed("\(pcType) peer connection not available")
        }

        let offer = RTCSessionDescription(type: .offer, sdp: sdpOffer)

        // setRemoteDescription
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(offer) { error in
                if let error {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }

        // createAnswer + setLocalDescription
        let answerConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let answerSdp: String = try await withCheckedThrowingContinuation { continuation in
            pc.answer(for: answerConstraints) { sdp, error in
                if let error {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                    return
                }
                guard let sdp else {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed("No SDP answer generated"))
                    return
                }
                pc.setLocalDescription(sdp) { error in
                    if let error {
                        continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                    } else {
                        continuation.resume(returning: sdp.sdp)
                    }
                }
            }
        }

        return answerSdp
    }

    // MARK: - Publishing

    /// Add local audio tracks to the publishing peer connection.
    func addLocalTracks(audio: Bool) -> RTCMediaStream {
        guard let pc = publishingPC else {
            fatalError("Publishing peer connection not set up")
        }

        let streamId = UUID().uuidString
        let stream = factory.mediaStream(withStreamId: streamId)

        if audio {
            let audioSource = factory.audioSource(with: nil)
            let audioTrack = factory.audioTrack(with: audioSource, trackId: "audio-\(streamId)")
            stream.addAudioTrack(audioTrack)
            pc.add(audioTrack, streamIds: [streamId])
            log.debug("Added audio track to publishing PC")
        } else {
            log.debug("addLocalTracks called with audio=false")
        }

        publishedStreams[streamId] = stream
        return stream
    }

    /// Create a client-initiated SDP offer for the publish PC (after tracks are added).
    /// Uses createOffer (not createAnswer) because this is a client-originated renegotiation.
    func createPublishOffer() async throws -> String {
        guard let pc = publishingPC else {
            throw BandwidthRTCError.publishFailed("Publishing peer connection not available")
        }

        // send-only publish PC
        let offerConstraints = RTCMediaConstraints(
            mandatoryConstraints: [
                kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueFalse,
                kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueFalse,
            ],
            optionalConstraints: nil
        )

        let offerSdp: String = try await withCheckedThrowingContinuation { continuation in
            pc.offer(for: offerConstraints) { sdp, error in
                if let error {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                    return
                }
                guard let sdp else {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed("No SDP offer generated"))
                    return
                }
                Self.verifyTelephoneEvent(in: sdp.sdp)
                continuation.resume(returning: sdp.sdp)
            }
        }

        log.debug("Publish SDP offer created (client-initiated)")
        return offerSdp
    }

    /// Verifies that WebRTC included `telephone-event/8000` in the publish offer.
    ///
    /// WebRTC adds telephone-event to every audio offer by default, and the gateway echoes
    /// it back in its answer, so DTMF is negotiated automatically — no SDP manipulation
    /// needed. This is a diagnostic only: if the warning ever fires, the local WebRTC stack
    /// is not offering DTMF on its own, which points at the binary/OS rather than this SDK
    /// (a useful signal when investigating DTMF failures on a specific iOS version).
    private static func verifyTelephoneEvent(in sdp: String) {
        guard !sdp.contains("telephone-event") else { return }
        Logger.shared.warn("Publish offer has no telephone-event codec — DTMF will not negotiate")
    }

    /// Apply the server's SDP answer to the publish PC after offerSdp returns.
    /// Sets local description (our offer) then remote description (server answer).
    func applyPublishAnswer(localOffer: String, remoteAnswer: String) async throws {
        guard let pc = publishingPC else {
            throw BandwidthRTCError.publishFailed("Publishing peer connection not available")
        }

        let offer = RTCSessionDescription(type: .offer, sdp: localOffer)
        let answer = RTCSessionDescription(type: .answer, sdp: remoteAnswer)

        // setLocalDescription(our offer)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(offer) { error in
                if let error {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }

        // setRemoteDescription(server's answer)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(answer) { error in
                if let error {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }

        log.debug("Publish SDP answer applied (local offer + remote answer)")
    }

    // MARK: - Subscribing

    /// Handle an incoming SDP offer for the subscribing peer connection.
    /// No SDP munging — raw SDP is passed directly.
    /// Returns the SDP answer string to send back to the server.
    func handleSubscribeSdpOffer(
        sdpOffer: String,
        sdpRevision: Int?,
        metadata: [String: TrackMetadata]?,
        streamMetadata: [String: TrackMetadata]? = nil
    ) async throws -> String {
        let effectiveRevision = sdpRevision ?? (subscribeSdpRevision + 1)

        // Reject stale offers (but always accept the first one)
        guard effectiveRevision > subscribeSdpRevision || subscribeSdpRevision == 0 else {
            log.warn("Rejecting stale SDP offer (revision \(effectiveRevision) <= \(subscribeSdpRevision))")
            throw BandwidthRTCError.sdpNegotiationFailed("Stale SDP offer")
        }

        if subscribeSdpRevision == 0 {
            log.debug("Accepting first subscribe SDP offer (revision 0→\(effectiveRevision))")
        }

        guard let pc = subscribingPC else {
            throw BandwidthRTCError.sdpNegotiationFailed("Subscribing peer connection not available")
        }

        log.debug("[subscribe] Handling offer (revision=\(effectiveRevision), signalingState=\(pc.signalingState.rawValue))")

        // Update track metadata (keyed by track id, populated during the delegate callback)
        if let metadata {
            subscribedTrackMetadata.merge(metadata) { _, new in new }
        }
        if let streamMetadata {
            subscribedStreamMetadata.merge(streamMetadata) { _, new in new }
        }
        offeredTrackIds.merge(Self.msidTrackIds(in: sdpOffer)) { _, new in new }

        // No SDP munging — pass raw SDP directly
        let offer = RTCSessionDescription(type: .offer, sdp: sdpOffer)

        // Step 1: setRemoteDescription
        log.debug("[subscribe] Step 1: setRemoteDescription...")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(offer) { error in
                if let error {
                    self.log.error("[subscribe] setRemoteDescription FAILED: \(error.localizedDescription)")
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                } else {
                    self.log.debug("[subscribe] Step 1: setRemoteDescription SUCCESS")
                    continuation.resume()
                }
            }
        }

        // Step 2: createAnswer
        log.debug("[subscribe] Step 2: createAnswer...")
        let answerConstraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: nil
        )

        let answerSdp: String = try await withCheckedThrowingContinuation { continuation in
            pc.answer(for: answerConstraints) { sdp, error in
                if let error {
                    self.log.error("[subscribe] createAnswer FAILED: \(error.localizedDescription)")
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                    return
                }

                guard let sdp else {
                    self.log.error("[subscribe] createAnswer returned nil")
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed("No SDP answer generated"))
                    return
                }

                // Step 3: setLocalDescription — no SDP munging
                self.log.debug("[subscribe] Step 3: setLocalDescription...")
                pc.setLocalDescription(sdp) { error in
                    if let error {
                        self.log.error("[subscribe] setLocalDescription FAILED: \(error.localizedDescription)")
                        continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                    } else {
                        self.log.debug("[subscribe] Step 3: setLocalDescription SUCCESS")
                        continuation.resume(returning: sdp.sdp)
                    }
                }
            }
        }

        subscribeSdpRevision = effectiveRevision
        log.debug("[subscribe] Complete (revision=\(effectiveRevision))")
        return answerSdp
    }

    /// Handle a gateway-initiated ICE restart offer on the publishing peer connection. Mirrors
    /// `handleSubscribeSdpOffer`'s stale-revision rejection, but against the publish PC and its
    /// own revision counter - the gateway answers this the same way it answers a subscribe
    /// offer, just addressed to the other peer connection.
    func handlePublishSdpOffer(sdpOffer: String, sdpRevision: Int?) async throws -> String {
        let effectiveRevision = sdpRevision ?? (publishSdpRevision + 1)

        guard effectiveRevision > publishSdpRevision || publishSdpRevision == 0 else {
            log.warn("Rejecting stale publish SDP offer (revision \(effectiveRevision) <= \(publishSdpRevision))")
            throw BandwidthRTCError.sdpNegotiationFailed("Stale SDP offer")
        }

        guard let pc = publishingPC else {
            throw BandwidthRTCError.sdpNegotiationFailed("Publishing peer connection not available")
        }

        log.debug("[publish] Handling gateway ICE-restart offer (revision=\(effectiveRevision))")

        let offer = RTCSessionDescription(type: .offer, sdp: sdpOffer)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(offer) { error in
                if let error {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }

        let answerConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let answerSdp: String = try await withCheckedThrowingContinuation { continuation in
            pc.answer(for: answerConstraints) { sdp, error in
                if let error {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                    return
                }
                guard let sdp else {
                    continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed("No SDP answer generated"))
                    return
                }
                pc.setLocalDescription(sdp) { error in
                    if let error {
                        continuation.resume(throwing: BandwidthRTCError.sdpNegotiationFailed(error.localizedDescription))
                    } else {
                        continuation.resume(returning: sdp.sdp)
                    }
                }
            }
        }

        publishSdpRevision = effectiveRevision
        log.debug("[publish] ICE-restart offer handled (revision=\(effectiveRevision))")
        return answerSdp
    }

    // MARK: - Media Control

    /// Remove local tracks for the given stream from the publishing peer connection.
    /// After calling this, renegotiate by creating a new offer via `createPublishOffer`.
    /// Returns whether a published stream matched `streamId` - `false` means this was a no-op,
    /// so the caller can skip renegotiating for a stream it never actually had.
    @discardableResult
    func removeLocalTracks(streamId: String) -> Bool {
        guard let pc = publishingPC, let stream = publishedStreams[streamId] else {
            log.warn("removeLocalTracks: stream \(streamId) not found")
            return false
        }

        for track in (stream.audioTracks as [RTCMediaStreamTrack]) {
            let matchingTransceivers = pc.transceivers.filter { $0.sender.track?.trackId == track.trackId }
            for transceiver in matchingTransceivers {
                pc.removeTrack(transceiver.sender)
                transceiver.stopInternal()
                log.debug("Removed and stopped transceiver for track \(track.trackId)")
            }
            // Disable the track (native equivalent of track.stop())
            track.isEnabled = false
        }

        publishedStreams.removeValue(forKey: streamId)
        log.debug("Removed local tracks for stream \(streamId)")
        return true
    }

    func setAudioEnabled(_ enabled: Bool) {
        for (_, stream) in publishedStreams {
            for track in stream.audioTracks {
                track.isEnabled = enabled
            }
        }
    }

    // MARK: - DTMF

    private static let validDtmfTones = Set("0123456789ABCDabcd#*")

    func sendDtmf(_ tone: String, duration: Int, interToneGap: Int) {
        guard let pc = publishingPC else { return }

        for sender in pc.senders {
            guard let track = sender.track, track.kind == "audio", let dtmfSender = sender.dtmfSender else { continue }
            // Skip senders that aren't ready (e.g. telephone-event not yet negotiated) and keep
            // scanning — bailing here would silently drop DTMF when a not-ready sender comes first.
            guard dtmfSender.canInsertDtmf else { continue }
            dtmfSender.insertDtmf(
                tone,
                duration: TimeInterval(duration) / 1000.0,
                interToneGap: TimeInterval(interToneGap) / 1000.0
            )
            log.debug("Sent DTMF: \(tone) (duration: \(duration)ms, interToneGap: \(interToneGap)ms)")

            if let streamId = publishedStreams.first(where: { $0.value.audioTracks.contains { $0.trackId == track.trackId } })?.key {
                // insertDtmf is fire-and-forget with no completion signal from WebRTC, so this
                // reports tones as queued rather than as actually played (unlike the browser's
                // native "tonechange" event, which iOS WebRTC has no equivalent for).
                for character in tone where Self.validDtmfTones.contains(character) {
                    onDtmfSent?(DtmfSentEvent(tone: String(character), streamId: streamId))
                }
            }
            return
        }
        log.warn("No ready DTMF sender found for DTMF")
    }

    // MARK: - Audio Stats

    private var audioStatsTask: Task<Void, Never>?

    /// Start periodic logging of audio stats (inbound audio level, packets received, etc.)
    func startAudioStatsLogging(interval: TimeInterval = 3.0) {
        audioStatsTask?.cancel()
        audioStatsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { break }
                self.logAudioStats()
            }
        }
    }

    func stopAudioStatsLogging() {
        audioStatsTask?.cancel()
        audioStatsTask = nil
    }

    private func logAudioStats() {
        // Check subscribe PC for inbound audio
        subscribingPC?.statistics { report in
            for stat in report.statistics.values {
                if stat.type == "inbound-rtp" {
                    if let kind = stat.values["kind"] as? String, kind == "audio" {
                        let packetsReceived = stat.values["packetsReceived"] as? NSNumber ?? 0
                        let bytesReceived = stat.values["bytesReceived"] as? NSNumber ?? 0
                        let audioLevel = stat.values["audioLevel"] as? NSNumber
                        let totalAudioEnergy = stat.values["totalAudioEnergy"] as? NSNumber
                        let jitter = stat.values["jitter"] as? NSNumber
                        self.log.trace("[audio-stats] INBOUND: packets=\(packetsReceived), bytes=\(bytesReceived), audioLevel=\(audioLevel?.stringValue ?? "n/a"), energy=\(totalAudioEnergy?.stringValue ?? "n/a"), jitter=\(jitter?.stringValue ?? "?")")
                    }
                }
            }
        }

        // Check publish PC for outbound audio
        publishingPC?.statistics { report in
            for stat in report.statistics.values {
                if stat.type == "outbound-rtp" {
                    if let kind = stat.values["kind"] as? String, kind == "audio" {
                        let packetsSent = stat.values["packetsSent"] as? NSNumber ?? 0
                        let bytesSent = stat.values["bytesSent"] as? NSNumber ?? 0
                        self.log.trace("[audio-stats] OUTBOUND: packets=\(packetsSent), bytes=\(bytesSent)")
                    }
                }
            }
        }
    }

    // MARK: - Structured Stats

    /// Gather structured call statistics from both peer connections.
    func getCallStats(
        previousInboundBytes: Int,
        previousOutboundBytes: Int,
        previousTimestamp: TimeInterval,
        completion: @escaping (CallStatsSnapshot) -> Void
    ) {
        var snapshot = CallStatsSnapshot()
        let group = DispatchGroup()

        // Inbound stats from subscribe PC
        if let subPC = subscribingPC {
            group.enter()
            subPC.statistics { report in
                Self.applySubscribeStats(
                    report.statistics.values.map { (type: $0.type, values: $0.values) },
                    codecMimeType: { report.statistics[$0]?.values["mimeType"] as? String },
                    statValues: { report.statistics[$0]?.values },
                    to: &snapshot
                )
                group.leave()
            }
        }

        // Outbound stats from publish PC
        if let pubPC = publishingPC {
            group.enter()
            pubPC.statistics { report in
                Self.applyPublishStats(
                    report.statistics.values.map { (type: $0.type, values: $0.values) },
                    to: &snapshot
                )
                group.leave()
            }
        }

        group.notify(queue: .main) {
            snapshot.timestamp = Date().timeIntervalSince1970

            // Calculate bitrate from delta
            let timeDelta = snapshot.timestamp - previousTimestamp
            if timeDelta > 0 && previousTimestamp > 0 {
                let inDelta = max(0, snapshot.bytesReceived - previousInboundBytes)
                let outDelta = max(0, snapshot.bytesSent - previousOutboundBytes)
                snapshot.inboundBitrate = (Double(inDelta) * 8.0) / timeDelta
                snapshot.outboundBitrate = (Double(outDelta) * 8.0) / timeDelta
            }

            completion(snapshot)
        }
    }

    /// Parse subscribe-PC stats (inbound-rtp, outbound-rtp, transport, candidate-pair, codec) into the snapshot.
    static func applySubscribeStats(
        _ stats: [(type: String, values: [String: Any])],
        codecMimeType: (String) -> String?,
        statValues: (String) -> [String: Any]?,
        to snapshot: inout CallStatsSnapshot
    ) {
        var codecId: String?
        var selectedPairId: String?
        var fallbackPair: [String: Any]?

        for stat in stats {
            // With several audio streams (e.g. a conference), counters are summed and quality fields keep the highest value.
            if stat.type == "inbound-rtp",
               let kind = stat.values["kind"] as? String, kind == "audio" {
                let packetsReceived = (stat.values["packetsReceived"] as? NSNumber)?.intValue ?? 0
                let bytesReceived = (stat.values["bytesReceived"] as? NSNumber)?.intValue ?? 0
                snapshot.packetsReceived += packetsReceived
                snapshot.packetsLost += (stat.values["packetsLost"] as? NSNumber)?.intValue ?? 0
                snapshot.bytesReceived += bytesReceived
                snapshot.subscribePeer.packetsReceived += packetsReceived
                snapshot.subscribePeer.bytesReceived += bytesReceived
                snapshot.jitter = max(snapshot.jitter, (stat.values["jitter"] as? NSNumber)?.doubleValue ?? 0)
                snapshot.audioLevel = max(snapshot.audioLevel, (stat.values["audioLevel"] as? NSNumber)?.doubleValue ?? 0)
                if codecId == nil {
                    codecId = stat.values["codecId"] as? String
                }
            }

            // Normally 0 on a receive-only peer; the flat sent fields stay publish-only.
            if stat.type == "outbound-rtp",
               let kind = stat.values["kind"] as? String, kind == "audio" {
                snapshot.subscribePeer.packetsSent += (stat.values["packetsSent"] as? NSNumber)?.intValue ?? 0
                snapshot.subscribePeer.bytesSent += (stat.values["bytesSent"] as? NSNumber)?.intValue ?? 0
            }

            if stat.type == "transport",
               let id = stat.values["selectedCandidatePairId"] as? String {
                selectedPairId = id
            }

            // Fallback when no transport stat names the selected pair.
            if stat.type == "candidate-pair",
               let state = stat.values["state"] as? String, state == "succeeded",
               (stat.values["nominated"] as? NSNumber)?.boolValue == true {
                fallbackPair = stat.values
            }
        }

        let activePair = selectedPairId.flatMap { statValues($0) } ?? fallbackPair
        snapshot.roundTripTime = (activePair?["currentRoundTripTime"] as? NSNumber)?.doubleValue ?? 0

        // Resolve codec name
        if let codecId, let mimeType = codecMimeType(codecId) {
            snapshot.codec = mimeType.replacingOccurrences(of: "audio/", with: "")
        }
    }

    /// Parse publish-PC stats (outbound-rtp, inbound-rtp, remote-inbound-rtp) into the snapshot.
    static func applyPublishStats(
        _ stats: [(type: String, values: [String: Any])],
        to snapshot: inout CallStatsSnapshot
    ) {
        for stat in stats {
            if stat.type == "outbound-rtp",
               let kind = stat.values["kind"] as? String, kind == "audio" {
                let packetsSent = (stat.values["packetsSent"] as? NSNumber)?.intValue ?? 0
                let bytesSent = (stat.values["bytesSent"] as? NSNumber)?.intValue ?? 0
                snapshot.packetsSent += packetsSent
                snapshot.bytesSent += bytesSent
                snapshot.publishPeer.packetsSent += packetsSent
                snapshot.publishPeer.bytesSent += bytesSent
            }

            // Normally 0 on a send-only peer; the flat received fields stay subscribe-only.
            if stat.type == "inbound-rtp",
               let kind = stat.values["kind"] as? String, kind == "audio" {
                snapshot.publishPeer.packetsReceived += (stat.values["packetsReceived"] as? NSNumber)?.intValue ?? 0
                snapshot.publishPeer.bytesReceived += (stat.values["bytesReceived"] as? NSNumber)?.intValue ?? 0
            }

            if stat.type == "remote-inbound-rtp",
               let kind = stat.values["kind"] as? String, kind == "audio" {
                snapshot.remoteFractionLost = max(snapshot.remoteFractionLost, (stat.values["fractionLost"] as? NSNumber)?.doubleValue ?? 0)
                snapshot.remoteJitter = max(snapshot.remoteJitter, (stat.values["jitter"] as? NSNumber)?.doubleValue ?? 0)
                snapshot.rtcpRoundTripTime = max(snapshot.rtcpRoundTripTime, (stat.values["roundTripTime"] as? NSNumber)?.doubleValue ?? 0)
            }
        }
    }

    // MARK: - Cleanup

    func cleanup() {
        closeRetiredPeerConnections()
        closePeerConnections()

        // Stop all tracks
        for (_, stream) in publishedStreams {
            for track in stream.audioTracks { track.isEnabled = false }
        }
        publishedStreams.removeAll()
        log.info("Peer connections cleaned up")
    }

    /// Close the current peer connections and data channels, leaving published streams retained.
    private func closePeerConnections() {
        stopAudioStatsLogging()
        subscribedTrackMetadata.removeAll()
        offeredTrackIds.removeAll()
        subscribedStreamMetadata.removeAll()

        for dc in [publishHeartbeatDC, publishDiagnosticsDC, subscribeHeartbeatDC, subscribeDiagnosticsDC].compactMap({ $0 }) {
            log.debug("Closing data channel: \(dc.label)")
            dc.close()
        }
        publishHeartbeatDC = nil
        publishDiagnosticsDC = nil
        subscribeHeartbeatDC = nil
        subscribeDiagnosticsDC = nil

        publishingPC?.close()
        subscribingPC?.close()
        publishingPC = nil
        subscribingPC = nil

        resetNegotiationState()
    }

    private func resetNegotiationState() {
        subscribeSdpRevision = 0
        publishSdpRevision = 0
        publishIceConnected = false
        subscribeIceConnected = false
    }

    /// Builds a new peer pair for a recovery while the current pair stays open, so the remote
    /// tracks the application's streams hold are not ended before the new ones are attached.
    /// The previous pair is kept until `closeRetiredPeerConnections()`. If an earlier recovery
    /// attempt built a pair that never completed, that unfinished pair is retired too rather than
    /// closed: its remote track may already be in an application's stream, and it stays live
    /// until a later pair's track replaces it. Events from a retired pair are ignored: the
    /// delegate only acts for the current `publishingPC`/`subscribingPC`.
    func beginPeerReplacement() throws {
        retiredPeers.append(RetiredPeers(
            peerConnections: [publishingPC, subscribingPC].compactMap { $0 },
            dataChannels: [publishHeartbeatDC, publishDiagnosticsDC, subscribeHeartbeatDC, subscribeDiagnosticsDC].compactMap { $0 }
        ))
        stopAudioStatsLogging()
        subscribedTrackMetadata.removeAll()
        offeredTrackIds.removeAll()
        subscribedStreamMetadata.removeAll()
        publishHeartbeatDC = nil
        publishDiagnosticsDC = nil
        subscribeHeartbeatDC = nil
        subscribeDiagnosticsDC = nil
        publishingPC = nil
        subscribingPC = nil
        resetNegotiationState()
        try setupPublishingPeerConnection()
        try setupSubscribingPeerConnection()
        log.info("Replacement peer connections built; previous pair still open")
    }

    /// Closes every pair `beginPeerReplacement()` retired. A no-op when none is waiting.
    func closeRetiredPeerConnections() {
        guard !retiredPeers.isEmpty else {
            return
        }
        let retired = retiredPeers
        retiredPeers = []
        for pair in retired {
            for dc in pair.dataChannels {
                dc.close()
            }
            for pc in pair.peerConnections {
                pc.close()
            }
        }
        log.info("Previous peer connections closed (\(retired.count) pair(s))")
    }

    /// msid of every published stream, for `recoverSession`.
    func publishedStreamIds() -> [String] {
        return publishedStreams.keys.sorted()
    }

    /// Remote track id to the mid of the subscribe m-section it was negotiated on, for every
    /// subscribe transceiver that has both. Read before the peers are reset for a recovery.
    func subscribeMids() -> [String: String] {
        guard let pc = subscribingPC else {
            return [:]
        }
        var mids: [String: String] = [:]
        for transceiver in pc.transceivers where !transceiver.mid.isEmpty {
            mids[transceiver.receiver.track?.trackId ?? ""] = transceiver.mid
        }
        mids.removeValue(forKey: "")
        return mids
    }

    /// An empty stream owned by this manager's factory, which outlives every peer connection. The
    /// SDK puts each remote call track into one of these so the stream the application holds is
    /// never one a peer connection owns.
    func makeRemoteStreamContainer(streamId: String) -> RTCMediaStream {
        return factory.mediaStream(withStreamId: streamId)
    }

    /// Discard the dead peer connections and build fresh ones for a reconnect, keeping the
    /// factory, audio device, and retained published streams.
    func resetPeerConnections() throws {
        closeRetiredPeerConnections()
        closePeerConnections()
        try setupPublishingPeerConnection()
        try setupSubscribingPeerConnection()
        log.info("Peer connections reset for reconnect")
    }

    /// Re-attach every retained published stream to the current publishing peer connection.
    /// Returns the number of streams re-attached - zero when nothing was ever published, which
    /// lets the caller skip renegotiation entirely on a first connect.
    @discardableResult
    func reattachPublishedStreams() -> Int {
        guard let pc = publishingPC else { return 0 }

        for (streamId, stream) in publishedStreams {
            for track in stream.audioTracks {
                let liveTrack: RTCAudioTrack
                if isTrackLive(track) {
                    // Reused as it is, so a muted mic stays muted
                    liveTrack = track
                } else {
                    // A track that ended while disconnected produces a sender that never sends
                    // RTP, so the gateway never sees media even though the SDP looks correct.
                    // Re-acquire it from the factory instead of re-attaching the dead one, and
                    // carry the mute state (`isEnabled`) over to it.
                    log.info("Re-acquiring ended audio track \(track.trackId)")
                    let source = factory.audioSource(with: nil)
                    liveTrack = factory.audioTrack(with: source, trackId: track.trackId)
                    liveTrack.isEnabled = track.isEnabled
                    stream.removeAudioTrack(track)
                    stream.addAudioTrack(liveTrack)
                }
                pc.add(liveTrack, streamIds: [streamId])
            }
        }

        if !publishedStreams.isEmpty {
            log.info("Re-attached \(publishedStreams.count) published stream(s)")
        }
        return publishedStreams.count
    }

}

// MARK: - RTCPeerConnectionDelegate

extension PeerConnectionManager: RTCPeerConnectionDelegate {

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        log.debug("Signaling state: \(stateChanged.rawValue)")
    }

    // Stream added and removed are delivered to the client with DispatchQueue.main.async. The
    // client's recovery depends on that queue: it waits for the events queued while an offer is
    // applied by hopping to the main queue (BandwidthRTCClient.awaitQueuedStreamEvents()). Deliver
    // them on another queue and that wait must change with it.
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        let pcType = peerConnection === publishingPC ? "publish" : peerConnection === subscribingPC ? "subscribe" : "unknown"
        log.info("Stream added on \(pcType) PC: \(stream.streamId) (audio=\(stream.audioTracks.count), video=\(stream.videoTracks.count))")

        // Log audio track details for debugging
        for track in stream.audioTracks {
            log.debug("  Audio track: \(track.trackId), enabled=\(track.isEnabled), state=\(track.readyState.rawValue)")
        }

        var mediaTypes: [MediaType] = []
        if !stream.audioTracks.isEmpty { mediaTypes.append(.audio) }

        // The call's details, found through the offer's own SDP; each entry is used once
        let trackMetadata = takeTrackMetadata(
            forStreamId: stream.streamId,
            receiverTrackId: stream.audioTracks.first?.trackId
        )

        DispatchQueue.main.async { [weak self] in
            self?.onStreamAvailable?(stream, mediaTypes, trackMetadata)
        }
    }

    /// The details for a reported stream, in order: the gateway's `streamMetadata` entry for the
    /// stream id, then the `trackMetadata` entry under the track id the subscribe offer named for
    /// that stream (`a=msid`), then the one under the id of the track the receiver reported. The
    /// receiver's id comes last because a reused receiver keeps an earlier call's track id, so an
    /// entry left under it would be that call's. Every one of these entries is removed, so nothing
    /// stays pending; nil if none is listed.
    private func takeTrackMetadata(forStreamId streamId: String, receiverTrackId: String?) -> TrackMetadata? {
        let byStream = subscribedStreamMetadata.removeValue(forKey: streamId)
        var byOfferedTrack: TrackMetadata?
        if let offeredTrackId = offeredTrackIds[streamId] {
            byOfferedTrack = subscribedTrackMetadata.removeValue(forKey: offeredTrackId)
        }
        var byReceiverTrack: TrackMetadata?
        if let receiverTrackId {
            byReceiverTrack = subscribedTrackMetadata.removeValue(forKey: receiverTrackId)
        }
        return byStream ?? byOfferedTrack ?? byReceiverTrack
    }

    /// Stream id to track id from every `a=msid:<stream id> <track id>` line of an SDP.
    static func msidTrackIds(in sdp: String) -> [String: String] {
        var trackIds: [String: String] = [:]
        for line in sdp.components(separatedBy: CharacterSet.newlines) where line.hasPrefix("a=msid:") {
            let parts = line.dropFirst("a=msid:".count).split(separator: " ")
            guard parts.count >= 2 else {
                continue
            }
            trackIds[String(parts[0])] = String(parts[1])
        }
        return trackIds
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {
        log.info("Stream removed: \(stream.streamId)")
        // Only the current subscribing peer reports a call that ended. A pair retired by a
        // recovery is closed as the recovery completes; what it reports changes nothing.
        guard peerConnection === subscribingPC else {
            log.debug("Stream removal on a retired peer connection - ignored")
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.onStreamUnavailable?(stream.streamId)
        }
    }

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {
        log.debug("Negotiation needed")
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        let pcType = peerConnection === publishingPC ? "publish" : peerConnection === subscribingPC ? "subscribe" : "unknown"
        let stateDesc: String
        switch newState {
        case .new: stateDesc = "new"
        case .checking: stateDesc = "checking"
        case .connected: stateDesc = "connected"
        case .completed: stateDesc = "completed"
        case .failed: stateDesc = "FAILED"
        case .disconnected: stateDesc = "disconnected"
        case .closed: stateDesc = "closed"
        case .count: stateDesc = "count"
        @unknown default: stateDesc = "unknown(\(newState.rawValue))"
        }
        log.debug("ICE connection state [\(pcType)]: \(stateDesc)")

        if peerConnection === publishingPC {
            onPublishingIceConnectionStateChange?(newState)
            if newState == .connected || newState == .completed {
                publishIceConnected = true
            }
        } else if peerConnection === subscribingPC {
            onSubscribingIceConnectionStateChange?(newState)
            // Start audio stats logging when subscribe PC connects
            if newState == .connected || newState == .completed {
                subscribeIceConnected = true
                startAudioStatsLogging()
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        log.debug("ICE gathering state: \(newState.rawValue)")
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        // No ICE trickle — candidates are bundled in SDP
        log.debug("ICE candidate generated (bundled in SDP)")
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {
        log.debug("ICE candidates removed")
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        let pcType = peerConnection === publishingPC ? "publish" : peerConnection === subscribingPC ? "subscribe" : "unknown"
        log.debug("Data channel opened on \(pcType) PC: \(dataChannel.label) (id=\(dataChannel.channelId))")

        // Handle server-created data channels (created in-band by the server)
        dataChannel.delegate = self

        if dataChannel.label == "__heartbeat__" {
            if peerConnection === publishingPC {
                publishHeartbeatDC = dataChannel
            } else {
                subscribeHeartbeatDC = dataChannel
            }
        } else if dataChannel.label == "__diagnostics__" {
            if peerConnection === publishingPC {
                publishDiagnosticsDC = dataChannel
            } else {
                subscribeDiagnosticsDC = dataChannel
            }
        }
    }
}

// MARK: - RTCDataChannelDelegate

extension PeerConnectionManager: RTCDataChannelDelegate {

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        log.debug("Data channel '\(dataChannel.label)' state: \(dataChannel.readyState.rawValue)")
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard let message = String(data: buffer.data, encoding: .utf8) else { return }

        if dataChannel.label == "__heartbeat__" && message == "PING" {
            let pong = RTCDataBuffer(data: "PONG".data(using: .utf8)!, isBinary: false)
            dataChannel.sendData(pong)
            log.debug("Heartbeat PONG sent")
            onHeartbeat?()
        }
    }
}
