import XCTest
import WebRTC
@testable import BandwidthRTC

/// R-137: a second call arrives for an endpoint that is in a call. The application tells the calls
/// apart by stream id; nothing new is sent or received for it.
///
/// Start of every case: connected, in call 1 (stream `call-1`, presented). On the wire every
/// gateway offer is applied and answered; `acceptStream()` and `declineStream()` name no stream;
/// `hangupConnection()` sends the id the application passes. What the gateway does with each
/// request (which call ends, when the switch happens) is its own: here the gateway's offers are
/// scripted to follow it, and the tests check what the application sees.
///
/// The mock peer manager stands in for applying an offer: what the real manager would report while
/// applying it (a stream added or removed) is delivered from `onHandleSubscribeSdpOffer`.
final class SecondCallWhileInACallTests: XCTestCase {

    /// What the application was told, in order.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        private var streams: [String: RtcStream] = [:]

        func available(_ stream: RtcStream) {
            lock.lock()
            log.append("SA:\(stream.streamId)")
            streams[stream.streamId] = stream
            lock.unlock()
        }

        func unavailable(_ streamId: String) {
            lock.lock()
            log.append("SU:\(streamId)")
            lock.unlock()
        }

        func error() {
            lock.lock()
            log.append("error")
            lock.unlock()
        }

        func reconnecting() {
            lock.lock()
            log.append("reconnecting")
            lock.unlock()
        }

        var events: [String] {
            lock.lock()
            defer {
                lock.unlock()
            }
            return log
        }

        func stream(_ streamId: String) -> RtcStream? {
            lock.lock()
            defer {
                lock.unlock()
            }
            return streams[streamId]
        }
    }

    private var sig: MockSignalingClient!
    private var pcm: MockPeerConnectionManager!
    private var sut: BandwidthRTCClient!
    private var seen: Seen!
    private let factory = RTCPeerConnectionFactory()
    private var revision = 0

    override func tearDown() async throws {
        sut = nil
        pcm = nil
        sig = nil
        seen = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private enum Change {
        case adds(String, from: String, autoAccepted: Bool)
        case removes(String)
    }

    /// Connected with `autoAccept`, and in call 1.
    private func inCall1(autoAccept: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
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
        sut.onDisconnected = { _ in
            seen.error()
        }
        sut.onReconnecting = {
            seen.reconnecting()
        }
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "second-call"), options: RtcOptions(autoAccept: autoAccept))
        try await gatewayOffer([.adds("call-1", from: "+15550000001", autoAccepted: true)], file: file, line: line)
        await waitFor("call 1 presented", file: file, line: line) { seen.events == ["SA:call-1"] }
    }

    /// The gateway's next subscribe offer; applying it reports `changes`, in that order. Returns
    /// once the offer has been answered.
    private func gatewayOffer(_ changes: [Change], file: StaticString = #filePath, line: UInt = #line) async throws {
        revision += 1
        let pcm = self.pcm!
        let factory = self.factory
        pcm.onHandleSubscribeSdpOffer = {
            for change in changes {
                switch change {
                case .adds(let streamId, let from, let autoAccepted):
                    let stream = factory.mediaStream(withStreamId: streamId)
                    pcm.onStreamAvailable?(stream, [.audio], TrackMetadata(from: from, fromType: "phoneNumber", autoAccepted: autoAccepted))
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
        await waitFor("the offer with revision \(revision) applied and answered", file: file, line: line) {
            self.sig.answerSdpCalls.count == answersBefore + 1
        }
    }

    /// Nothing more reaches the application for a short while.
    private func assertNothingMore(than expected: [String], file: StaticString = #filePath, line: UInt = #line) async {
        let more = await eventually(timeout: 0.3) { self.seen.events.count > expected.count }
        XCTAssertFalse(more, "nothing more: \(seen.events)", file: file, line: line)
        XCTAssertEqual(seen.events, expected, file: file, line: line)
    }

    /// Call 2 offered as a prompt (not auto-accepted) while call 1 is up.
    private func call2OfferedAsAPrompt(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await inCall1(autoAccept: false, file: file, line: line)
        try await gatewayOffer([.adds("call-2", from: "+15550000002", autoAccepted: false)], file: file, line: line)
        await waitFor("call 2 offered", file: file, line: line) { self.seen.events.count == 2 }
        XCTAssertEqual(seen.events, ["SA:call-1", "SA:call-2"], "call 2 shown, nothing for call 1", file: file, line: line)
        XCTAssertEqual(seen.stream("call-2")?.autoAccepted, false, file: file, line: line)
        XCTAssertEqual(seen.stream("call-2")?.from, "+15550000002", file: file, line: line)
    }

    // MARK: - (a) auto-accept

    /// (a) An offer takes call 1 away, then an offer adds call 2: unavailable for call 1, then
    /// available for call 2 with its own details, each once; no error, no onReconnecting.
    func test_R137a_autoAcceptSecondCallReplacesTheFirstInTwoOffers() async throws {
        try await inCall1(autoAccept: true)

        try await gatewayOffer([.removes("call-1")])
        try await gatewayOffer([.adds("call-2", from: "+15550000002", autoAccepted: true)])

        await waitFor("call 2 presented") { self.seen.events.count == 3 }
        await assertNothingMore(than: ["SA:call-1", "SU:call-1", "SA:call-2"])
        XCTAssertEqual(seen.stream("call-2")?.from, "+15550000002", "call 2's own details")
        XCTAssertTrue(sut.isConnected)
    }

    // MARK: - (b) not auto-accept

    /// (b) Call 2 is offered as a prompt while call 1 is up: available for call 2 (not
    /// auto-accepted) once, nothing for call 1.
    func test_R137b_secondCallOfferedAsAPromptWhileTheFirstIsUp() async throws {
        try await call2OfferedAsAPrompt()
        await assertNothingMore(than: ["SA:call-1", "SA:call-2"])
    }

    /// (b1) The application accepts: `acceptStream()` names no stream; once the gateway has
    /// switched (its offer takes call 1 away), unavailable for call 1, once; call 2 is not shown
    /// again.
    func test_R137b1_acceptingTheSecondCallEndsTheFirstOnce() async throws {
        try await call2OfferedAsAPrompt()

        try await sut.acceptStream()
        XCTAssertEqual(sig.acceptStreamCallCount, 1)
        try await gatewayOffer([.removes("call-1")])

        await waitFor("call 1 ended") { self.seen.events.count == 3 }
        await assertNothingMore(than: ["SA:call-1", "SA:call-2", "SU:call-1"])
    }

    /// (b2) The application declines: call 1 goes on with nothing for it; call 2 ends as a
    /// declined call ends today (the gateway's offer takes it away).
    func test_R137b2_decliningTheSecondCallLeavesTheFirstAlone() async throws {
        try await call2OfferedAsAPrompt()

        try await sut.declineStream()
        XCTAssertEqual(sig.declineStreamCallCount, 1)
        try await gatewayOffer([.removes("call-2")])

        await waitFor("call 2 ended") { self.seen.events.count == 3 }
        await assertNothingMore(than: ["SA:call-1", "SA:call-2", "SU:call-2"])
    }

    /// (b3) `hangupConnection()` with call 2's id: sent with that id; as (b2).
    func test_R137b3_hangingUpTheSecondCallLeavesTheFirstAlone() async throws {
        try await call2OfferedAsAPrompt()

        _ = try await sut.hangupConnection(endpoint: "+15550000002", type: .phoneNumber)
        XCTAssertEqual(sig.hangupCalls.map { $0.endpoint }, ["+15550000002"], "the id the application passed")
        try await gatewayOffer([.removes("call-2")])

        await waitFor("call 2 ended") { self.seen.events.count == 3 }
        await assertNothingMore(than: ["SA:call-1", "SA:call-2", "SU:call-2"])
    }

    /// (b4) `hangupConnection()` with call 1's id: unavailable for call 1, once; the prompt for
    /// call 2 stays and can still be accepted.
    func test_R137b4_hangingUpTheFirstCallLeavesThePromptPending() async throws {
        try await call2OfferedAsAPrompt()

        _ = try await sut.hangupConnection(endpoint: "+15550000001", type: .phoneNumber)
        XCTAssertEqual(sig.hangupCalls.map { $0.endpoint }, ["+15550000001"], "the id the application passed")
        try await gatewayOffer([.removes("call-1")])
        await waitFor("call 1 ended") { self.seen.events.count == 3 }
        XCTAssertEqual(seen.events, ["SA:call-1", "SA:call-2", "SU:call-1"])

        try await sut.acceptStream()
        XCTAssertEqual(sig.acceptStreamCallCount, 1, "the prompt can still be accepted")
        await assertNothingMore(than: ["SA:call-1", "SA:call-2", "SU:call-1"])
    }

    /// (b5) `hangupConnection()` with an id that matches neither call: sent with that id, as
    /// today; the gateway applies today's rule, here as (b2).
    func test_R137b5_hangingUpWithAnIdMatchingNeitherCallIsSentAsPassed() async throws {
        try await call2OfferedAsAPrompt()

        _ = try await sut.hangupConnection(endpoint: "+15559999999", type: .phoneNumber)
        XCTAssertEqual(sig.hangupCalls.map { $0.endpoint }, ["+15559999999"], "the id the application passed")
        try await gatewayOffer([.removes("call-2")])

        await waitFor("call 2 ended") { self.seen.events.count == 3 }
        await assertNothingMore(than: ["SA:call-1", "SA:call-2", "SU:call-2"])
    }

    // MARK: - (c) one offer with both changes

    /// (c) As (a), with both changes in one offer: both callbacks, each once. Their order is not
    /// guaranteed (it follows the order the media library reports them in), so both orders are
    /// checked and neither is asserted.
    func test_R137c_bothChangesInOneOfferGiveBothCallbacksOnceEach() async throws {
        let orders: [[Change]] = [
            [.removes("call-1"), .adds("call-2", from: "+15550000002", autoAccepted: true)],
            [.adds("call-2", from: "+15550000002", autoAccepted: true), .removes("call-1")],
        ]
        for changes in orders {
            revision = 0
            try await inCall1(autoAccept: true)

            try await gatewayOffer(changes)

            await waitFor("both callbacks") { self.seen.events.count == 3 }
            let more = await eventually(timeout: 0.3) { self.seen.events.count > 3 }
            XCTAssertFalse(more, "nothing more: \(seen.events)")
            XCTAssertEqual(Set(seen.events.dropFirst()), ["SU:call-1", "SA:call-2"])
            XCTAssertEqual(seen.stream("call-2")?.from, "+15550000002")
        }
    }
}
