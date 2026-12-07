import XCTest
import WebRTC
@testable import BandwidthRTC

/// Caller details carried by the subscribe offer of the setMediaPreferences and recoverSession
/// answers (R-26: a call the recovery presents, for example one that came in while the connection
/// was lost). The answer's subscribe offer carries `trackMetadata` (keyed by track id)
/// when the session is in a call, and, from gateways that send it, `streamMetadata` (keyed by
/// stream id); both reach the new subscribing peer with the offer.
final class RecoveryCallerDetailsTests: XCTestCase {

    private let heldCallDetails = TrackMetadata(from: "+15550000026", fromType: "phoneNumber", autoAccepted: false, tags: "held")

    private func subscribeOfferWithDetails(_ sdp: String) -> SdpOffer {
        return SdpOffer(
            peerType: "subscribe",
            sdpOffer: sdp,
            trackMetadata: ["call-2-track": heldCallDetails],
            streamMetadata: ["call-2": heldCallDetails]
        )
    }

    func test_R26_recoveryPassesTheAnswersCallerDetailsToTheNewSubscribingPeer() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        _ = h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        let offer = subscribeOfferWithDetails("mock-recovered-subscribe-offer")
        h.sig.recoverSessionScript = { _ in
            return RecoverSessionResult(
                endpointId: "mock-endpoint",
                deviceId: "mock-device",
                publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "mock-recovered-publish-offer"),
                subscribeSdpOffer: offer,
                recovered: true,
                reason: nil
            )
        }
        let before = h.pcm.answerInitialSubscribeMetadataArgs.count

        h.loseConnection()
        await waitFor("session back") { h.state == .connected }

        let args = h.pcm.answerInitialSubscribeMetadataArgs
        XCTAssertEqual(args.count, before + 1, "one subscribe answer for the recovered offer")
        XCTAssertEqual(args.last?.metadata?["call-2-track"]?.from, heldCallDetails.from)
        XCTAssertEqual(args.last?.metadata?["call-2-track"]?.autoAccepted, false)
        XCTAssertEqual(args.last?.streamMetadata?["call-2"]?.tags, heldCallDetails.tags)
    }

    /// A call carried by the setMediaPreferences answer's own subscribe offer: its details reach
    /// the subscribing peer with that offer, so the call is announced with them.
    func test_R119_setupAnswersCallerDetailsReachTheSubscribingPeer() async throws {
        let h = RecoveryHarness()
        h.sig.setMediaPreferencesResult = SetMediaPreferencesResult(
            endpointId: "mock-endpoint",
            deviceId: "mock-device",
            publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "mock-publish-offer"),
            subscribeSdpOffer: subscribeOfferWithDetails("mock-subscribe-offer")
        )
        try await h.connect()

        let args = h.pcm.answerInitialSubscribeMetadataArgs
        XCTAssertEqual(args.first?.metadata?["call-2-track"]?.from, heldCallDetails.from)
        XCTAssertEqual(args.first?.streamMetadata?["call-2"]?.from, heldCallDetails.from)
    }

    func test_R26_answerDecodesBothDetailFieldsAndStillDecodesWithoutThem() throws {
        let withFields = """
        {"recovered":true,"subscribeSdpOffer":{"peerType":"subscribe","sdpOffer":"v=0",
         "trackMetadata":{"call-2-track":{"from":"+15550000026","fromType":"phoneNumber"}},
         "streamMetadata":{"call-2":{"from":"+15550000026","autoAccepted":true}}}}
        """
        let decoded = try JSONDecoder().decode(RecoverSessionResult.self, from: Data(withFields.utf8))
        XCTAssertEqual(decoded.subscribeSdpOffer?.trackMetadata?["call-2-track"]?.from, "+15550000026")
        XCTAssertEqual(decoded.subscribeSdpOffer?.streamMetadata?["call-2"]?.autoAccepted, true)

        let without = """
        {"recovered":true,"subscribeSdpOffer":{"peerType":"subscribe","sdpOffer":"v=0"}}
        """
        let legacy = try JSONDecoder().decode(RecoverSessionResult.self, from: Data(without.utf8))
        XCTAssertNil(legacy.subscribeSdpOffer?.trackMetadata)
        XCTAssertNil(legacy.subscribeSdpOffer?.streamMetadata)
    }
}
