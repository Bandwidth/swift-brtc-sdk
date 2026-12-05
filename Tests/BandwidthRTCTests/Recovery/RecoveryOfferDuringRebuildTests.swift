import XCTest
import WebRTC
@testable import BandwidthRTC

/// Gateway offers that arrive while a recovery's peers are being rebuilt (catalogue rows R-100 to
/// R-102). The gateway applies its waiting entries as soon as it has the SDK's answers to the
/// `recoverSession` offers, so its next `sdpOffer` notification can arrive on the recovery socket
/// before the new peers have connected. Such an offer is applied to the new peers and answered,
/// and the recovery completes only once no gateway offer is waiting or being applied.
///
/// The new peers are held "connecting" with the mock's `holdSubscribeIce`; an offer is held
/// "being applied" with `holdSubscribeOffer`.
final class RecoveryOfferDuringRebuildTests: XCTestCase {

    private let call2Details = TrackMetadata(from: "+15550000002", fromType: "phoneNumber", autoAccepted: true, tags: "call-2")

    // MARK: - Helpers

    /// In a call (call-1), the gateway bringing it back on any recovery, and the new peers held
    /// connecting. A gateway offer applied during the rebuild delivers a new call, call-2, with
    /// its details.
    private func inACallWithTheRebuildHeld() async throws -> (RecoveryHarness, RtcStream) {
        let h = RecoveryHarness()
        try await h.connect()
        let original = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.pcm.holdSubscribeIce = true
        let pcm = h.pcm
        let events = h.events
        let details = call2Details
        pcm.onHandleSubscribeSdpOffer = { [weak pcm] in
            events.record("pc:handleSubscribeSdpOffer")
            pcm?.deliverRemoteStream(streamId: "call-2", trackId: "track-2", metadata: details)
        }
        return (h, original)
    }

    /// Loses the connection and waits until `recoverSession` was answered, both recovered offers
    /// were answered, and the rebuild is waiting for the new peers to connect.
    private func loseAndWaitForTheRebuild(_ h: RecoveryHarness, file: StaticString = #filePath, line: UInt = #line) async {
        h.loseConnection()
        await waitFor("rebuild waiting for the new peers", file: file, line: line) { h.pcm.isSubscribeIcePending }
        XCTAssertEqual(answers(h, peerType: "publish"), 1, "the recovered publish offer answered", file: file, line: line)
        XCTAssertEqual(answers(h, peerType: "subscribe"), 1, "the recovered subscribe offer answered", file: file, line: line)
        XCTAssertEqual(h.state, .recovering, file: file, line: line)
    }

    /// The gateway's `sdpOffer` notification.
    private func gatewayOffer(_ h: RecoveryHarness, peerType: String, revision: Int, metadata: [String: TrackMetadata]? = nil) throws {
        var notification: [String: Any] = [
            "peerType": peerType,
            "sdpOffer": "gateway-\(peerType)-offer-\(revision)",
            "sdpRevision": revision,
        ]
        if let metadata {
            let encoded = try JSONEncoder().encode(metadata)
            notification["trackMetadata"] = try JSONSerialization.jsonObject(with: encoded)
        }
        h.sig.triggerEvent("sdpOffer", data: try JSONSerialization.data(withJSONObject: notification))
    }

    /// `answerSdp` calls with `peerType` since the recovery connect.
    private func answers(_ h: RecoveryHarness, peerType: String) -> Int {
        let timeline = h.events.timeline
        guard let start = timeline.firstIndex(of: "sig:connect(1)") else {
            return 0
        }
        return timeline[start...].filter { $0 == "sig:answerSdp(\(peerType))" }.count
    }

    private func assertCall2Announced(_ h: RecoveryHarness, file: StaticString = #filePath, line: UInt = #line) {
        let call2 = h.events.available.last(where: { $0.streamId == "call-2" })
        XCTAssertNotNil(call2, "the new call is announced", file: file, line: line)
        XCTAssertEqual(call2?.from, call2Details.from, file: file, line: line)
        XCTAssertEqual(call2?.fromType, call2Details.fromType, file: file, line: line)
        XCTAssertEqual(call2?.autoAccepted, call2Details.autoAccepted, file: file, line: line)
        XCTAssertEqual(call2?.tags, call2Details.tags, file: file, line: line)
        XCTAssertEqual(h.events.available.filter { $0.streamId == "call-2" }.count, 1, "announced once", file: file, line: line)
    }

    /// Polls `condition` for `timeout` and returns whether it ever held. Used to check that
    /// something does NOT happen: a pass waits the whole timeout, and anything that does happen
    /// shows up long before it ends.
    private func happensWithin(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        return await eventually(timeout: timeout, condition)
    }

    // MARK: - R-100, R-101: applied to the new peers and answered

    func test_R100_subscribeOfferDuringTheRebuildIsAppliedToTheNewPeerAndAnswered() async throws {
        let (h, original) = try await inACallWithTheRebuildHeld()
        await loseAndWaitForTheRebuild(h)

        try gatewayOffer(h, peerType: "subscribe", revision: 2, metadata: ["track-2": call2Details])
        await waitFor("the offer answered") { self.answers(h, peerType: "subscribe") == 2 }
        XCTAssertEqual(h.pcm.handleSubscribeSdpOfferCallCount, 1, "applied, not dropped")
        // Applied after the new peers were installed, so to the new subscribing peer
        let timeline = h.events.timeline
        XCTAssertLessThan(
            timeline.lastIndex(of: "pc:beginPeerReplacement") ?? Int.max,
            timeline.firstIndex(of: "pc:handleSubscribeSdpOffer") ?? -1
        )

        h.pcm.releaseSubscribeIce()
        await waitFor("session back") {
            h.state == .connected && h.events.recovered.count == 1 && h.events.available.contains(where: { $0.streamId == "call-2" })
        }

        XCTAssertEqual(h.events.recovered.map { $0.stream }, [original], "SR 1 for the held stream")
        assertCall2Announced(h)
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.errors, [])
        XCTAssertEqual(answers(h, peerType: "subscribe"), 2)
    }

    func test_R101_publishOfferDuringTheRebuildIsAppliedToTheNewPeerAndAnswered() async throws {
        let (h, original) = try await inACallWithTheRebuildHeld()
        await loseAndWaitForTheRebuild(h)

        try gatewayOffer(h, peerType: "publish", revision: 2)
        await waitFor("the offer answered") { self.answers(h, peerType: "publish") == 2 }
        XCTAssertEqual(h.pcm.handlePublishSdpOfferCallCount, 1, "applied, not dropped")
        XCTAssertEqual(h.pcm.handlePublishSdpOfferRevisionArg, 2)

        h.pcm.releaseSubscribeIce()
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }

        XCTAssertEqual(h.events.recovered.map { $0.stream }, [original])
        XCTAssertEqual(h.events.errors, [])
        XCTAssertEqual(answers(h, peerType: "publish"), 2)
        XCTAssertEqual(h.pcm.handleSubscribeSdpOfferCallCount, 0)
    }

    // MARK: - R-102: complete only once no offer is waiting or being applied

    /// The new peers connect while the gateway's offer is still being applied (its answer not
    /// yet sent). The recovery is not complete until that offer has been applied and answered.
    func test_R102_recoveryCompletesOnlyOnceNoGatewayOfferIsBeingApplied() async throws {
        let (h, original) = try await inACallWithTheRebuildHeld()
        await loseAndWaitForTheRebuild(h)
        h.pcm.holdSubscribeOffer = true
        try gatewayOffer(h, peerType: "subscribe", revision: 2, metadata: ["track-2": call2Details])
        await waitFor("the offer being applied") { h.pcm.isSubscribeOfferPending }

        // Both new peers connect while the offer is still being applied
        h.pcm.releaseSubscribeIce()
        let completedEarly = await happensWithin(1) { !h.events.recovered.isEmpty || h.state == .connected }
        XCTAssertFalse(completedEarly, "no onStreamRecovered and still recovering while the offer is being applied")
        XCTAssertEqual(h.state, .recovering)
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(answers(h, peerType: "subscribe"), 1, "the offer's answer not sent yet")

        h.events.record("offer released")
        h.pcm.releaseSubscribeOffer()
        await waitFor("session back") {
            h.state == .connected && h.events.recovered.count == 1 && h.events.available.contains(where: { $0.streamId == "call-2" })
        }

        XCTAssertEqual(h.events.recovered.map { $0.stream }, [original], "SR 1")
        assertCall2Announced(h)
        XCTAssertEqual(answers(h, peerType: "subscribe"), 2)
        // The offer was answered before the recovery reported anything
        let timeline = h.events.timeline
        let released = timeline.firstIndex(of: "offer released") ?? Int.max
        let lastAnswer = timeline.lastIndex(of: "sig:answerSdp(subscribe)") ?? Int.max
        XCTAssertLessThan(released, lastAnswer)
        XCTAssertLessThan(lastAnswer, timeline.firstIndex(of: "SR:call-1") ?? -1)
        XCTAssertEqual(h.events.errors, [])
    }

    /// The app calls disconnect() while a gateway offer is being applied: the offer is dropped
    /// quietly, with no answer and no callback, and the leave is sent once.
    func test_R102_offerBeingAppliedWhenTheAppDisconnectsIsDroppedQuietly() async throws {
        let (h, _) = try await inACallWithTheRebuildHeld()
        await loseAndWaitForTheRebuild(h)
        h.pcm.holdSubscribeOffer = true
        try gatewayOffer(h, peerType: "subscribe", revision: 2, metadata: ["track-2": call2Details])
        await waitFor("the offer being applied") { h.pcm.isSubscribeOfferPending }
        let callbacksBefore = h.events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }

        let returned = LockedBox(false)
        Task {
            await h.sut.disconnect()
            returned.value = true
        }
        await waitFor("disconnect() returned") { returned.value }
        h.pcm.releaseSubscribeIce()
        h.pcm.releaseSubscribeOffer()
        // disconnect() marks the session idle before the leave is sent: wait for the leave itself
        await waitFor("leave sent") { h.events.timeline.contains("sig:disconnect") && h.state == .idle }

        let answeredAfterLeaving = await happensWithin(1) { self.answers(h, peerType: "subscribe") > 1 }
        XCTAssertFalse(answeredAfterLeaving, "no answer for the dropped offer")
        let callbacksAfter = h.events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }
        XCTAssertEqual(callbacksAfter, callbacksBefore, "no callback after disconnect()")
        XCTAssertFalse(h.events.available.contains(where: { $0.streamId == "call-2" }))
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.errors, [])
        XCTAssertEqual(h.events.timeline.filter { $0 == "sig:disconnect" }.count, 1, "the leave sent once")
    }

    /// The new peers have connected and the recovery is waiting for a gateway offer whose answer
    /// the gateway has not replied to. disconnect() ends that wait at once: the leave is sent
    /// without waiting for the reply (or for the reply timeout), and nothing is reported.
    func test_R102_disconnectWhileAnOfferAwaitsItsAnswerEndsTheWaitAtOnce() async throws {
        let (h, _) = try await inACallWithTheRebuildHeld()
        await loseAndWaitForTheRebuild(h)
        h.sig.holdAnswerSdp = true
        defer {
            // Lets a recovery still waiting (the behaviour this test rules out) finish
            h.sig.releaseAnswerSdp(throwing: BandwidthRTCError.webSocketDisconnected)
        }
        try gatewayOffer(h, peerType: "subscribe", revision: 2, metadata: ["track-2": call2Details])
        await waitFor("the offer's answer waiting for its reply") { h.sig.isAnswerSdpPending }
        h.pcm.releaseSubscribeIce()
        let completedEarly = await happensWithin(0.5) { !h.events.recovered.isEmpty || h.state == .connected }
        XCTAssertFalse(completedEarly, "still recovering while the offer's answer waits")

        let returned = LockedBox(false)
        Task {
            await h.sut.disconnect()
            returned.value = true
        }
        await waitFor("disconnect() returned") { returned.value }
        await waitFor("leave sent while the answer was still unanswered", timeout: 3) {
            h.events.timeline.contains("sig:disconnect") && h.state == .idle
        }

        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertFalse(h.events.available.contains(where: { $0.streamId == "call-2" }))
        XCTAssertEqual(h.events.errors, [])
        XCTAssertEqual(h.events.timeline.filter { $0 == "sig:disconnect" }.count, 1, "the leave sent once")
    }
}
