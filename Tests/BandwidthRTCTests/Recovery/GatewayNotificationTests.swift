import XCTest
import WebRTC
@testable import BandwidthRTC

/// The gateway's `ready` and `hangup` notifications and the call details of an offered call
/// (catalogue rows R-104, R-108, R-109 and R-113).
///
/// - `ready`: the application's `onReady` fires exactly once per session, when the gateway's
///   `ready` notification arrives, with what it carries. Not when `setMediaPreferences` is
///   answered, not when `connect()` returns, and not again for a repeated or replayed `ready`.
/// - `hangup`: the SDK takes nothing from it. A call's end reaches the application through the
///   subscribe offer that removes its stream, so one or two `hangup` notifications change nothing.
/// - `autoAccepted`: a call whose details have no `autoAccepted` (gateways omit it when it is
///   false) reaches the application with `autoAccepted` false.
final class GatewayNotificationTests: XCTestCase {

    // MARK: - Helpers

    private let gatewayReady = Data("{\"endpointId\":\"ep-gw\",\"deviceId\":\"dev-gw\",\"territory\":\"US\",\"region\":\"us-east-1\"}".utf8)

    /// Records the metadata of every `onReady` as well as counting it in the harness's events.
    private func recordReadyMetadata(_ h: RecoveryHarness) -> LockedBox<[ReadyMetadata]> {
        let received = LockedBox<[ReadyMetadata]>([])
        let events = h.events
        h.sut.onReady = { metadata in
            received.value.append(metadata)
            events.ready()
        }
        return received
    }

    /// Polls for `timeout` and returns whether `condition` ever held. Used to check that something
    /// does NOT happen: a pass waits the whole timeout, and anything that does happen shows up long
    /// before it ends.
    private func happensWithin(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        return await eventually(timeout: timeout, condition)
    }

    /// Application callbacks other than `ready` (stream events, errors).
    private func streamAndErrorCallbacks(_ h: RecoveryHarness) -> [String] {
        return h.events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") && $0 != "ready" }
    }

    private func signalingCalls(_ h: RecoveryHarness) -> [String] {
        return h.events.timeline.filter { $0.hasPrefix("sig:") }
    }

    /// The gateway's subscribe `sdpOffer` notification, with `trackMetadata` exactly as given.
    private func gatewaySubscribeOffer(_ h: RecoveryHarness, revision: Int, trackMetadataJson: String) throws {
        let json = "{\"peerType\":\"subscribe\",\"sdpOffer\":\"gateway-subscribe-offer-\(revision)\",\"sdpRevision\":\(revision),\"trackMetadata\":\(trackMetadataJson)}"
        h.sig.triggerEvent("sdpOffer", data: Data(json.utf8))
    }

    // MARK: - R-113: once per session, at the gateway's ready

    func test_R113_onReadyFiresAtTheGatewaysReadyNotWhenConnectReturns() async throws {
        let h = RecoveryHarness()
        let received = recordReadyMetadata(h)
        h.sig.readyAfterSetup = nil
        let sut = h.sut
        let authParams = h.authParams
        let connect = Task {
            try await sut.connect(authParams: authParams)
        }
        await waitFor("the setup finished") { sut.isConnected }
        XCTAssertEqual(h.events.readyCount, 0, "not when setMediaPreferences is answered, not when the setup has finished")

        h.sig.triggerEvent("ready", data: gatewayReady)
        await waitFor("onReady") { h.events.readyCount == 1 }
        try await connect.value

        // It carries what the gateway's ready carries
        let metadata = try XCTUnwrap(received.value.first)
        XCTAssertEqual(metadata.endpointId, "ep-gw")
        XCTAssertEqual(metadata.deviceId, "dev-gw")
        XCTAssertEqual(metadata.territory, "US")
        XCTAssertEqual(metadata.region, "us-east-1")
        XCTAssertEqual(received.value.count, 1)
    }

    /// A gateway `ready` that arrives while the SDK is still setting the session up is the one
    /// `onReady` of the session; the end of the setup adds none.
    func test_R113_readyArrivingDuringSetupIsDeliveredOnce() async throws {
        let h = RecoveryHarness()
        let received = recordReadyMetadata(h)
        let sig = h.sig
        sig.readyAfterSetup = nil
        let record = sig.onCall
        let ready = gatewayReady
        let sent = LockedBox(false)
        sig.onCall = { [weak sig] call in
            record?(call)
            guard call == "setMediaPreferences", !sent.value else {
                return
            }
            sent.value = true
            sig?.triggerEvent("ready", data: ready)
        }

        try await h.connect()
        await waitFor("onReady") { h.events.readyCount >= 1 }
        let more = await happensWithin(0.3) { h.events.readyCount > 1 }

        XCTAssertTrue(sent.value)
        XCTAssertFalse(more, "exactly one onReady for the session")
        XCTAssertEqual(received.value.map { $0.endpointId }, ["ep-gw"], "the gateway's ready, not the setup's result")
    }

    /// Each session gets its own single `onReady`: after disconnect() and connect() again, the new
    /// session's gateway `ready` fires it once more.
    func test_R113_onReadyOncePerSession() async throws {
        let h = RecoveryHarness()
        try await connectThenReady(h.sut, h.sig, authParams: h.authParams, ready: gatewayReady)
        await waitFor("first session's onReady") { h.events.readyCount == 1 }

        await h.sut.disconnect()
        await waitFor("disconnected") { h.state == .idle }
        // The teardown dropped the injected mocks
        h.sut.signaling = h.sig
        h.sut.peerConnectionManager = h.pcm
        let sut = h.sut
        let authParams = h.authParams
        let connect = Task {
            try await sut.connect(authParams: authParams)
        }
        await waitFor("the second setup finished") { sut.isConnected }
        XCTAssertEqual(h.events.readyCount, 1, "nothing when the second setup has finished")

        h.sig.triggerEvent("ready", data: gatewayReady)
        await waitFor("second session's onReady") { h.events.readyCount == 2 }
        try await connect.value
        let more = await happensWithin(0.3) { h.events.readyCount > 2 }
        XCTAssertFalse(more)
    }

    // MARK: - R-108: a second ready changes nothing

    func test_R108_secondReadyOnTheSameSessionDoesNotCallOnReadyAgain() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.sig.triggerEvent("ready", data: gatewayReady)
        await waitFor("onReady") { h.events.readyCount >= 1 }
        let readyAfterFirst = h.events.readyCount
        let callbacksBefore = streamAndErrorCallbacks(h)
        let callsBefore = signalingCalls(h)

        h.sig.triggerEvent("ready", data: gatewayReady)
        let calledAgain = await happensWithin(0.3) { h.events.readyCount > readyAfterFirst }

        XCTAssertFalse(calledAgain, "onReady is not called again")
        XCTAssertEqual(h.events.readyCount, 1, "once for the session")
        XCTAssertEqual(streamAndErrorCallbacks(h), callbacksBefore, "SA 0 / SU 0 / SR 0, no error")
        XCTAssertEqual(signalingCalls(h), callsBefore, "nothing sent because of it")
        XCTAssertEqual(h.state, .connected)
    }

    /// The gateway replays its journal after a recovery, `ready` included: the replayed `ready`
    /// does not reach the application.
    func test_R108_readyReplayedAfterARecoveryDoesNotCallOnReadyAgain() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.sig.triggerEvent("ready", data: gatewayReady)
        await waitFor("onReady") { h.events.readyCount >= 1 }
        let readyBefore = h.events.readyCount

        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }
        let callbacksBefore = streamAndErrorCallbacks(h)
        h.sig.triggerEvent("ready", data: gatewayReady)
        let calledAgain = await happensWithin(0.3) { h.events.readyCount > readyBefore }

        XCTAssertFalse(calledAgain)
        XCTAssertEqual(streamAndErrorCallbacks(h), callbacksBefore)
        XCTAssertEqual(h.state, .connected)
    }

    // MARK: - R-109: hangup notifications change nothing

    func test_R109_hangupNotificationOnceOrTwiceChangesNothing() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        let callbacksBefore = h.events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }
        let callsBefore = signalingCalls(h)
        let hangup = Data("{\"status\":\"completed\",\"message\":\"call ended\"}".utf8)

        h.sig.triggerEvent("hangup", data: hangup)
        h.sig.triggerEvent("hangup", data: hangup)
        let changed = await happensWithin(0.3) {
            h.events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") } != callbacksBefore
        }

        XCTAssertFalse(changed, "no callback because of either")
        XCTAssertEqual(h.events.unavailable, [], "a call ends through the offer that removes its stream, not through hangup")
        XCTAssertEqual(h.events.errors, [])
        XCTAssertEqual(signalingCalls(h), callsBefore, "nothing sent because of either")
        XCTAssertEqual(h.state, .connected)
        XCTAssertTrue(h.sut.isConnected)
        XCTAssertTrue(h.sut.callStreams.contains("call-1"), "the call is still held")
    }

    // MARK: - R-104: a missing autoAccepted reaches the application as false

    /// The gateway's offer for a call that needs the user's accept, with call details that have no
    /// `autoAccepted` field (deployed gateways omit it when it is false).
    func test_R104_missingAutoAcceptedInTheOffersDetailsReachesTheAppAsFalse() async throws {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(autoAccept: false))
        let pcm = h.pcm
        // Applying the offer delivers the call's track with the details the SDK decoded from it
        pcm.onHandleSubscribeSdpOffer = { [weak pcm] in
            guard let pcm else {
                return
            }
            pcm.deliverRemoteStream(streamId: "call-1", trackId: "track-1", metadata: pcm.handleSubscribeSdpOfferMetadataArg?["track-1"])
        }

        try gatewaySubscribeOffer(h, revision: 2, trackMetadataJson: "{\"track-1\":{\"from\":\"+15550000001\",\"fromType\":\"phoneNumber\",\"tags\":\"inbound\"}}")
        await waitFor("call announced") { h.events.available.count == 1 }

        let call = try XCTUnwrap(h.events.available.first)
        XCTAssertEqual(call.streamId, "call-1")
        XCTAssertEqual(call.autoAccepted, false, "false, not nil")
        XCTAssertEqual(call.from, "+15550000001")
        XCTAssertEqual(call.fromType, "phoneNumber")
        XCTAssertEqual(call.tags, "inbound")
        // The call waits for the user: nothing is sent until the application accepts or declines
        let waited = await happensWithin(0.3) { h.sig.acceptStreamCallCount + h.sig.declineStreamCallCount > 0 }
        XCTAssertFalse(waited)
    }

    /// A call delivered with no details at all also reaches the application with `autoAccepted`
    /// false.
    func test_R104_noCallDetailsAtAllReachTheAppAsFalse() async throws {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(autoAccept: false))

        let call = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0", metadata: nil))

        XCTAssertEqual(call.autoAccepted, false)
    }

    /// An `autoAccepted` the gateway does send is passed through as it is.
    func test_R104_autoAcceptedTheGatewaySendsIsPassedThrough() async throws {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(autoAccept: false))

        let accepted = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0", metadata: TrackMetadata(autoAccepted: true)))
        let waiting = try XCTUnwrap(h.startCall(streamId: "call-2", trackId: "track-2", mid: "1", metadata: TrackMetadata(autoAccepted: false)))

        XCTAssertEqual(accepted.autoAccepted, true)
        XCTAssertEqual(waiting.autoAccepted, false)
    }
}
