import XCTest
import WebRTC
@testable import BandwidthRTC

/// Gateway offers after the application hung up a call.
///
/// Every gateway offer is applied and answered: while an offer is unanswered the gateway defers
/// every later one, so an offer left unanswered would stall every later call on the connection.
/// What the hang-up changes is presentation: a stream the application held when
/// `hangupConnection()` returned is not presented again. Any other stream is presented as usual.
/// A stream leaves that set once its `onStreamUnavailable` has been delivered, and the set is
/// emptied when the session ends.
///
/// The mock peer manager stands in for applying an offer: what the real manager would report while
/// applying it (a stream added or removed) is delivered from `onHandleSubscribeSdpOffer`.
final class OfferAfterHangupTests: XCTestCase {

    /// What the application was told, in order. Written from the SDK's callbacks, read by the test.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var availableIds: [String] = []
        private var availableFrom: [String: String?] = [:]
        private var unavailableIds: [String] = []

        func available(_ stream: RtcStream) {
            lock.lock()
            availableIds.append(stream.streamId)
            availableFrom[stream.streamId] = stream.from
            lock.unlock()
        }

        func unavailable(_ streamId: String) {
            lock.lock()
            unavailableIds.append(streamId)
            lock.unlock()
        }

        var available: [String] {
            lock.lock()
            defer {
                lock.unlock()
            }
            return availableIds
        }

        var unavailable: [String] {
            lock.lock()
            defer {
                lock.unlock()
            }
            return unavailableIds
        }

        func from(_ streamId: String) -> String?? {
            lock.lock()
            defer {
                lock.unlock()
            }
            return availableFrom[streamId]
        }
    }

    private var sig: MockSignalingClient!
    private var pcm: MockPeerConnectionManager!
    private var sut: BandwidthRTCClient!
    private var seen: Seen!
    private let factory = RTCPeerConnectionFactory()

    override func setUp() async throws {
        try await super.setUp()
        sig = MockSignalingClient()
        sig.hangupResult = HangupResult(result: "bye")
        pcm = MockPeerConnectionManager()
        sut = BandwidthRTCClient(signaling: sig, peerConnectionManager: pcm, audioDevice: MockMixingAudioDevice())
        let seen = Seen()
        self.seen = seen
        sut.onStreamAvailable = { stream in
            seen.available(stream)
        }
        sut.onStreamUnavailable = { streamId in
            seen.unavailable(streamId)
        }
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "offer-after-hangup"))
    }

    override func tearDown() async throws {
        sut = nil
        pcm = nil
        sig = nil
        seen = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private enum Change {
        case adds(String, from: String)
        case removes(String)
    }

    /// The gateway's subscribe offer with `revision`; applying it reports `changes`. Returns once
    /// the offer has been answered (or fails the test).
    private func gatewayOffer(revision: Int, _ changes: [Change], file: StaticString = #filePath, line: UInt = #line) async throws {
        let pcm = self.pcm!
        let factory = self.factory
        pcm.onHandleSubscribeSdpOffer = {
            for change in changes {
                switch change {
                case .adds(let streamId, let from):
                    let stream = factory.mediaStream(withStreamId: streamId)
                    pcm.onStreamAvailable?(stream, [.audio], TrackMetadata(from: from, fromType: "phoneNumber", autoAccepted: true))
                case .removes(let streamId):
                    pcm.onStreamUnavailable?(streamId)
                }
            }
        }
        let answersBefore = sig.answerSdpCalls.count
        let notification: [String: Any] = [
            "peerType": "subscribe",
            "sdpOffer": "gateway-subscribe-offer-\(revision)",
            "sdpRevision": revision,
        ]
        sig.triggerEvent("sdpOffer", data: try JSONSerialization.data(withJSONObject: notification))
        let answered = await eventually(timeout: 5) { self.sig.answerSdpCalls.count == answersBefore + 1 }
        XCTAssertTrue(answered, "the offer with revision \(revision) is applied and answered", file: file, line: line)
    }

    /// In call 1: the offer that adds it has been answered and the call presented.
    private func inCall1() async throws {
        try await gatewayOffer(revision: 1, [.adds("call-1", from: "+15550000001")])
        let presented = await eventually(timeout: 5) { self.seen.available == ["call-1"] }
        XCTAssertTrue(presented, "call 1 presented")
    }

    /// Polls `condition` until it holds or `timeout` passes; returns whether it held.
    private func eventually(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    private func count(_ ids: [String], _ streamId: String) -> Int {
        return ids.filter { $0 == streamId }.count
    }

    // MARK: - Tests

    /// After the app hung up call 1, the offer that brings call 2 is applied and answered, and
    /// call 2 is presented once with its own details.
    func test_R110_offerForANewCallAfterHangupIsAppliedAnsweredAndPresented() async throws {
        try await inCall1()
        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)

        try await gatewayOffer(revision: 2, [.adds("call-2", from: "+15550000002")])

        let presented = await eventually(timeout: 5) { self.seen.available.contains("call-2") }
        XCTAssertTrue(presented, "call 2 presented")
        XCTAssertEqual(count(seen.available, "call-2"), 1)
        XCTAssertEqual(seen.from("call-2"), "+15550000002")
        XCTAssertEqual(pcm.handleSubscribeSdpOfferCallCount, 2)
    }

    /// After the app hung up call 1, a late offer that still brings call 1's stream is applied
    /// and answered, and call 1 is not presented again.
    func test_R111_lateOfferStillCarryingOnlyTheEndedCallIsAnsweredAndNotPresentedAgain() async throws {
        try await inCall1()
        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)

        try await gatewayOffer(revision: 2, [.adds("call-1", from: "+15550000001")])

        let presentedAgain = await eventually(timeout: 0.3) { self.count(self.seen.available, "call-1") > 1 }
        XCTAssertFalse(presentedAgain, "call 1 is not presented a second time")
        XCTAssertEqual(pcm.handleSubscribeSdpOfferCallCount, 2)
        XCTAssertEqual(sig.answerSdpCalls.count, 2)
    }

    /// As above, with the late offer also bringing a new call: the answer is sent, call 1 is not
    /// presented again, and the new call is presented.
    func test_R111_lateOfferCarryingTheEndedCallAndANewCallPresentsOnlyTheNewCall() async throws {
        try await inCall1()
        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)

        try await gatewayOffer(revision: 2, [.adds("call-1", from: "+15550000001"), .adds("call-2", from: "+15550000002")])

        let presented = await eventually(timeout: 5) { self.seen.available.contains("call-2") }
        XCTAssertTrue(presented, "the new call is presented")
        XCTAssertEqual(count(seen.available, "call-1"), 1, "call 1 is not presented a second time")
        XCTAssertEqual(count(seen.available, "call-2"), 1)
        XCTAssertEqual(seen.from("call-2"), "+15550000002")
        XCTAssertEqual(sig.answerSdpCalls.count, 2)
    }

    /// The gateway's offer that removes call 1 after the hang-up is applied and answered, and
    /// reports call 1's end exactly once. After that call 1's id is no longer held as ended: if
    /// the gateway brings that id again, it is presented.
    func testRemovalOfferAfterHangupIsAnsweredAndEndsTheCallOnce() async throws {
        try await inCall1()
        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)

        try await gatewayOffer(revision: 2, [.removes("call-1")])
        let ended = await eventually(timeout: 5) { self.seen.unavailable == ["call-1"] }
        XCTAssertTrue(ended, "call 1's end reported once")

        try await gatewayOffer(revision: 3, [.adds("call-1", from: "+15550000001")])
        let presented = await eventually(timeout: 5) { self.count(self.seen.available, "call-1") == 2 }
        XCTAssertTrue(presented, "an id that has ended is presented if the gateway brings it again")
        XCTAssertEqual(seen.unavailable, ["call-1"])
    }

    /// A call waiting for this device: the gateway sends its subscribe offer right after the SDK
    /// answered the two offers of a first connect's setup, before connect() has finished. The
    /// offer is applied and answered, and the call is presented with its details.
    func test_R103_offerRightAfterAFirstConnectsAnswersIsAppliedAnsweredAndPresented() async throws {
        let sig = MockSignalingClient()
        let pcm = MockPeerConnectionManager()
        // The setup's answer carries a subscribe offer, as the gateway's does: the SDK answers it
        // with answerSdp(subscribe), the point at which the gateway sends its next offer
        sig.setMediaPreferencesResult = SetMediaPreferencesResult(
            endpointId: "ep",
            deviceId: "dev",
            publishSdpOffer: nil,
            subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: "setup-subscribe-offer")
        )
        let sut = BandwidthRTCClient(signaling: sig, peerConnectionManager: pcm, audioDevice: MockMixingAudioDevice())
        let seen = Seen()
        sut.onStreamAvailable = { stream in
            seen.available(stream)
        }
        let factory = self.factory
        pcm.onHandleSubscribeSdpOffer = { [weak pcm] in
            let stream = factory.mediaStream(withStreamId: "waiting-call")
            pcm?.onStreamAvailable?(stream, [.audio], TrackMetadata(from: "+15550000009", fromType: "phoneNumber", autoAccepted: true))
        }
        let sent = LockedFlag()
        let notification = try JSONSerialization.data(withJSONObject: [
            "peerType": "subscribe",
            "sdpOffer": "gateway-subscribe-offer-1",
            "sdpRevision": 1,
        ] as [String: Any])
        sig.onAnswerSdp = { [weak sig, weak pcm] peerType in
            // The SDK's own answer to the setup's subscribe offer: the gateway's offer comes now,
            // and the setup goes on once that offer has been applied (or the wait runs out)
            guard peerType == "subscribe", sent.setOnce() else {
                return
            }
            sig?.triggerEvent("sdpOffer", data: notification)
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline, (pcm?.handleSubscribeSdpOfferCallCount ?? 0) == 0 {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        try await sut.connect(authParams: RtcAuthParams(endpointToken: "offer-during-setup"))

        let answered = await eventually(timeout: 5) { sig.answerSdpCalls.filter { $0.peerType == "subscribe" }.count == 2 }
        XCTAssertTrue(answered, "a second answerSdp(subscribe) for the gateway's offer")
        XCTAssertEqual(pcm.handleSubscribeSdpOfferCallCount, 1, "the offer is applied")
        let presented = await eventually(timeout: 5) { seen.available == ["waiting-call"] }
        XCTAssertTrue(presented, "the waiting call is presented once")
        XCTAssertEqual(seen.from("waiting-call"), "+15550000009")
    }

    /// A hang-up that fails marks nothing as ended: a later offer that brings the stream presents
    /// it as usual.
    func testHangupThatFailsMarksNothingEnded() async throws {
        try await inCall1()
        sig.shouldThrowOnHangup = BandwidthRTCError.signalingError("hangup refused")
        do {
            _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)
            XCTFail("the hang-up was expected to fail")
        } catch {
            // Expected
        }

        try await gatewayOffer(revision: 2, [.adds("call-1", from: "+15550000001")])

        let presented = await eventually(timeout: 5) { self.count(self.seen.available, "call-1") == 2 }
        XCTAssertTrue(presented, "nothing was marked ended, so the stream is presented")
    }

    /// The set of ended streams belongs to the session: after disconnect() and a new connect(),
    /// a stream with an id the previous session ended is presented.
    func testEndedStreamsAreForgottenWhenTheSessionEnds() async throws {
        try await inCall1()
        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)
        await sut.disconnect()
        // disconnect() drops the session's signaling client and peer manager; the next session
        // gets the same mocks again instead of real ones
        sut.signaling = sig
        sut.peerConnectionManager = pcm
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "offer-after-hangup"))

        try await gatewayOffer(revision: 1, [.adds("call-1", from: "+15550000001")])

        let presented = await eventually(timeout: 5) { self.count(self.seen.available, "call-1") == 2 }
        XCTAssertTrue(presented, "a new session presents the id again")
    }
}

/// Set once, by whichever caller gets there first.
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false

    /// True for the first caller only.
    func setOnce() -> Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        if isSet {
            return false
        }
        isSet = true
        return true
    }
}
