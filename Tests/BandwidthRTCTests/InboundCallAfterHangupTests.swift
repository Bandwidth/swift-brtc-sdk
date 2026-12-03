import XCTest
import WebRTC
@testable import BandwidthRTC

/// An inbound call offered after the application hung up the previous one.
///
/// `hangupConnection()` clears `hasActiveCall`, and `handleSdpOffer` ignores every gateway offer
/// while it is false. Nothing sets it again for an inbound call (only a connect or
/// `requestOutboundConnection()` does), so the subscribe offer that brings the next inbound call
/// is dropped: it is not applied, not answered, and the call is never reported.
///
/// Real WebRTC objects, no network: the client's subscribe peer is a real
/// `PeerConnectionManager`, a plain peer from the same factory stands in for the gateway, and
/// its offers reach the client as `sdpOffer` notifications through the mock signaling client.
/// Applying a remote description is local, so these run the same way every time.
final class InboundCallAfterHangupTests: XCTestCase {

    /// The streams the application was given. Written on the main queue, read by the test.
    private final class Delivered: @unchecked Sendable {
        private let lock = NSLock()
        private var streams: [RtcStream] = []

        func add(_ stream: RtcStream) {
            lock.lock()
            streams.append(stream)
            lock.unlock()
        }

        func stream(_ streamId: String) -> RtcStream? {
            lock.lock()
            defer { lock.unlock() }
            return streams.last(where: { $0.streamId == streamId })
        }
    }

    private var pcm: PeerConnectionManager!
    private var sig: MockSignalingClient!
    private var sut: BandwidthRTCClient!
    private var gateway: RTCPeerConnection!
    private var delivered: Delivered!

    override func setUp() async throws {
        try await super.setUp()
        pcm = PeerConnectionManager(options: nil, audioDevice: nil)
        sig = MockSignalingClient()
        sut = BandwidthRTCClient(signaling: sig, peerConnectionManager: pcm, audioDevice: MockMixingAudioDevice())
        let delivered = Delivered()
        self.delivered = delivered
        sut.onStreamAvailable = { stream in
            delivered.add(stream)
        }
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        gateway = try XCTUnwrap(pcm.factory.peerConnection(with: config, constraints: constraints, delegate: nil))
    }

    override func tearDown() async throws {
        gateway?.close()
        gateway = nil
        pcm?.cleanup()
        pcm = nil
        sut = nil
        sig = nil
        delivered = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func addCall(streamId: String, trackId: String) {
        let track = pcm.factory.audioTrack(with: pcm.factory.audioSource(with: nil), trackId: trackId)
        _ = gateway.add(track, streamIds: [streamId])
    }

    /// The gateway's next subscribe offer, set as its local description.
    private func gatewayOffer() async throws -> RTCSessionDescription {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            gateway.offer(for: constraints) { sdp, error in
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
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            gateway.setLocalDescription(offer) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        return offer
    }

    /// Sends `offer` to the client as the gateway's `sdpOffer` notification, with the call's
    /// details keyed by its track id.
    private func sendSubscribeOffer(_ offer: RTCSessionDescription, revision: Int, trackId: String, from: String) throws {
        let notification: [String: Any] = [
            "peerType": "subscribe",
            "sdpOffer": offer.sdp,
            "sdpRevision": revision,
            "trackMetadata": [trackId: ["from": from, "fromType": "phoneNumber", "autoAccepted": true]],
        ]
        sig.triggerEvent("sdpOffer", data: try JSONSerialization.data(withJSONObject: notification))
    }

    /// Applies the client's last subscribe answer on the gateway, completing the negotiation.
    private func applyLastAnswer() async throws {
        let answer = try XCTUnwrap(sig.answerSdpCalls.last)
        XCTAssertEqual(answer.peerType, "subscribe")
        let description = RTCSessionDescription(type: .answer, sdp: answer.sdpAnswer)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            gateway.setRemoteDescription(description) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func eventually(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    /// Connected, with inbound call 1 offered, answered and reported to the application.
    private func inCall1() async throws {
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "inbound-after-hangup"))
        XCTAssertTrue(sut.hasActiveCall)

        addCall(streamId: "call-1", trackId: "call-1-track")
        try sendSubscribeOffer(try await gatewayOffer(), revision: 1, trackId: "call-1-track", from: "+15550000001")
        let reported = await eventually { self.delivered.stream("call-1") != nil && self.sig.answerSdpCalls.count == 1 }
        XCTAssertTrue(reported, "call 1 reported and answered")
        try await applyLastAnswer()
        XCTAssertEqual(delivered.stream("call-1")?.from, "+15550000001")
    }

    /// Call 2 is offered on its own media section and must be answered and reported.
    private func assertCall2IsPresented(file: StaticString = #filePath, line: UInt = #line) async throws {
        addCall(streamId: "call-2", trackId: "call-2-track")
        try sendSubscribeOffer(try await gatewayOffer(), revision: 2, trackId: "call-2-track", from: "+15550000002")

        let answered = await eventually { self.sig.answerSdpCalls.count == 2 }
        XCTAssertTrue(answered, "the offer carrying call 2 is answered", file: file, line: line)
        let reported = await eventually { self.delivered.stream("call-2") != nil }
        XCTAssertTrue(reported, "call 2 is reported to the application", file: file, line: line)
        XCTAssertEqual(delivered.stream("call-2")?.from, "+15550000002", file: file, line: line)
    }

    // MARK: - Tests

    /// Red while the gate drops offers after a hang-up: the offer carrying call 2 is neither
    /// answered nor reported.
    func testInboundCallAfterTheAppHungUpThePreviousCallIsPresented() async throws {
        try await inCall1()

        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)
        XCTAssertFalse(sut.hasActiveCall, "hangupConnection() clears the flag")

        try await assertCall2IsPresented()
    }

    /// Control: the same second offer with no hang-up in between is answered and reported, so the
    /// test above fails only because of the hang-up.
    func testInboundCallWhileThePreviousCallIsUpIsPresented() async throws {
        try await inCall1()

        try await assertCall2IsPresented()
    }
}
