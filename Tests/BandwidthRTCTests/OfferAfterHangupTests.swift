import XCTest
import WebRTC
@testable import BandwidthRTC

/// Gateway offers, with and without a hang-up by the application (catalogue rows R-110, R-118).
///
/// One stateless rule: every gateway offer is applied and answered (while an offer is unanswered
/// the gateway defers every later one), and every stream that is new to the SDK is shown. A stream
/// the application still holds (shown, and its `onStreamUnavailable` not yet delivered) is not
/// shown again. Nothing is remembered about hang-ups: `onStreamAvailable` can fire at any time,
/// also right after `hangupConnection()`, and such a stream is another call.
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

    /// (a) In call 1, the app hung up and call 1's `onStreamUnavailable` was delivered; the offer
    /// that brings call 2 is applied and answered, and call 2 is shown once with its own details.
    func test_R110a_offerForANewCallAfterHangingUpTheLastIsShown() async throws {
        try await inCall1()
        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)
        try await gatewayOffer(revision: 2, [.removes("call-1")])
        let ended = await eventually(timeout: 5) { self.seen.unavailable == ["call-1"] }
        XCTAssertTrue(ended, "call 1's end reported")

        try await gatewayOffer(revision: 3, [.adds("call-2", from: "+15550000002")])

        let shown = await eventually(timeout: 5) { self.seen.available.contains("call-2") }
        XCTAssertTrue(shown, "call 2 shown")
        XCTAssertEqual(count(seen.available, "call-2"), 1)
        XCTAssertEqual(seen.from("call-2"), "+15550000002")
        XCTAssertEqual(pcm.handleSubscribeSdpOfferCallCount, 3)
        XCTAssertEqual(sig.answerSdpCalls.count, 3, "every offer answered")
    }

    /// (b) The app hung up; before call 1's `onStreamUnavailable`, a late offer still carries
    /// call 1 alone. It is applied and answered; call 1 is still held, so it is not shown again.
    func test_R110b_lateOfferStillCarryingTheHeldStreamAloneDoesNotShowItAgain() async throws {
        try await inCall1()
        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)

        try await gatewayOffer(revision: 2, [.adds("call-1", from: "+15550000001")])

        let shownAgain = await eventually(timeout: 0.3) { self.count(self.seen.available, "call-1") > 1 }
        XCTAssertFalse(shownAgain, "call 1 is held: no second onStreamAvailable")
        XCTAssertEqual(pcm.handleSubscribeSdpOfferCallCount, 2)
        XCTAssertEqual(sig.answerSdpCalls.count, 2)
        XCTAssertEqual(seen.unavailable, [])
    }

    /// (b) As above, with the late offer also bringing a new call: call 1 is not shown again, the
    /// new call is shown once with its details.
    func test_R110b_lateOfferCarryingTheHeldStreamAndANewCallShowsOnlyTheNewCall() async throws {
        try await inCall1()
        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)

        try await gatewayOffer(revision: 2, [.adds("call-1", from: "+15550000001"), .adds("call-2", from: "+15550000002")])

        let shown = await eventually(timeout: 5) { self.seen.available.contains("call-2") }
        XCTAssertTrue(shown, "the new call is shown")
        XCTAssertEqual(count(seen.available, "call-1"), 1, "call 1 is not shown a second time")
        XCTAssertEqual(count(seen.available, "call-2"), 1)
        XCTAssertEqual(seen.from("call-2"), "+15550000002")
        XCTAssertEqual(sig.answerSdpCalls.count, 2)
    }

    /// (b) The reason is that the app still holds the stream, not the hang-up: an offer that
    /// carries a held stream again, with no hang-up at all, does not show it a second time.
    func test_R110b_offerCarryingAHeldStreamWithoutAHangupDoesNotShowItAgain() async throws {
        try await inCall1()

        try await gatewayOffer(revision: 2, [.adds("call-1", from: "+15550000001")])

        let shownAgain = await eventually(timeout: 0.3) { self.count(self.seen.available, "call-1") > 1 }
        XCTAssertFalse(shownAgain, "a held stream is a duplicate: no second onStreamAvailable")
        XCTAssertEqual(sig.answerSdpCalls.count, 2, "the offer is answered")
    }

    /// After the app's own hang-up, the gateway's offer that removes call 1 is applied and
    /// answered, and call 1's `onStreamUnavailable` fires exactly once (not zero, not twice). The
    /// offer that then brings call 2 shows it once.
    func test_R128_removalOfferAfterTheAppsHangupEndsTheCallExactlyOnceThenCall2IsShown() async throws {
        try await inCall1()
        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)

        try await gatewayOffer(revision: 2, [.removes("call-1")])
        let ended = await eventually(timeout: 5) { self.seen.unavailable == ["call-1"] }
        XCTAssertTrue(ended, "onStreamUnavailable fires after the app's own hang-up")
        let endedTwice = await eventually(timeout: 0.3) { self.seen.unavailable.count > 1 }
        XCTAssertFalse(endedTwice, "exactly once")
        XCTAssertEqual(sig.answerSdpCalls.count, 2, "the removal offer is answered")

        try await gatewayOffer(revision: 3, [.adds("call-2", from: "+15550000002")])
        let shown = await eventually(timeout: 5) { self.seen.available.contains("call-2") }
        XCTAssertTrue(shown, "call 2 shown")
        XCTAssertEqual(count(seen.available, "call-2"), 1)
        XCTAssertEqual(seen.from("call-2"), "+15550000002")
        XCTAssertEqual(seen.unavailable, ["call-1"])
        XCTAssertEqual(sig.answerSdpCalls.count, 3)
    }

    /// (c) After call 1's `onStreamUnavailable`, an offer that brings the id call-1 again shows
    /// it: the id is new to the SDK again.
    func test_R110c_streamOfferedAgainAfterItsUnavailableIsShown() async throws {
        try await inCall1()
        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)

        try await gatewayOffer(revision: 2, [.removes("call-1")])
        let ended = await eventually(timeout: 5) { self.seen.unavailable == ["call-1"] }
        XCTAssertTrue(ended, "onStreamUnavailable fires after the app's own hang-up, once")

        try await gatewayOffer(revision: 3, [.adds("call-1", from: "+15550000001")])
        let shown = await eventually(timeout: 5) { self.count(self.seen.available, "call-1") == 2 }
        XCTAssertTrue(shown, "the id is new to the SDK again and is shown")
        XCTAssertEqual(seen.unavailable, ["call-1"])
        XCTAssertEqual(sig.answerSdpCalls.count, 3)
    }

    /// The app holds no call stream (say it asked for an outbound connection and nothing arrived
    /// yet) and hangs up: nothing changes for the app, no callback and no error. A stream the
    /// gateway offers then is another call: shown once with its details, not suppressed.
    func test_R118_hangupWhileHoldingNoCallStreamChangesNothingAndTheNextStreamIsShown() async throws {
        let result = try await sut.hangupConnection(endpoint: "+15550000009", type: .phoneNumber)
        XCTAssertEqual(result.result, "bye", "returns as the gateway answers it")
        XCTAssertEqual(seen.available, [])
        XCTAssertEqual(seen.unavailable, [])

        try await gatewayOffer(revision: 1, [.adds("call-9", from: "+15550000009")])

        let shown = await eventually(timeout: 5) { self.seen.available == ["call-9"] }
        XCTAssertTrue(shown, "the stream is another call and is shown")
        XCTAssertEqual(seen.from("call-9"), "+15550000009")
        XCTAssertEqual(seen.unavailable, [], "the earlier hang-up does not end it")
        XCTAssertEqual(sig.answerSdpCalls.count, 1)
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
