import XCTest
import WebRTC
@testable import BandwidthRTC

/// The SDK's own requests are written only on the connection they belong to, like an application
/// action's: the answer to a gateway offer on the connection the offer arrived on, and a
/// recovery attempt's requests (its republish included) on that attempt's connection. One whose
/// connection has been lost by the time it is ready is never written: an answer is dropped, and
/// the republish abandons its step. So nothing but a recovery's own requests goes out on its
/// connection, ahead of or after its `recoverSession`.
final class RecoveryOwnRequestsTests: XCTestCase {

    /// The gateway's `sdpOffer` notification.
    private func gatewayOffer(_ h: RecoveryHarness, peerType: String, revision: Int) throws {
        let notification: [String: Any] = [
            "peerType": peerType,
            "sdpOffer": "gateway-\(peerType)-offer-\(revision)",
            "sdpRevision": revision,
        ]
        h.sig.triggerEvent("sdpOffer", data: try JSONSerialization.data(withJSONObject: notification))
    }

    private func answers(_ h: RecoveryHarness, peerType: String) -> Int {
        return h.sig.answerSdpCalls.filter { $0.peerType == peerType }.count
    }

    // MARK: - R-100: an offer whose processing straddles a loss

    /// A subscribe offer arrives on the session's connection and is still being applied when the
    /// connection is lost. The recovery connects again and sends `recoverSession`. When the offer
    /// has been applied, its answer is not written on the recovery's connection: it is dropped.
    func test_R100_R117f_subscribeOfferAppliedAcrossALossIsNotAnsweredOnTheRecoveryConnection() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.pcm.holdSubscribeOffer = true
        try gatewayOffer(h, peerType: "subscribe", revision: 2)
        await waitFor("the offer being applied") { h.pcm.isSubscribeOfferPending }
        h.pcm.holdSubscribeOffer = false
        h.sig.holdRecoverSession = true
        let answersBefore = answers(h, peerType: "subscribe")

        h.loseConnection()
        await waitFor("recoverSession sent on the recovery connection") { h.sig.isRecoverSessionPending }
        h.pcm.releaseSubscribeOffer()
        await waitFor("the answer dropped") { h.sig.refusedApplicationRequests.contains("answerSdp(subscribe)") }

        XCTAssertEqual(answers(h, peerType: "subscribe"), answersBefore, "no answer written on the recovery connection")
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertEqual(h.sig.refusedApplicationRequests, ["answerSdp(subscribe)"])
        XCTAssertEqual(h.events.errors, [])
    }

    /// The same for a gateway publish offer (an ICE restart of the publishing peer).
    func test_R100_R117f_publishOfferAppliedAcrossALossIsNotAnsweredOnTheRecoveryConnection() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.pcm.holdPublishOffer = true
        try gatewayOffer(h, peerType: "publish", revision: 2)
        await waitFor("the offer being applied") { h.pcm.isPublishOfferPending }
        h.pcm.holdPublishOffer = false
        h.sig.holdRecoverSession = true
        let answersBefore = answers(h, peerType: "publish")

        h.loseConnection()
        await waitFor("recoverSession sent on the recovery connection") { h.sig.isRecoverSessionPending }
        h.pcm.releasePublishOffer()
        await waitFor("the answer dropped") { h.sig.refusedApplicationRequests.contains("answerSdp(publish)") }

        XCTAssertEqual(answers(h, peerType: "publish"), answersBefore, "no answer written on the recovery connection")
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertEqual(h.sig.refusedApplicationRequests, ["answerSdp(publish)"])
        XCTAssertEqual(h.events.errors, [])
    }

    // MARK: - R-125 (a): a republish straddling a second loss

    /// The first attempt recovers and starts the republish; its offer is not created yet when the
    /// connection is lost again. The next attempt connects and sends `recoverSession`. The first
    /// attempt's republish offer is then not written on the next attempt's connection: it
    /// abandons its step, and only the next attempt's own republish is sent.
    func test_R125a_R117f_republishStraddlingASecondLossIsNotSentOnTheNextAttemptsConnection() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        _ = try await h.publish()
        XCTAssertEqual(h.sig.offerSdpCallCount, 1)
        h.pcm.holdCreatePublishOffer = true

        h.loseConnection()
        await waitFor("the first attempt's republish before its offer") { h.pcm.isCreatePublishOfferPending }
        h.sig.holdRecoverSession = true
        h.loseConnection()
        await waitFor("the next attempt's recoverSession sent") { h.sig.isRecoverSessionPending && h.connectAttempts.count == 3 }
        h.pcm.releaseCreatePublishOffer()
        await waitFor("the first attempt's republish offer refused") { h.sig.refusedApplicationRequests.contains("offerSdp(publish)") }

        XCTAssertEqual(h.sig.offerSdpCallCount, 1, "the first attempt's republish is not written on the next attempt's connection")
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back with the next attempt's republish") { h.state == .connected && h.sig.offerSdpCallCount == 2 }
        XCTAssertEqual(h.sig.refusedApplicationRequests, ["offerSdp(publish)"])
        XCTAssertEqual(h.events.errors, [])
    }
}
