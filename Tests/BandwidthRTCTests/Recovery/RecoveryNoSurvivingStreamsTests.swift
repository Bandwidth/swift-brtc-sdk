import XCTest
import WebRTC
@testable import BandwidthRTC

/// A recovery that succeeds with no surviving streams (R-105 to R-107). The server answers
/// `recoverSession` with `recovered: true` and offers that bring back none of the streams
/// the SDK presented. For the SDK it is a recovery like any other: the peers are rebuilt, each held
/// stream is reported ended, and the session goes on with the same device id and attempt count.
///
/// Nothing is queued during such a recovery either: an action made while it runs fails at once
/// (R-117, RecoveryNothingQueuedTests case (b)).
final class RecoveryNoSurvivingStreamsTests: XCTestCase {

    private let call3Details = TrackMetadata(from: "+15550000003", fromType: "phoneNumber", autoAccepted: true, tags: "call-3")

    // MARK: - Helpers

    /// In calls with two remote streams and one published stream. The gateway brings neither
    /// call stream back on a recovery (no `gatewayRestores`).
    private func inTwoCallsPublishing(holdRecoverSession: Bool = false) async throws -> (RecoveryHarness, RtcStream) {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = holdRecoverSession
        try await h.connect()
        // The session's one onReady (scenario R-113); a later `ready` is dropped (scenario R-108)
        h.sig.triggerEvent("ready", data: Data("{\"endpointId\":\"mock-endpoint\",\"deviceId\":\"mock-device\"}".utf8))
        await waitFor("the session's onReady") { h.events.readyCount == 1 }
        let published = try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        return (h, published)
    }

    private func subscribe(_ streamId: String, _ mid: String) -> RecoverSessionSubscribeStream {
        return RecoverSessionSubscribeStream(streamId: streamId, mid: mid)
    }

    /// The gateway's subscribe `sdpOffer` notification.
    private func gatewaySubscribeOffer(_ h: RecoveryHarness, revision: Int, metadata: [String: TrackMetadata]) throws {
        let encoded = try JSONEncoder().encode(metadata)
        let trackMetadata = try JSONSerialization.jsonObject(with: encoded)
        let notification: [String: Any] = [
            "peerType": "subscribe",
            "sdpOffer": "gateway-subscribe-offer-\(revision)",
            "sdpRevision": revision,
            "trackMetadata": trackMetadata,
        ]
        h.sig.triggerEvent("sdpOffer", data: try JSONSerialization.data(withJSONObject: notification))
    }

    // MARK: - R-105

    func test_R105_recoveredWithNoSurvivingStreamsEndsEachHeldStreamAndTheSessionGoesOn() async throws {
        let (h, published) = try await inTwoCallsPublishing(holdRecoverSession: true)
        let idBefore = h.sut.uniqueId
        let readyBefore = h.events.readyCount
        let offersBefore = h.sig.offerSdpCallCount

        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        // The session already had its onReady: a `ready` the server sends on the recovery's
        // connection does not reach the application again (scenario R-108)
        h.sig.triggerEvent("ready", data: Data("{\"endpointId\":\"mock-endpoint\",\"deviceId\":\"mock-device\"}".utf8))
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("held streams reported ended") { h.state == .connected && h.events.unavailable.count == 2 }

        // On the wire: one recovery connect presenting both streams and the published one, the
        // peers rebuilt, the published stream offered again; no setMediaPreferences, same id
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.sig.recoverSessionCalls, [
            RecoverSessionParams(attempt: 1, publishStreamIds: [published.streamId], subscribeStreams: [subscribe("call-1", "0"), subscribe("call-2", "1")])
        ])
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 1)
        XCTAssertEqual(h.sig.offerSdpCallCount, offersBefore + 1, "the published stream offered again, once")
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, 1, "no new capture")
        XCTAssertEqual(h.sut.uniqueId, idBefore)

        // To the application: SU once per held stream, after the recovery completed; nothing else
        XCTAssertEqual(h.events.unavailable.sorted(), ["call-1", "call-2"])
        let rebuilt = h.events.firstIndex(of: "pc:closeRetiredPeerConnections") ?? Int.max
        XCTAssertLessThan(rebuilt, h.events.firstIndex(of: "SU:call-1") ?? -1)
        XCTAssertLessThan(rebuilt, h.events.firstIndex(of: "SU:call-2") ?? -1)
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.available.count, 2, "no new streamAvailable")
        XCTAssertEqual(h.events.errors, [], "no error, terminal or not")
        XCTAssertEqual(h.events.readyCount, readyBefore, "no ready")
        XCTAssertTrue(h.sut.isConnected)
        XCTAssertEqual(h.sut.callStreams.heldStreamIds(), [])

        // The session goes on: a call offered afterwards arrives as usual
        let pcm = h.pcm
        let details = call3Details
        pcm.subscribeMidsResult["track-3"] = "2"
        pcm.onHandleSubscribeSdpOffer = { [weak pcm] in
            pcm?.deliverRemoteStream(streamId: "call-3", trackId: "track-3", metadata: details)
        }
        let answersBefore = h.sig.answerSdpCalls.count
        try gatewaySubscribeOffer(h, revision: 2, metadata: ["track-3": call3Details])
        await waitFor("call-3 announced") { h.events.available.contains { $0.streamId == "call-3" } }
        await waitFor("offer answered") { h.sig.answerSdpCalls.count == answersBefore + 1 }
        let call3 = try XCTUnwrap(h.events.available.last)
        XCTAssertEqual(call3.streamId, "call-3")
        XCTAssertEqual(call3.from, call3Details.from)

        // A later loss starts a normal recovery with the next recover number, presenting call-3
        pcm.onHandleSubscribeSdpOffer = nil
        h.sig.holdRecoverSession = false
        h.gatewayRestores([RestoredStream(streamId: "call-3", trackId: "track-3-recovered", mid: "2")])
        h.loseConnection()
        await waitFor("second recovery") { h.state == .connected && h.events.recovered.count == 1 }

        XCTAssertEqual(h.connectAttempts, [nil, 1, 2], "recover=2, not 1")
        XCTAssertEqual(h.sig.recoverSessionCalls.last?.attempt, 2)
        XCTAssertEqual(h.sig.recoverSessionCalls.last?.subscribeStreams, [subscribe("call-3", "2")])
        XCTAssertEqual(h.events.recovered.first?.stream, call3)
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 1)
        XCTAssertEqual(h.sut.uniqueId, idBefore)
        XCTAssertEqual(h.events.errors, [])
    }
}
