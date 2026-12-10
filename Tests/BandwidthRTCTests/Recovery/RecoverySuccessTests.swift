import XCTest
import WebRTC
@testable import BandwidthRTC

/// A recovery that succeeds on the first attempt, by starting state (catalogue section 2), and the
/// stream facade rules every in-call scenario asserts (catalogue section 8).
final class RecoverySuccessTests: XCTestCase {

    // MARK: - Helpers

    private func subscribe(_ streamId: String, _ mid: String) -> RecoverSessionSubscribeStream {
        return RecoverSessionSubscribeStream(streamId: streamId, mid: mid)
    }

    /// Signaling calls made from the recovery connect onwards.
    private func signalingCallsFromRecoveryConnect(_ h: RecoveryHarness, attempt: Int = 1) -> [String] {
        let timeline = h.events.timeline
        guard let start = timeline.firstIndex(of: "sig:connect(\(attempt))") else {
            return []
        }
        return timeline[start...].filter { $0.hasPrefix("sig:") }
    }

    /// The first RPC on the recovery socket is `recoverSession`, and `setMediaPreferences` is never
    /// sent on it.
    private func assertRecoverySocketCalls(_ h: RecoveryHarness, attempt: Int = 1, file: StaticString = #filePath, line: UInt = #line) {
        let calls = signalingCallsFromRecoveryConnect(h, attempt: attempt)
        XCTAssertEqual(calls.first, "sig:connect(\(attempt))", file: file, line: line)
        XCTAssertEqual(calls.dropFirst().first, "sig:recoverSession(\(attempt))", file: file, line: line)
        XCTAssertFalse(calls.contains("sig:setMediaPreferences"), file: file, line: line)
    }

    // MARK: - Starting states

    func test_R20_idleNothingPublishedRecoversWithEmptyLists() async throws {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect()
        // The session's one onReady (scenario R-113)
        h.sig.triggerEvent("ready", data: Data("{}".utf8))
        await waitFor("the session's onReady") { h.events.readyCount == 1 }
        let answersBefore = h.sig.answerSdpCalls.count
        let readyBefore = h.events.readyCount

        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        // The session already had its onReady: a `ready` on the recovery's connection is not
        // passed to the application again (scenario R-108)
        h.sig.triggerEvent("ready", data: Data("{}".utf8))
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        // The client reads connected from the recovery's completion, just after the state is back
        await waitFor("session back") { h.state == .connected && h.sut.isConnected }

        XCTAssertEqual(h.sig.recoverSessionCalls, [RecoverSessionParams(attempt: 1, publishStreamIds: [], subscribeStreams: [])])
        assertRecoverySocketCalls(h)
        XCTAssertEqual(h.sig.answerSdpCalls.dropFirst(answersBefore).map { $0.peerType }, ["publish", "subscribe"])
        XCTAssertEqual(h.sig.offerSdpCallCount, 0)
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 1)
        XCTAssertEqual(h.events.readyCount, readyBefore, "no ready for the recovered session")
        XCTAssertEqual(h.events.available.count, 0)
        XCTAssertEqual(h.events.unavailable.count, 0)
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.errors, [])
        XCTAssertTrue(h.sut.isConnected)
    }

    func test_R21_idlePublishedRecoversAndRepublishesWithoutRecapture() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let published = try await h.publish()
        let offersBefore = h.sig.offerSdpCallCount

        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.sig.recoverSessionCalls.count == 1 }

        XCTAssertEqual(h.sig.recoverSessionCalls.first?.publishStreamIds, [published.streamId])
        XCTAssertEqual(h.sig.recoverSessionCalls.first?.subscribeStreams, [])
        assertRecoverySocketCalls(h)
        XCTAssertEqual(h.sig.offerSdpCallCount, offersBefore + 1)
        // The same local stream, still published; nothing captured again
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, 1)
        XCTAssertEqual(h.pcm.publishedStreamIds(), [published.streamId])
        XCTAssertEqual(h.events.available.count + h.events.unavailable.count + h.events.recovered.count, 0)
        XCTAssertEqual(h.events.errors, [])
    }

    /// The required proof: in a call, the connection is lost and recovered on new peers. Zero
    /// extra `onStreamAvailable`, zero `onStreamUnavailable`, one `onStreamRecovered`, and the
    /// application keeps the same stream object, which now holds the new remote track.
    func test_R22_streamSurvivesRecoverySameFacade() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let published = try await h.publish()
        let offersBefore = h.sig.offerSdpCallCount
        let answersBefore = h.sig.answerSdpCalls.count
        let readyBefore = h.events.readyCount
        let original = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])

        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }

        // P-a: one recovery connect at t0, recoverSession first, two new peers, one offerSdp
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.events.connects.map { $0.at }, [0, 0])
        XCTAssertEqual(h.sig.recoverSessionCalls, [
            RecoverSessionParams(attempt: 1, publishStreamIds: [published.streamId], subscribeStreams: [subscribe("call-1", "0")])
        ])
        assertRecoverySocketCalls(h)
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 1)
        XCTAssertEqual(h.sig.answerSdpCalls.dropFirst(answersBefore).map { $0.peerType }, ["publish", "subscribe"])
        XCTAssertEqual(h.sig.offerSdpCallCount, offersBefore + 1)
        XCTAssertEqual(h.pcm.peerEvents, ["beginPeerReplacement", "closeRetiredPeerConnections"])

        // P-b: callbacks
        XCTAssertEqual(h.events.available.count, 1)
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.recovered.count, 1)
        XCTAssertEqual(h.events.readyCount, readyBefore, "no ready for the recovered session")
        XCTAssertEqual(h.events.errors, [])

        // P-c: the same facade, now holding the new track
        let event = try XCTUnwrap(h.events.recovered.first)
        XCTAssertEqual(event.streamId, "call-1")
        XCTAssertEqual(event.stream, original)
        XCTAssertTrue(event.stream.mediaStream === original.mediaStream)
        XCTAssertEqual(event.stream.streamId, original.streamId)
        XCTAssertEqual(event.trackIds, ["track-1": "track-1-recovered"])
        XCTAssertEqual(h.events.recoveredContainerTrackIds, [["track-1-recovered"]], "new track attached before the callback")
        XCTAssertEqual(original.mediaStream.audioTracks.map { $0.trackId }, ["track-1-recovered"])

        // No re-capture; the published handle is unchanged
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, 1)
        XCTAssertEqual(h.pcm.publishedStreamIds(), [published.streamId])
        XCTAssertTrue(h.sut.isConnected)
    }

    /// Facade rule 7: the new track is in the application's stream before the previous peers are
    /// closed, so the stream never passes through a state with only an ended track.
    func test_R22_newTrackIsInTheStreamBeforeThePreviousPeersClose() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let original = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])

        // Runs after the new tracks are attached and before the previous pair is closed
        let seen = LockedBox<(trackIds: [String], closedSoFar: Int)?>(nil)
        let pcm = h.pcm
        pcm.onWaitForSubscribeIce = { [weak pcm] in
            seen.value = (original.mediaStream.audioTracks.map { $0.trackId }, pcm?.closeRetiredPeerConnectionsCallCount ?? -1)
        }

        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }

        let atIceWait = try XCTUnwrap(seen.value)
        XCTAssertEqual(atIceWait.trackIds, ["track-1-recovered"])
        XCTAssertEqual(atIceWait.closedSoFar, 0)
        XCTAssertEqual(h.pcm.closeRetiredPeerConnectionsCallCount, 1)
        let timeline = h.events.timeline
        XCTAssertLessThan(timeline.firstIndex(of: "pc:beginPeerReplacement") ?? Int.max, timeline.firstIndex(of: "pc:closeRetiredPeerConnections") ?? -1)
        XCTAssertLessThan(timeline.firstIndex(of: "pc:closeRetiredPeerConnections") ?? Int.max, timeline.firstIndex(of: "SR:call-1") ?? -1)
    }

    func test_R23_severalStreamsEachRecoverOnceWithOneOffer() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let published1 = try await h.publish()
        let published2 = try await h.publish()
        let offersBefore = h.sig.offerSdpCallCount
        let call1 = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        let call2 = try XCTUnwrap(h.startCall(streamId: "call-2", trackId: "track-2", mid: "1"))
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-2", trackId: "track-2-recovered", mid: "1"),
        ])

        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 2 }

        let params = try XCTUnwrap(h.sig.recoverSessionCalls.first)
        XCTAssertEqual(params.publishStreamIds, [published1.streamId, published2.streamId].sorted())
        XCTAssertEqual(params.subscribeStreams, [subscribe("call-1", "0"), subscribe("call-2", "1")])
        XCTAssertEqual(h.sig.offerSdpCallCount, offersBefore + 1, "one offerSdp covers every published stream")
        XCTAssertEqual(h.events.available.count, 2)
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.recovered.map { $0.streamId }.sorted(), ["call-1", "call-2"])
        for original in [call1, call2] {
            let event = try XCTUnwrap(h.events.recovered.first(where: { $0.streamId == original.streamId }))
            XCTAssertEqual(event.stream, original)
            XCTAssertTrue(event.stream.mediaStream === original.mediaStream)
        }
    }

    func test_R24_callEndedDuringOutageIsReportedAfterRecovery() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        // The recovered subscribe offer has no section for it

        h.loseConnection()
        await waitFor("stream reported ended") { h.state == .connected && h.events.unavailable.count == 1 }

        XCTAssertEqual(h.sig.recoverSessionCalls.first?.subscribeStreams, [subscribe("call-1", "0")])
        XCTAssertEqual(h.events.unavailable, ["call-1"])
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.available.count, 1)
        // Only once the recovery is complete
        XCTAssertLessThan(h.events.firstIndex(of: "pc:closeRetiredPeerConnections") ?? Int.max, h.events.firstIndex(of: "SU:call-1") ?? -1)
        XCTAssertFalse(h.sut.callStreams.contains("call-1"))
    }

    func test_R25_oneStreamSurvivesAndOneEndedDuringOutage() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let survivor = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])

        h.loseConnection()
        await waitFor("recovery outcome reported") {
            h.state == .connected && h.events.recovered.count == 1 && h.events.unavailable.count == 1
        }

        XCTAssertEqual(h.events.recovered.map { $0.streamId }, ["call-1"])
        XCTAssertEqual(h.events.recovered.first?.stream, survivor)
        XCTAssertEqual(h.events.unavailable, ["call-2"])
        XCTAssertEqual(h.events.available.count, 2)
    }

    func test_R26_gatewayPresentsAStreamTheSdkDidNotHold() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let original = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.gatewayRestores([RestoredStream(streamId: "call-9", trackId: "track-9", mid: "0")])

        h.loseConnection()
        await waitFor("recovery outcome reported") {
            h.state == .connected && h.events.available.count == 2 && h.events.unavailable.count == 1
        }

        XCTAssertEqual(h.events.unavailable, ["call-1"])
        XCTAssertEqual(h.events.recovered.count, 0)
        let added = try XCTUnwrap(h.events.available.last)
        XCTAssertEqual(added.streamId, "call-9")
        XCTAssertFalse(added.mediaStream === original.mediaStream, "a new facade")
        XCTAssertEqual(added.mediaStream.audioTracks.map { $0.trackId }, ["track-9"])
    }

    func test_R27_duplicateOfferOrNotificationAfterRecoveryDeliversNothing() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")

        // Keep the stream object the recovered peer delivers, so it can be delivered again
        let restored = LockedBox<RTCMediaStream?>(nil)
        let pcm = h.pcm
        pcm.onAnswerInitialOffer = { [weak pcm] pcType in
            guard pcType == .subscribe, let pcm else {
                return
            }
            let stream = pcm.makeDeliveredStream(streamId: "call-1", trackId: "track-1-recovered")
            restored.value = stream
            DispatchQueue.main.async { [weak pcm] in
                pcm?.onStreamAvailable?(stream, [.audio], nil)
            }
        }

        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }
        let timelineAfterRecovery = h.events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }

        // A repeated subscribe offer is answered normally
        let answersBefore = h.sig.answerSdpCalls.count
        h.sig.triggerEvent("sdpOffer", data: Data("{\"sdpOffer\":\"v=0...\",\"peerType\":\"subscribe\",\"sdpRevision\":2}".utf8))
        await waitFor("offer answered") { h.sig.answerSdpCalls.count == answersBefore + 1 }
        XCTAssertEqual(h.sig.answerSdpCalls.last?.peerType, "subscribe")

        // The same stream delivered again
        let duplicate = try XCTUnwrap(restored.value)
        h.pcm.onStreamAvailable?(duplicate, [.audio], nil)

        XCTAssertEqual(h.events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }, timelineAfterRecovery)
        XCTAssertEqual(h.events.available.count, 1)
        XCTAssertEqual(h.events.unavailable.count, 0)
        XCTAssertEqual(h.events.recovered.count, 1)
    }

    func test_R28_republishFailureIsReportedAsNotTerminalAndTheSessionStaysUp() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        try await h.publish()
        let original = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.sig.shouldThrowOnOfferSdp = BandwidthRTCError.sdpNegotiationFailed("rejected")

        h.loseConnection()
        await waitFor("error reported and session back") { h.events.errors.count == 1 && h.state == .connected }

        let error = try XCTUnwrap(h.events.errors.first)
        guard case .publishFailed = error else {
            XCTFail("Expected publishFailed, got \(error)")
            return
        }
        XCTAssertFalse(error.terminal)
        XCTAssertEqual(error.code, .republishFailed)
        XCTAssertTrue(h.sut.isConnected)
        // Not a failed attempt: no second recovery connect
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.events.recovered.map { $0.stream }, [original])
        XCTAssertEqual(h.events.unavailable, [])
    }

    func test_R29_streamWithNoKnownMidIsNotPresentedAndEnds() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: nil)
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])

        h.loseConnection()
        await waitFor("recovery outcome reported") {
            h.state == .connected && h.events.recovered.count == 1 && h.events.unavailable.count == 1
        }

        XCTAssertEqual(h.sig.recoverSessionCalls.first?.subscribeStreams, [subscribe("call-1", "0")])
        XCTAssertEqual(h.events.unavailable, ["call-2"])
        XCTAssertEqual(h.events.recovered.map { $0.streamId }, ["call-1"])
    }

    // MARK: - New call streams while the session is not established

    /// A call stream that arrives while the published streams are offered again after a
    /// recovery is announced with onStreamAvailable, once.
    func testCallStreamArrivingDuringTheRepublishAfterARecoveryIsAnnouncedOnce() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let pcm = h.pcm
        let record = h.sig.onCall
        let delivered = LockedBox(false)
        h.sig.onCall = { call in
            record?(call)
            guard call == "offerSdp(publish)", !delivered.value else {
                return
            }
            delivered.value = true
            pcm.onStreamAvailable?(pcm.makeDeliveredStream(streamId: "call-2", trackId: "track-2"), [.audio], nil)
        }

        h.loseConnection()
        await waitFor("call-2 announced") { h.events.available.contains { $0.streamId == "call-2" } }
        await waitFor("session back") { h.state == .connected }
        // The state is connected before the recovery's completion reports the recovered call:
        // wait for that report too before asserting it
        await waitFor("call-1 recovered") { h.events.recovered.count == 1 }

        XCTAssertTrue(delivered.value, "call-2 arrived during the republish")
        XCTAssertEqual(h.events.available.map { $0.streamId }, ["call-1", "call-2"])
        XCTAssertEqual(h.events.recovered.map { $0.streamId }, ["call-1"])
        XCTAssertEqual(h.events.unavailable, [])
    }

    // MARK: - Losses and disconnects as the session comes back

    /// disconnect() while the published streams are offered again after a recovery tears the
    /// session down at once; the recovery then reports nothing for a session the application left.
    /// The recovery has not completed during the republish, so the client reads not connected
    /// (R-117 (d)).
    func test_R77_disconnectWhileThePublishedStreamsAreOfferedAgainReportsNothing() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let reached = LockedBox(false)
        let release = LockedBox(false)
        h.sig.offerSdpScript = {
            reached.value = true
            while !release.value {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        h.loseConnection()
        await waitFor("republish in flight") { reached.value }
        XCTAssertEqual(h.state, .republishing)
        XCTAssertFalse(h.sut.isConnected, "not connected until the recovery completes")
        await h.sut.disconnect()

        let noReport = expectation(description: "no stream callback after disconnect()")
        noReport.isInverted = true
        h.sut.onStreamRecovered = { _ in
            noReport.fulfill()
        }
        h.sut.onStreamUnavailable = { _ in
            noReport.fulfill()
        }
        h.sut.onStreamAvailable = { _ in
            noReport.fulfill()
        }
        release.value = true
        await fulfillment(of: [noReport], timeout: 1)

        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.errors, [], "no publish error for the abandoned offer")
        XCTAssertEqual(h.state, .idle)
    }

    /// A loss that arrives after the attempt's last check, but before the session is marked back,
    /// is not lost, and it is a failed attempt of the same recovery: nothing is reported for it,
    /// the application's streams stay as they are, and the next attempt follows the pause and
    /// presents the same streams. Its completion reports the one batch of the recovery, against
    /// the streams held at the original loss, then onReconnected.
    func test_R49_R124_lossAsTheSessionComesBackIsAFailedAttemptThatReportsNothing() async throws {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        try await h.connect()
        let original = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.startCall(streamId: "call-3", trackId: "track-3", mid: "1")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let record = h.pcm.onPeerEvent
        let lostOnce = LockedBox(false)
        h.pcm.onPeerEvent = { event in
            record?(event)
            // The attempt has passed its loss check and is closing the previous pair
            guard event == "closeRetiredPeerConnections", !lostOnce.value else {
                return
            }
            lostOnce.value = true
            h.loseConnection()
        }
        let pause = RecoveryHarness.defaultAttemptInterval

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("attempt 1 failed by the loss, pausing") { lostOnce.value && h.hasSleeperDue(within: pause) }
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting"], "nothing reported for the failed attempt")
        XCTAssertEqual(h.state, .recovering)
        XCTAssertFalse(h.sut.isConnected)
        XCTAssertEqual(h.sut.callStreams.heldStreamIds(), ["call-1", "call-3"], "the streams stay as they are")

        let back = await h.advanceUntil(step: pause) { h.state == .connected && h.reconnectedCount == 1 }
        XCTAssertTrue(back)

        XCTAssertEqual(h.connectAttempts, [nil, 1, 2])
        XCTAssertEqual(h.events.connects.map { $0.at }, [0, 0, pause], "the next attempt after the pause")
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [1, 2])
        XCTAssertEqual(h.sig.recoverSessionCalls.last?.subscribeStreams, [subscribe("call-1", "0"), subscribe("call-3", "1")], "the same streams presented again")
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-3", "SR:call-1", "reconnected"])
        XCTAssertEqual(h.events.recovered.first?.stream, original)
        XCTAssertEqual(h.events.recovered.first?.trackIds, ["track-1": "track-1-recovered"], "against the track held at the original loss")
        XCTAssertEqual(h.events.errors, [])
    }

    // MARK: - Silence after disconnect()

    /// disconnect() during a recovery that then succeeds: the leave is sent and nothing is
    /// reported for the session, no stream event of any kind and no error.
    func test_R76_disconnectDuringARecoveryThatSucceedsReportsNoStreamEvent() async throws {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        // call-1 comes back, call-2 does not, and the gateway also presents a new call-9
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-9", trackId: "track-9", mid: "2"),
        ])
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }

        await h.sut.disconnect()
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session closed") { h.state == .idle && h.sig.disconnectCalledCount == 1 }

        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.available.map { $0.streamId }, ["call-1", "call-2"], "only the deliveries before the loss")
        XCTAssertEqual(h.events.errors, [])
        XCTAssertEqual(h.sut.callStreams.heldStreamIds(), [])
    }

    /// disconnect() made from inside one of a recovery's own callbacks: the remaining callbacks
    /// of that recovery are not delivered.
    func test_R78_disconnectFromInsideARecoveryCallbackStopsTheRemainingCallbacks() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        h.startCall(streamId: "call-3", trackId: "track-3", mid: "2")
        // call-3 comes back; call-1 and call-2 ended during the outage
        h.gatewayRestores([RestoredStream(streamId: "call-3", trackId: "track-3-recovered", mid: "2")])
        let sut = h.sut
        let events = h.events
        sut.onStreamUnavailable = { streamId in
            events.streamUnavailable(streamId)
            disconnectAndWait(sut)
        }

        h.loseConnection()
        await waitFor("session closed") { h.state == .idle && h.events.unavailable.count == 1 }

        XCTAssertEqual(h.events.unavailable, ["call-1"], "nothing after the callback that called disconnect()")
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.errors, [])
    }

    /// The same from inside onStreamRecovered: the other stream's onStreamRecovered and the
    /// onStreamAvailable of the stream the gateway newly presented are not delivered.
    func test_R78_disconnectFromInsideStreamRecoveredStopsTheRemainingCallbacks() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        // Both come back, and the gateway also presents a stream the SDK did not hold
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-2", trackId: "track-2-recovered", mid: "1"),
            RestoredStream(streamId: "call-9", trackId: "track-9", mid: "2"),
        ])
        let sut = h.sut
        let events = h.events
        sut.onStreamRecovered = { event in
            events.streamRecovered(event)
            disconnectAndWait(sut)
        }

        h.loseConnection()
        // disconnect() marks the session idle at once and sends the leave as its cleanup runs
        await waitFor("session closed and the leave sent") {
            h.state == .idle && h.events.recovered.count == 1 && h.sig.disconnectCalledCount >= 1
        }

        XCTAssertEqual(h.events.recovered.map { $0.streamId }, ["call-1"], "nothing after the callback that called disconnect()")
        XCTAssertEqual(h.events.available.map { $0.streamId }, ["call-1", "call-2"], "the new stream is not announced")
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.errors, [])
        // The session was back, so the leave is sent
        XCTAssertLessThan(h.events.firstIndex(of: "SR:call-1") ?? Int.max, h.events.lastIndex(of: "sig:disconnect") ?? -1)
    }

    /// disconnect() made from inside the terminal end's own onStreamUnavailable: the remaining
    /// streams are released quietly and no terminal error is reported.
    func test_R79_disconnectFromInsideTheTerminalEndStopsTheRemainingCallbacksAndTheError() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        let sut = h.sut
        let events = h.events
        sut.onStreamUnavailable = { streamId in
            events.streamUnavailable(streamId)
            disconnectAndWait(sut)
        }

        h.loseConnection(closeCode: 4401)
        await waitFor("first stream reported") { h.events.unavailable.count == 1 }
        await waitFor("session closed") { h.state == .idle }
        // Give a wrongly delivered terminal error the chance to arrive
        let noError = expectation(description: "no terminal error")
        noError.isInverted = true
        sut.onDisconnected = { _ in
            noError.fulfill()
        }
        await fulfillment(of: [noError], timeout: 0.5)

        XCTAssertEqual(h.events.unavailable.count, 1)
        XCTAssertEqual(h.events.errors, [])
        XCTAssertEqual(h.connectAttempts, [nil], "no connect of any kind")
    }

    /// disconnect() while an attempt waits for its recoverSession reply, and the gateway then
    /// refuses that attempt and every later one: the attempts go on quietly to the end of the
    /// window, then nothing. No leave (no attempt was admitted), no streamUnavailable for the
    /// held stream, no error.
    func test_R67_disconnectThenEveryAttemptRefusedReleasesTheStreamsQuietly() async throws {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        let window = RecoveryHarness.defaultRecoveryWindow
        let pause = RecoveryHarness.defaultAttemptInterval
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        let beforeDisconnect = h.events.timeline.count

        await h.sut.disconnect()
        h.sig.holdRecoverSession = false
        h.gatewayCannotRecover()
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.cannotRecoverResult()))
        let reachedTheEnd = await h.advanceUntil(step: pause) { h.clock.elapsed >= window }
        XCTAssertTrue(reachedTheEnd, "the attempts go on after disconnect()")
        await waitFor("held stream released") { h.sut.callStreams.heldStreamIds().isEmpty }

        let times = RecoveryHarness.attemptTimes(window: window, pause: pause)
        XCTAssertEqual(h.recoveryConnects.map { $0.at }, times)
        XCTAssertEqual(h.sig.recoverSessionCalls.count, times.count)
        XCTAssertEqual(h.connectsWithoutRecoverAfterTheFirst, 0)
        XCTAssertEqual(h.leavesSent, 0)
        let late = await eventually(timeout: 0.3) { !h.appCallbacks(since: beforeDisconnect).isEmpty }
        XCTAssertFalse(late, "no callback after disconnect(): \(h.appCallbacks(since: beforeDisconnect))")
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.errors, [])
    }

    /// A gateway `ready` notification that arrives after disconnect() does not reach the app.
    func test_R98_readyNotificationAfterDisconnectIsNotReported() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let readyBefore = h.events.readyCount
        await h.sut.disconnect()

        h.sig.triggerEvent("ready", data: Data("{\"endpointId\":\"e1\",\"deviceId\":\"d1\"}".utf8))

        XCTAssertEqual(h.events.readyCount, readyBefore)
    }

    /// disconnect() and then connect() from inside the terminal end's onStreamUnavailable, each
    /// waited for by the handler: connect() does not wait on the teardown that is calling the
    /// handler (it has already finished), and the old session reports nothing more.
    func test_R79_disconnectThenConnectFromInsideTheTerminalEndDoesNotDeadlock() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        let sut = h.sut
        let sig = h.sig
        let pcm = h.pcm
        let authParams = h.authParams
        let events = h.events
        let connectReturned = LockedBox<Bool?>(nil)
        sut.onStreamUnavailable = { streamId in
            events.streamUnavailable(streamId)
            guard connectReturned.value == nil else {
                return
            }
            disconnectAndWait(sut)
            // The torn-down client would build a real signaling client; the test gives it the mocks
            sut.signaling = sig
            sut.peerConnectionManager = pcm
            let done = DispatchSemaphore(value: 0)
            Task {
                try? await sut.connect(authParams: authParams)
                done.signal()
            }
            connectReturned.value = done.wait(timeout: .now() + 5) == .success
        }

        h.loseConnection(closeCode: 4401)
        await waitFor("handler finished") { connectReturned.value != nil }

        XCTAssertEqual(connectReturned.value, true, "connect() from the handler must not wait on the teardown calling it")
        await waitFor("new session up") { h.state == .connected }
        XCTAssertEqual(h.events.unavailable.count, 1, "nothing more from the old session")
        XCTAssertEqual(h.events.errors, [], "no terminal error for the session the app left")
    }
}

/// Calls disconnect() from a synchronous application callback and returns once it has finished,
/// the way an application that must not carry on until it has left would.
func disconnectAndWait(_ sut: BandwidthRTCClient) {
    let done = DispatchSemaphore(value: 0)
    Task {
        await sut.disconnect()
        done.signal()
    }
    done.wait()
}
