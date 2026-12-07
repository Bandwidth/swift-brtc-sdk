import XCTest
import WebRTC
@testable import BandwidthRTC

/// The incoming-call prompt and outbound requests across a recovery (catalogue section 3).
final class RecoveryCallPromptTests: XCTestCase {

    private let parkedCall = TrackMetadata(from: "+15551230000", fromType: "phone", autoAccepted: false, tags: "t1")

    /// Connected with `autoAccept: false` and one parked call offered to the application. The
    /// recovery's first `recoverSession` is held so the test can act while it is running.
    private func parkedCallDuringRecovery(restored: Bool = true) async throws -> (RecoveryHarness, RtcStream) {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect(options: RtcOptions(autoAccept: false))
        let offered = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0", metadata: parkedCall))
        if restored {
            h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        }
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        return (h, offered)
    }

    private func releaseRecovery(_ h: RecoveryHarness) {
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
    }

    func test_R30_pendingPromptSurvivesRecoveryAndIsPresentedOnce() async throws {
        let (h, offered) = try await parkedCallDuringRecovery()
        // The recovered offer carries different details; the ones given at the prompt stand
        h.gatewayRestores([
            RestoredStream(
                streamId: "call-1",
                trackId: "track-1-recovered",
                mid: "0",
                metadata: TrackMetadata(from: "other", fromType: "endpoint", autoAccepted: true, tags: "t2")
            ),
        ])

        releaseRecovery(h)
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }

        XCTAssertEqual(h.events.available.count, 1, "the prompt is presented once in total")
        XCTAssertEqual(h.events.unavailable, [])
        let event = try XCTUnwrap(h.events.recovered.first)
        XCTAssertEqual(event.stream, offered)
        XCTAssertEqual(event.stream.autoAccepted, false)
        XCTAssertEqual(event.stream.from, "+15551230000")
        XCTAssertEqual(event.stream.fromType, "phone")
        XCTAssertEqual(event.stream.tags, "t1")
        XCTAssertEqual(h.sig.recoverSessionCalls.first?.subscribeStreams, [RecoverSessionSubscribeStream(streamId: "call-1", mid: "0")])
        // autoAccept is sent once, on the first connect; the recovery does not resend it
        XCTAssertEqual(h.sig.setMediaPreferencesAutoAcceptArgs, [false])
        XCTAssertEqual(h.sig.acceptStreamCallCount + h.sig.declineStreamCallCount, 0)
    }

    /// An accept during the recovery fails at once and is never sent, also not after the
    /// recovery. The prompt is untouched: recovered once, still pending, and an accept made after
    /// `onStreamRecovered` goes out as usual.
    func test_R31_R64_acceptDuringRecoveryFailsAtOnceAndIsNeverSent() async throws {
        let (h, offered) = try await parkedCallDuringRecovery()
        let sut = h.sut

        await h.assertFailsAtOnce("acceptStream") {
            try await sut.acceptStream()
        }

        releaseRecovery(h)
        await waitFor("prompt recovered") { h.state == .connected && h.events.recovered.count == 1 }
        let sent = await eventually(timeout: 0.3) { h.sig.acceptStreamCallCount > 0 }
        XCTAssertFalse(sent, "the accept made during the recovery is never sent")
        XCTAssertEqual(h.events.recovered.map { $0.stream }, [offered])
        XCTAssertEqual(h.events.available.count, 1)
        XCTAssertEqual(h.events.unavailable, [], "the prompt is still pending")

        try await h.sut.acceptStream()
        XCTAssertEqual(h.sig.acceptStreamCallCount, 1, "an accept after the recovery goes out once")
    }

    /// A decline during the recovery fails at once and is never sent, also not after the
    /// recovery. The prompt is untouched; a decline made after `onStreamRecovered` goes out as
    /// usual, and the gateway then removes the declined call's stream.
    func test_R32_R65_declineDuringRecoveryFailsAtOnceAndIsNeverSent() async throws {
        let (h, _) = try await parkedCallDuringRecovery()
        let sut = h.sut

        await h.assertFailsAtOnce("declineStream") {
            try await sut.declineStream()
        }

        releaseRecovery(h)
        await waitFor("prompt recovered") { h.state == .connected && h.events.recovered.count == 1 }
        let sent = await eventually(timeout: 0.3) { h.sig.declineStreamCallCount > 0 }
        XCTAssertFalse(sent, "the decline made during the recovery is never sent")
        XCTAssertEqual(h.events.unavailable, [], "the prompt is still pending")

        try await h.sut.declineStream()
        XCTAssertEqual(h.sig.declineStreamCallCount, 1, "a decline after the recovery goes out once")
        h.pcm.onStreamUnavailable?("call-1")
        XCTAssertEqual(h.events.unavailable, ["call-1"])
        XCTAssertEqual(h.state, .connected)
    }

    func test_R33_promptThatTimedOutDuringOutageEndsAfterRecovery() async throws {
        let (h, _) = try await parkedCallDuringRecovery(restored: false)

        releaseRecovery(h)
        await waitFor("stream reported ended") { h.state == .connected && h.events.unavailable.count == 1 }

        XCTAssertEqual(h.events.unavailable, ["call-1"])
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.available.count, 1)
    }

    func test_R34_callRequestDuringOutageIsOfferedAfterRecovery() async throws {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(autoAccept: false))
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1", mid: "0", metadata: parkedCall)])

        h.loseConnection()
        await waitFor("call offered") { h.state == .connected && h.events.available.count == 1 }

        XCTAssertEqual(h.sig.recoverSessionCalls.first?.subscribeStreams, [])
        let offered = try XCTUnwrap(h.events.available.first)
        XCTAssertEqual(offered.streamId, "call-1")
        XCTAssertEqual(offered.autoAccepted, false)
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertLessThan(h.events.firstIndex(of: "pc:closeRetiredPeerConnections") ?? Int.max, h.events.firstIndex(of: "SA:call-1") ?? -1)
    }

    func test_R35_requestInFlightAtTheLossFailsAndIsNeverResent() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        try await h.publish()
        h.sig.holdRequestOutbound = true
        let outbound = Task {
            try await h.sut.requestOutboundConnection(id: "+15551230000", type: .phoneNumber)
        }
        await waitFor("request sent") { h.sig.isRequestOutboundPending }

        h.loseConnection()

        do {
            _ = try await outbound.value
            XCTFail("A request in flight at the loss must fail")
        } catch {
            XCTAssertEqual(error as? BandwidthRTCError, .webSocketDisconnected)
        }
        await waitFor("session back") { h.state == .connected && h.sig.recoverSessionCalls.count == 1 }
        XCTAssertEqual(h.sig.requestOutboundCalls.count, 1, "never sent again")
    }

    /// An outbound request during the recovery fails at once and is never sent, also not after
    /// the recovery, so no call is set up by it.
    func test_R36_requestDuringRecoveryFailsAtOnceAndIsNeverSent() async throws {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect()
        try await h.publish()
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        let sut = h.sut

        await h.assertFailsAtOnce("requestOutboundConnection") {
            _ = try await sut.requestOutboundConnection(id: "+15551230000", type: .phoneNumber)
        }

        releaseRecovery(h)
        await waitFor("session back") { h.state == .connected && h.sut.isConnected }
        let sent = await eventually(timeout: 0.3) { !h.sig.requestOutboundCalls.isEmpty }
        XCTAssertFalse(sent, "never sent, also not after the recovery")
        XCTAssertEqual(h.events.errors, [])
    }

    /// The gateway replays its journal on the recovered session: the subscribe offer and the
    /// pending prompt's stream arrive again, unchanged. The offer is answered; the prompt is not
    /// presented again and no stream callback follows.
    func test_R37_replayedMessagesAfterARecoveryDoNotPresentThePromptAgain() async throws {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(autoAccept: false))
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0", metadata: parkedCall)
        let restored = LockedBox<RTCMediaStream?>(nil)
        let pcm = h.pcm
        pcm.onAnswerInitialOffer = { [weak pcm] pcType in
            guard pcType == .subscribe, let pcm else {
                return
            }
            let stream = pcm.makeDeliveredStream(streamId: "call-1", trackId: "track-1-recovered")
            restored.value = stream
            DispatchQueue.main.async { [weak pcm] in
                pcm?.onStreamAvailable?(stream, [.audio], self.parkedCall)
            }
        }

        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }
        let appEventsAfterRecovery = h.events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }

        // The replayed subscribe offer is answered like any other
        let answersBefore = h.sig.answerSdpCalls.count
        h.sig.triggerEvent("sdpOffer", data: Data("{\"sdpOffer\":\"v=0...\",\"peerType\":\"subscribe\",\"sdpRevision\":2}".utf8))
        await waitFor("replayed offer answered") { h.sig.answerSdpCalls.count == answersBefore + 1 }
        // The replayed stream for the prompt already presented
        let replayed = try XCTUnwrap(restored.value)
        h.pcm.onStreamAvailable?(replayed, [.audio], parkedCall)

        XCTAssertEqual(h.events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }, appEventsAfterRecovery)
        XCTAssertEqual(h.events.available.count, 1, "the prompt is presented once in total")
        XCTAssertEqual(h.events.recovered.count, 1)
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.sig.acceptStreamCallCount + h.sig.declineStreamCallCount, 0)
    }
}
