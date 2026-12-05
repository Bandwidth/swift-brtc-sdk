import XCTest
import WebRTC
@testable import BandwidthRTC

/// Application actions issued during a recovery (catalogue section 5). Nothing is queued: a
/// hang-up, accept, decline, outbound request or publish made during a recovery fails at once with
/// `.notConnected` and is never sent, also not after the recovery; DTMF is dropped at once. The
/// application calls again once the session is back. unpublish() and disconnect() act at once
/// locally; connect() waits for the recovery's outcome. Every point of a recovery: R-117
/// (RecoveryNothingQueuedTests).
final class RecoveryAppActionTests: XCTestCase {

    // MARK: - Helpers

    /// In a call (one remote stream, one published stream), connection lost, and the first
    /// `recoverSession` held so the test can act while the recovery is running.
    private func recoveringInACall() async throws -> (RecoveryHarness, RtcStream) {
        let h = RecoveryHarness()
        h.sig.holdRecoverSession = true
        try await h.connect()
        let published = try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        return (h, published)
    }

    private func releaseRecovered(_ h: RecoveryHarness) {
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
    }

    private func releaseCannotRecover(_ h: RecoveryHarness) {
        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.cannotRecoverResult()))
    }

    /// From here on the gateway refuses every attempt: the held `recoverSession` is answered
    /// "cannot recover", and so is every later one, until the window ends.
    private func refuseForTheRestOfTheWindow(_ h: RecoveryHarness) {
        h.sig.holdRecoverSession = false
        h.gatewayCannotRecover()
        releaseCannotRecover(h)
    }

    /// `entry` comes after the recovered peers were rebuilt (the previous pair was closed).
    /// Only entries at or after `from` count, so an identical call made before the loss (the
    /// first publish, for instance) is not mistaken for a later one.
    private func assertAfterRebuild(_ h: RecoveryHarness, _ entry: String, from: Int = 0, file: StaticString = #filePath, line: UInt = #line) {
        let rebuilt = h.events.lastIndex(of: "pc:closeRetiredPeerConnections") ?? Int.max
        let timeline = h.events.timeline
        let index = timeline.indices.first { $0 >= from && timeline[$0] == entry } ?? -1
        XCTAssertLessThan(rebuilt, index, "\(entry) must follow the rebuild", file: file, line: line)
    }

    private func assertRejectedNotConnected<T>(_ task: Task<T, Error>, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await task.value
            XCTFail("Expected the action to be rejected", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected, file: file, line: line)
        }
    }

    // MARK: - Session back by recovery

    /// A hang-up during the recovery fails at once and is never sent, also not after the
    /// recovery. The call is untouched: it is recovered, and a hang-up made after
    /// `onStreamRecovered` goes out as usual.
    func test_R60_hangupDuringRecoveryFailsAtOnceAndIsNeverSent() async throws {
        let (h, _) = try await recoveringInACall()
        h.sig.hangupResult = HangupResult(result: "bye")
        let sut = h.sut

        await h.assertFailsAtOnce("hangupConnection") {
            _ = try await sut.hangupConnection(endpoint: "+15551230000", type: .phoneNumber)
        }

        releaseRecovered(h)
        await waitFor("call recovered") { h.state == .connected && h.events.recovered.count == 1 }
        let afterRecovery = await eventually(timeout: 0.3) { !h.sig.hangupCalls.isEmpty }
        XCTAssertFalse(afterRecovery, "the hang-up made during the recovery is never sent")
        XCTAssertEqual(h.events.unavailable, [], "the call is still up")

        let eventsBefore = h.events.timeline.count
        let result = try await h.sut.hangupConnection(endpoint: "+15551230000", type: .phoneNumber)
        XCTAssertEqual(result.result, "bye")
        XCTAssertEqual(h.sig.hangupCalls.count, 1)
        assertAfterRebuild(h, "sig:hangupConnection", from: eventsBefore)
    }

    /// A publish during the recovery fails at once: no local capture is started, and nothing is
    /// published for it after the recovery. The recovery republishes only the stream published
    /// before the loss.
    func test_R61_publishDuringRecoveryFailsAtOnceAndStartsNoCapture() async throws {
        let (h, existing) = try await recoveringInACall()
        let offersBefore = h.sig.offerSdpCallCount
        let tracksBefore = h.pcm.addLocalTracksCallCount
        let sut = h.sut

        await h.assertFailsAtOnce("publish") {
            _ = try await sut.publish(audio: true)
        }
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, tracksBefore, "no local capture started")

        releaseRecovered(h)
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }
        _ = await eventually(timeout: 0.3) { h.pcm.addLocalTracksCallCount > tracksBefore }

        XCTAssertEqual(h.pcm.addLocalTracksCallCount, tracksBefore, "nothing published for it after the recovery")
        XCTAssertEqual(h.sig.offerSdpCallCount, offersBefore + 1, "only the republish of the existing stream")
        XCTAssertEqual(h.pcm.publishedStreamIds(), [existing.streamId])
        XCTAssertEqual(h.sig.recoverSessionCalls.first?.publishStreamIds, [existing.streamId])
    }

    func test_R62_unpublishDuringRecoveryReleasesMediaAtOnce() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let published = try await h.publish()
        let offersBefore = h.sig.offerSdpCallCount
        h.connectPolicy.set { attempt in
            return attempt == 1 ? refusedConnect : nil
        }
        h.loseConnection()
        // Attempt 1 failed; the recovery is in its pause
        await h.clock.waitForSleepers(1)
        XCTAssertEqual(h.sig.recoverSessionCalls.count, 0)

        // Returns without waiting for the session
        try await h.sut.unpublish(stream: published)
        XCTAssertEqual(h.pcm.removeLocalTracksStreamIdArg, published.streamId)
        XCTAssertEqual(h.pcm.publishedStreamIds(), [])
        XCTAssertEqual(h.state, .recovering)

        let back = await h.advanceUntil { h.state == .connected }
        XCTAssertTrue(back)
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [2])
        XCTAssertEqual(h.sig.recoverSessionCalls.first?.publishStreamIds, [], "later attempts omit it")
        XCTAssertEqual(h.sig.offerSdpCallCount, offersBefore, "nothing left to republish")
    }

    /// DTMF during the recovery is dropped at once and logged: no tone is played, now or after
    /// the recovery.
    func test_R63_dtmfDuringRecoveryIsDroppedAtOnceAndNeverPlayed() async throws {
        let (h, _) = try await recoveringInACall()
        let log = RecoveryLogCapture()

        h.sut.sendDtmf("5")

        XCTAssertTrue(log.all.contains { $0.contains("DTMF dropped") }, "dropped at once and logged")
        XCTAssertEqual(h.pcm.sendDtmfCallCount, 0)

        releaseRecovered(h)
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }
        let played = await eventually(timeout: 0.3) { h.pcm.sendDtmfCallCount > 0 }
        XCTAssertFalse(played, "no tone after the recovery either")
        XCTAssertEqual(h.events.errors, [])
    }

    // MARK: - disconnect() during a recovery

    /// Runs disconnect() and fails the test if it does not return while the recovery is still
    /// running (the recovery here cannot finish until the test lets it).
    private func disconnectReturnsAtOnce(_ h: RecoveryHarness, file: StaticString = #filePath, line: UInt = #line) async {
        let returned = LockedBox(false)
        Task {
            await h.sut.disconnect()
            returned.value = true
        }
        await waitFor("disconnect() returned", file: file, line: line) { returned.value }
    }

    /// disconnect() during a recovery returns at once: local media stops and the client reads
    /// disconnected. The attempt in flight goes on only to deliver the leave: once its
    /// recoverSession is answered recovered, the leave is sent on that socket and the socket
    /// closed, with no rebuild of the peers.
    func test_R66_disconnectDuringRecoveryReturnsAtOnceAndLeavesOnceRecoverSessionIsAnswered() async throws {
        let (h, published) = try await recoveringInACall()
        let beforeDisconnect = h.events.timeline.count
        let answersBefore = h.sig.answerSdpCalls.count
        let offersBefore = h.sig.offerSdpCallCount
        let replacementsBefore = h.pcm.beginPeerReplacementCallCount

        await disconnectReturnsAtOnce(h)

        // At once: disconnected, local media stopped
        XCTAssertFalse(h.sut.isConnected)
        XCTAssertEqual(h.pcm.removeLocalTracksStreamIdArg, published.streamId)
        XCTAssertEqual(h.leavesSent, 0, "no leave before recoverSession is answered")

        releaseRecovered(h)
        await waitFor("leave sent") { h.leavesSent == 1 }

        // The leave on that socket, right after its recoverSession; no rebuild
        XCTAssertEqual(h.signalingCalls(afterFirst: "sig:recoverSession(1)").first, "sig:disconnect")
        XCTAssertEqual(h.sig.answerSdpCalls.count, answersBefore, "no answerSdp")
        XCTAssertEqual(h.sig.offerSdpCallCount, offersBefore, "no offerSdp")
        XCTAssertEqual(h.pcm.beginPeerReplacementCallCount, replacementsBefore, "no new peers")
        XCTAssertEqual(h.connectAttempts, [nil, 1], "no further connect")
        // No callback of any kind after disconnect()
        let late = await eventually(timeout: 0.3) { !h.appCallbacks(since: beforeDisconnect).isEmpty }
        XCTAssertFalse(late, "no callback after disconnect(): \(h.appCallbacks(since: beforeDisconnect))")
        XCTAssertFalse(h.sut.isConnected)
    }

    /// disconnect() during a recovery releases the audio device before it returns, while the
    /// recovery still runs: the background attempts that owe the leave need only signaling. The
    /// teardown after the leave copes with the device already gone.
    func test_R129_disconnectDuringRecoveryReleasesTheAudioDeviceAtOnce() async throws {
        // A real device: the client keeps only a MixingAudioDevice, so with the mock there would
        // be nothing to release
        let device = MixingAudioDevice()
        let h = RecoveryHarness(audioDevice: device)
        h.sig.holdRecoverSession = true
        try await h.connect()
        try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        XCTAssertTrue(h.sut.mixingDevice === device)
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }

        await h.sut.disconnect()

        XCTAssertNil(h.sut.mixingDevice, "the audio device is released when disconnect() returns")
        XCTAssertEqual(h.state, .recovering, "the recovery still runs, to deliver the leave")

        releaseRecovered(h)
        await waitFor("leave sent") { h.leavesSent == 1 }
        await waitFor("session over") { h.state == .idle }
        XCTAssertNil(h.sut.mixingDevice)
        XCTAssertFalse(h.sut.isConnected)
    }

    /// disconnect() during a recovery that never succeeds: the attempts go on quietly, a pause
    /// apart, only to deliver the leave, until the window (still counted from the loss) ends;
    /// then nothing: no leave, no connect, no callback, not even when the window ends. The held
    /// stream is released quietly.
    func test_R67_R115b_disconnectDuringARecoveryThatNeverSucceedsGoesOnQuietlyUntilTheWindowEnds() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let published = try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        let window = RecoveryHarness.defaultRecoveryWindow
        let pause = RecoveryHarness.defaultAttemptInterval
        h.connectPolicy.set { attempt in
            return attempt == nil ? nil : refusedConnect
        }
        h.loseConnection()
        // A few attempts before the application leaves: the window does not restart
        let someFailed = await h.advanceUntil(step: pause) { h.recoveryConnects.count == 3 && h.hasSleeperDue(within: pause) }
        XCTAssertTrue(someFailed)
        let beforeDisconnect = h.events.timeline.count

        await disconnectReturnsAtOnce(h)
        XCTAssertFalse(h.sut.isConnected)
        XCTAssertEqual(h.pcm.removeLocalTracksStreamIdArg, published.streamId)

        let reachedTheEnd = await h.advanceUntil(step: pause) { h.clock.elapsed >= window }
        XCTAssertTrue(reachedTheEnd, "the attempts go on after disconnect()")
        await waitFor("held stream released") { h.sut.callStreams.heldStreamIds().isEmpty }

        XCTAssertEqual(h.recoveryConnects.map { $0.at }, RecoveryHarness.attemptTimes(window: window, pause: pause), "a pause apart, none at or after the end of the window")
        XCTAssertEqual(h.connectsWithoutRecoverAfterTheFirst, 0)
        XCTAssertEqual(h.leavesSent, 0, "no leave: no attempt was answered")
        // Then nothing, however long we wait
        let connects = h.connectAttempts.count
        h.clock.advance(by: 1000)
        let more = await eventually(timeout: 0.3) { h.connectAttempts.count > connects }
        XCTAssertFalse(more, "no connect after the window")
        XCTAssertEqual(h.appCallbacks(since: beforeDisconnect), [], "no callback, not even when the window ends")
        XCTAssertEqual(h.leavesSent, 0)
    }

    func test_R67_signalingClientSendsNoLeaveOnAnAbandonedSocket() async throws {
        let ws = MockWebSocket()
        let sut = SignalingClient(webSocketFactory: { _ in (ws, nil) }, uniqueId: "r67")
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "r67-token"), options: nil, recoverAttempt: 1)

        await sut.abandon()
        await sut.disconnect()

        XCTAssertFalse(ws.sentStrings().contains { $0.contains("\"leave\"") })
    }

    // MARK: - No session at all

    func test_R70_deviceRpcBeforeConnectRejectsNotConnected() async {
        let h = RecoveryHarness()

        await XCTAssertThrowsErrorAsync(try await h.sut.requestOutboundConnection(id: "x", type: .phoneNumber)) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
        await XCTAssertThrowsErrorAsync(try await h.sut.hangupConnection(endpoint: "x", type: .phoneNumber)) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
        await XCTAssertThrowsErrorAsync(try await h.sut.acceptStream()) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
        await XCTAssertThrowsErrorAsync(try await h.sut.declineStream()) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
        XCTAssertEqual(h.connectAttempts, [])
    }

    func test_R70_deviceRpcAfterTheSessionEndedRejectsNotConnected() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.loseConnection(closeCode: 4401)
        await waitFor("session ended") { h.events.errors.count == 1 && h.state == .idle }

        await XCTAssertThrowsErrorAsync(try await h.sut.requestOutboundConnection(id: "x", type: .phoneNumber)) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
        await XCTAssertThrowsErrorAsync(try await h.sut.publish(audio: true)) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
        XCTAssertEqual(h.sig.requestOutboundCalls.count, 0)
    }

    // MARK: - connect() during a recovery

    /// Starts the application's connect() during the recovery and returns once it is waiting for
    /// the recovery's outcome: it logs so just before it waits. Create `log` before calling.
    private func connectDuringTheRecovery(_ h: RecoveryHarness, log: RecoveryLogCapture) async -> Task<Void, Error> {
        let connect = Task {
            try await h.connect()
        }
        await waitFor("connect() waiting for the recovery") {
            log.all.contains("connect() called during recovery - waiting for its outcome")
        }
        return connect
    }

    /// connect() during a recovery the application has not left (after disconnect(): R-114).
    func test_R71_connectDuringRecoveryStartsNothingAndReturnsWhenTheSessionIsBack() async throws {
        let (h, _) = try await recoveringInACall()
        let log = RecoveryLogCapture()
        let connect = await connectDuringTheRecovery(h, log: log)

        releaseRecovered(h)
        try await connect.value

        XCTAssertEqual(h.connectAttempts, [nil, 1], "no extra connect")
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [1])
        // connect() is released before the recovery's callbacks run
        await waitFor("stream recovered") { h.events.recovered.count == 1 }
        XCTAssertEqual(h.events.recovered.count, 1)
        XCTAssertEqual(h.events.available.count, 1)
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 1)
        XCTAssertTrue(h.sut.isConnected)
    }

    func test_R71_connectDuringRecoveryThrowsWhenTheSessionEnds() async throws {
        let (h, _) = try await recoveringInACall()
        let window = RecoveryHarness.defaultRecoveryWindow
        let pause = RecoveryHarness.defaultAttemptInterval
        let log = RecoveryLogCapture()
        let connect = await connectDuringTheRecovery(h, log: log)

        refuseForTheRestOfTheWindow(h)

        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended)
        // Rejected with the terminal error, the one onDisconnected gets
        do {
            _ = try await connect.value
            XCTFail("connect() returned for a session that ended")
        } catch {
            XCTAssertEqual((error as? BandwidthRTCError)?.terminal, true, "the terminal error, not \(error)")
            XCTAssertEqual(error as? BandwidthRTCError, h.events.errors.first)
        }
        // Only the recovery's own attempts: connect() added no connect and did not restart the
        // window or the attempt count
        XCTAssertEqual(h.recoveryConnects.map { $0.at }, RecoveryHarness.attemptTimes(window: window, pause: pause))
        XCTAssertEqual(h.connectsWithoutRecoverAfterTheFirst, 0)
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 1)
    }

    // MARK: - The end of the session

    /// When the session ends for good during a recovery, an action made from
    /// `onStreamUnavailable` fails at once instead of waiting for a session that will not come
    /// back. An action made during the recovery itself fails at once too (R-117).
    func testActionFromStreamUnavailableWhenTheSessionEndsFailsAtOnce() async throws {
        let (h, _) = try await recoveringInACall()
        let fromHandler = LockedBox<Task<RtcStream, Error>?>(nil)
        let sut = h.sut
        h.sut.onStreamUnavailable = { _ in
            fromHandler.value = Task {
                try await sut.publish(audio: true)
            }
        }
        h.loseConnection(closeCode: 4401)
        h.sig.releaseRecoverSession(with: .failure(BandwidthRTCError.webSocketDisconnected))
        await waitFor("terminal error") { h.events.errors.count == 1 }

        let handlerTask = try XCTUnwrap(fromHandler.value)
        await assertRejectedNotConnected(handlerTask)
        XCTAssertEqual(h.events.errors, [.nonRetryableClose(4401)])
    }
}
