import XCTest
import WebRTC
@testable import BandwidthRTC

/// The attempt loop: pacing, the window, a refused recovery and the end of the window (catalogue
/// section 4). Every attempt connects with the instance's own device id and the next `recover`
/// number; there is no other kind of connect after a loss. When the window W ends with no
/// recovery the session ends: `onStreamUnavailable` per held stream, then one terminal error.
/// W and the pause P come from the options' defaults; the manual clock drives both.
final class RecoveryAttemptLoopTests: XCTestCase {

    // MARK: - Helpers

    private var window: TimeInterval {
        return RecoveryHarness.defaultRecoveryWindow
    }

    private var pause: TimeInterval {
        return RecoveryHarness.defaultAttemptInterval
    }

    /// In a call (one remote stream, one published stream), with the gateway bringing the call
    /// stream back on any successful recovery.
    private func inACall() async throws -> (RecoveryHarness, RtcStream) {
        let h = RecoveryHarness()
        try await h.connect()
        try await h.publish()
        let original = try XCTUnwrap(h.startCall(streamId: "call-1", trackId: "track-1", mid: "0"))
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        return (h, original)
    }

    /// Recovery connects: every connect after the first.
    private func recoveryConnects(_ h: RecoveryHarness) -> [ConnectRecord] {
        return h.recoveryConnects
    }

    /// Attempt numbers 1 to `count`, as the harness records them.
    private func attempts(_ count: Int) -> [Int?] {
        return Array(1...count).map { Optional($0) }
    }

    // MARK: - Pacing

    func test_R40_firstAttemptStartsAtOnce() async throws {
        let (h, original) = try await inACall()

        h.loseConnection()
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }

        XCTAssertEqual(recoveryConnects(h), [ConnectRecord(attempt: 1, at: 0)])
        XCTAssertEqual(h.clock.elapsed, 0, "no pause before the first attempt")
        XCTAssertEqual(h.events.recovered.first?.stream, original)
        XCTAssertEqual(h.events.available.count, 1)
        XCTAssertEqual(h.events.unavailable, [])
    }

    func test_R41_failedAttemptsAreRetriedOneAtATimeAfterThePause() async throws {
        let (h, original) = try await inACall()
        let idBefore = h.sut.uniqueId
        h.connectPolicy.set { attempt in
            if let attempt, attempt < 3 {
                return refusedConnect
            }
            return nil
        }

        h.loseConnection()
        let recovered = await h.advanceUntil(step: pause) { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertTrue(recovered)

        XCTAssertEqual(recoveryConnects(h), [
            ConnectRecord(attempt: 1, at: 0),
            ConnectRecord(attempt: 2, at: pause),
            ConnectRecord(attempt: 3, at: 2 * pause),
        ])
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [3])
        XCTAssertEqual(h.events.recovered.count, 1, "one streamRecovered, not one per attempt")
        XCTAssertEqual(h.events.recovered.first?.stream, original)
        XCTAssertEqual(h.events.available.count, 1)
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.connectsWithoutRecoverAfterTheFirst, 0)
        XCTAssertEqual(h.sut.uniqueId, idBefore, "every attempt uses the same device id")
    }

    // MARK: - A refused recoverSession is a failed attempt

    /// The gateway refuses `recoverSession` on attempt 1 with `refusal`; attempt 2 recovers. The
    /// refusal is a failed attempt of the same recovery: nothing is reported for it, the next
    /// attempt follows the pause with the same device id and the next `recover` number, and
    /// neither setMediaPreferences nor a connect without `recover` is ever made.
    private func assertRefusalIsAFailedAttempt(
        file: StaticString = #filePath,
        line: UInt = #line,
        refusal: @escaping @Sendable () throws -> RecoverSessionResult
    ) async throws {
        let (h, original) = try await inACall()
        let idBefore = h.sut.uniqueId
        let readyBefore = h.events.readyCount
        h.sig.recoverSessionScript = { params in
            if params.attempt == 1 {
                return try refusal()
            }
            return RecoveryHarness.recoveredResult()
        }

        h.loseConnection()
        let settled = await h.advanceUntil(step: pause) {
            (h.state == .connected && h.events.recovered.count == 1) || h.connectsWithoutRecoverAfterTheFirst > 0
        }
        XCTAssertTrue(settled, file: file, line: line)

        XCTAssertEqual(h.connectAttempts, [nil, 1, 2], "the refusal is followed by attempt 2, never by a connect without recover", file: file, line: line)
        XCTAssertEqual(recoveryConnects(h), [ConnectRecord(attempt: 1, at: 0), ConnectRecord(attempt: 2, at: pause)], "attempt 2 after the pause", file: file, line: line)
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [1, 2], file: file, line: line)
        XCTAssertEqual(h.sig.recoverSessionCalls.last?.subscribeStreams, [RecoverSessionSubscribeStream(streamId: "call-1", mid: "0")], "attempt 2 still presents the held stream", file: file, line: line)
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 1, "setMediaPreferences only on the application's connect", file: file, line: line)
        XCTAssertEqual(h.sut.uniqueId, idBefore, "the same device id", file: file, line: line)
        // Nothing reported for the refused attempt; then the recovery as R-22
        XCTAssertEqual(h.events.unavailable, [], file: file, line: line)
        XCTAssertEqual(h.events.errors, [], file: file, line: line)
        XCTAssertEqual(h.events.recovered.map { $0.stream }, [original], file: file, line: line)
        XCTAssertTrue(h.events.recovered.first?.stream.mediaStream === original.mediaStream, file: file, line: line)
        XCTAssertEqual(h.events.available.count, 1, file: file, line: line)
        XCTAssertEqual(h.events.readyCount, readyBefore, "no ready for a recovered session", file: file, line: line)
        XCTAssertTrue(h.sut.isConnected, file: file, line: line)
    }

    /// The gateway refuses every `recoverSession` with `refusal`: an attempt every pause, the same
    /// device id throughout, until the window ends; then the session ends.
    private func assertRefusedForTheWholeWindowEndsTheSession(
        file: StaticString = #filePath,
        line: UInt = #line,
        refusal: @escaping @Sendable () throws -> RecoverSessionResult
    ) async throws {
        let (h, _) = try await inACall()
        let idBefore = h.sut.uniqueId
        h.sig.recoverSessionScript = { _ in
            return try refusal()
        }

        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended, "the session ends when the window ends", file: file, line: line)
        await waitFor("session ended", file: file, line: line) { h.state == .idle }

        let times = RecoveryHarness.attemptTimes(window: window, pause: pause)
        XCTAssertEqual(recoveryConnects(h).map { $0.at }, times, "an attempt every pause, none at or after the end of the window", file: file, line: line)
        XCTAssertEqual(recoveryConnects(h).map { $0.attempt }, attempts(times.count), file: file, line: line)
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, Array(1...times.count), file: file, line: line)
        h.assertEndedForGood(heldStreams: ["call-1"], file: file, line: line)
        // The last attempt may still be answered at the end of the window; never earlier
        XCTAssertGreaterThanOrEqual(h.events.errorTimes.first ?? -1, window, file: file, line: line)
        XCTAssertEqual(h.appCallbacks(afterFirst: "sig:connect(1)"), ["SU:call-1", "error"], "nothing reported per refused attempt", file: file, line: line)
        XCTAssertEqual(h.sut.uniqueId, idBefore, file: file, line: line)
        h.assertNothingFollowsTheEnd(file: file, line: line)
    }

    func test_R42_recoveredFalseIsAFailedAttemptRetriedWithTheSameId() async throws {
        try await assertRefusalIsAFailedAttempt {
            return RecoveryHarness.cannotRecoverResult()
        }
    }

    func test_R42_recoveredFalseOnEveryAttemptEndsTheSessionWhenTheWindowEnds() async throws {
        try await assertRefusedForTheWholeWindowEndsTheSession {
            return RecoveryHarness.cannotRecoverResult()
        }
    }

    /// A JSON-RPC error other than method not found is a refusal, like `recovered: false`.
    func test_R42_jsonRpcErrorOtherThanMethodNotFoundIsAFailedAttemptRetriedWithTheSameId() async throws {
        try await assertRefusalIsAFailedAttempt {
            throw BandwidthRTCError.rpcError(code: -32000, message: "cannot recover")
        }
    }

    func test_R42_jsonRpcErrorOtherThanMethodNotFoundOnEveryAttemptEndsTheSessionWhenTheWindowEnds() async throws {
        try await assertRefusedForTheWholeWindowEndsTheSession {
            throw BandwidthRTCError.rpcError(code: -32000, message: "cannot recover")
        }
    }

    // MARK: - A gateway that does not know recoverSession

    /// The answer of a gateway that has no `recoverSession` method: JSON-RPC method not found.
    private static let methodNotFound = BandwidthRTCError.rpcError(code: -32601, message: "method not found")

    /// The gateway's answer to setMediaPreferences: an offer for each peer.
    private static let setupWithOffers = SetMediaPreferencesResult(
        endpointId: "mock-endpoint",
        deviceId: "mock-device",
        publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "setup-publish-offer"),
        subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: "setup-subscribe-offer")
    )

    /// In calls with two remote streams and one published stream, `autoAccept` false. From here on
    /// the gateway answers recoverSession attempt 1 with method not found (later attempts recover),
    /// answers setMediaPreferences with an offer for each peer, and sends `ready` on the socket as
    /// it answers setMediaPreferences.
    private func inTwoCallsTheGatewayHasNoRecoverSession(holdRecoverSession: Bool = false) async throws -> (RecoveryHarness, RtcStream) {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(autoAccept: false))
        // The session's one onReady (scenario R-113); a later `ready` is dropped (scenario R-108)
        h.sig.triggerEvent("ready", data: Data("{}".utf8))
        await waitFor("the session's onReady") { h.events.readyCount == 1 }
        let published = try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        h.sig.holdRecoverSession = holdRecoverSession
        h.sig.setMediaPreferencesResult = Self.setupWithOffers
        h.sig.recoverSessionScript = { params in
            if params.attempt == 1 {
                throw Self.methodNotFound
            }
            return RecoveryHarness.recoveredResult()
        }
        let sig = h.sig
        let record = sig.onCall
        sig.onCall = { [weak sig] call in
            record?(call)
            if call == "setMediaPreferences" {
                sig?.triggerEvent("ready", data: Data("{\"endpointId\":\"mock-endpoint\",\"deviceId\":\"mock-device\"}".utf8))
            }
        }
        return (h, published)
    }

    /// Method not found: the SDK sets the session up on that same connection, with the same id,
    /// as on a first connect. For the application it is a recovery with no surviving streams.
    func test_R43_methodNotFoundSetsTheSessionUpOnTheSameConnection() async throws {
        let (h, _) = try await inTwoCallsTheGatewayHasNoRecoverSession()
        let idBefore = h.sut.uniqueId
        let readyBefore = h.events.readyCount
        let offersBefore = h.sig.offerSdpCallCount
        let answersBefore = h.sig.answerSdpCalls.count

        h.loseConnection()
        await waitFor("session set up on the recovery socket") {
            (h.state == .connected && h.events.unavailable.count == 2) || h.connectAttempts.count > 2
        }

        // On the wire: setMediaPreferences on the recovery socket, right after its recoverSession,
        // with the configured autoAccept; one answer per offer; the published stream offered once
        XCTAssertEqual(h.connectAttempts, [nil, 1], "no further recovery connect and no new connect")
        let timeline = h.events.timeline
        let fromRecoveryConnect = timeline[(timeline.firstIndex(of: "sig:connect(1)") ?? timeline.count)...].filter { $0.hasPrefix("sig:") }
        XCTAssertEqual(Array(fromRecoveryConnect.prefix(3)), ["sig:connect(1)", "sig:recoverSession(1)", "sig:setMediaPreferences"], "on the same connection")
        XCTAssertFalse(fromRecoveryConnect.contains("sig:abandon"), "the connection is kept")
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [1])
        XCTAssertEqual(h.sig.setMediaPreferencesAutoAcceptArgs, [false, false])
        XCTAssertEqual(h.sig.answerSdpCalls.dropFirst(answersBefore).map { $0.peerType }, ["publish", "subscribe"])
        XCTAssertEqual(h.sig.offerSdpCallCount, offersBefore + 1)
        XCTAssertEqual(h.pcm.addLocalTracksCallCount, 1, "no new capture")
        XCTAssertEqual(h.sut.uniqueId, idBefore)

        // To the application: as R-105. SU once per held stream after the setup; no error; no ready
        // although the gateway sent one on that socket
        XCTAssertEqual(h.events.unavailable.sorted(), ["call-1", "call-2"])
        let setupAnswered = h.events.lastIndex(of: "sig:answerSdp(subscribe)") ?? Int.max
        XCTAssertLessThan(setupAnswered, h.events.firstIndex(of: "SU:call-1") ?? -1)
        XCTAssertLessThan(setupAnswered, h.events.firstIndex(of: "SU:call-2") ?? -1)
        XCTAssertEqual(h.events.recovered.count, 0)
        XCTAssertEqual(h.events.available.count, 2)
        XCTAssertEqual(h.events.errors, [])
        h.sig.triggerEvent("ready", data: Data("{}".utf8))
        let readyCalled = await eventually(timeout: 0.3) { h.events.readyCount > readyBefore }
        XCTAssertFalse(readyCalled, "no onReady for the session set up on the recovery socket")
        XCTAssertTrue(h.sut.isConnected)
        XCTAssertEqual(h.sut.callStreams.heldStreamIds(), [])

        // A later loss recovers with the next recover number
        h.loseConnection()
        await waitFor("next recovery") {
            (h.state == .connected && h.sig.recoverSessionCalls.count == 2) || h.connectAttempts.count > 3
        }
        XCTAssertEqual(h.connectAttempts, [nil, 1, 2])
        XCTAssertEqual(h.sig.recoverSessionCalls.last?.attempt, 2)
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 2, "not on a recovery socket that recovers")
        XCTAssertEqual(h.events.errors, [])
    }

    /// Method not found, then the setup on that socket fails: a failed attempt like any other.
    /// The socket is dropped, the pause runs, and the next attempt connects with the same id and
    /// recover=2; it recovers the session. Nothing is reported for the failed attempt.
    func test_R43_failedSetupAfterMethodNotFoundIsAFailedAttempt() async throws {
        let (h, _) = try await inTwoCallsTheGatewayHasNoRecoverSession()
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-2", trackId: "track-2-recovered", mid: "1"),
        ])
        h.sig.shouldThrowOnSetMediaPreferences = BandwidthRTCError.rpcError(code: -32000, message: "setup failed")
        let idBefore = h.sut.uniqueId

        h.loseConnection()
        let settled = await h.advanceUntil(step: pause) {
            (h.state == .connected && h.events.recovered.count == 2) || h.events.errors.count > 0 || h.connectsWithoutRecoverAfterTheFirst > 0
        }
        XCTAssertTrue(settled)

        // The failed setup on attempt 1's socket, its socket dropped, then attempt 2 after the pause
        XCTAssertEqual(h.connectAttempts, [nil, 1, 2])
        XCTAssertEqual(recoveryConnects(h), [ConnectRecord(attempt: 1, at: 0), ConnectRecord(attempt: 2, at: pause)])
        let afterSetup = h.signalingCalls(afterFirst: "sig:recoverSession(1)")
        XCTAssertEqual(afterSetup.first, "sig:setMediaPreferences")
        let abandonIndex = afterSetup.firstIndex(of: "sig:abandon") ?? Int.max
        let secondConnectIndex = afterSetup.firstIndex(of: "sig:connect(2)") ?? -1
        XCTAssertLessThan(abandonIndex, secondConnectIndex, "the socket is dropped before the next attempt")
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 2, "the application's connect and the failed setup")
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [1, 2])
        XCTAssertEqual(h.sig.recoverSessionCalls.last?.subscribeStreams, [
            RecoverSessionSubscribeStream(streamId: "call-1", mid: "0"),
            RecoverSessionSubscribeStream(streamId: "call-2", mid: "1"),
        ], "the held streams are still presented")
        XCTAssertEqual(h.sut.uniqueId, idBefore)
        // Nothing reported for the failed attempt; attempt 2 recovers both streams
        XCTAssertEqual(h.events.errors, [], "no terminal error before the window ends")
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.recovered.map { $0.streamId }.sorted(), ["call-1", "call-2"])
        XCTAssertTrue(h.sut.isConnected)
    }

    /// Actions made while attempt 1 waits for its recoverSession reply fail at once. The reply is
    /// method not found; the ordinary setup on that socket brings no stream back, and none of the
    /// actions is sent, also not once the session is set up (R-117).
    func test_R43_R117_actionsBeforeAMethodNotFoundReplyFailAtOnceAndAreNeverSent() async throws {
        let (h, published) = try await inTwoCallsTheGatewayHasNoRecoverSession(holdRecoverSession: true)
        let log = RecoveryLogCapture()
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        let offersBefore = h.sig.offerSdpCallCount
        let tracksBefore = h.pcm.addLocalTracksCallCount

        await h.assertEveryActionFailsAtOnce(log: log)

        h.sig.releaseRecoverSession(with: .failure(Self.methodNotFound))
        await waitFor("session set up, held streams ended") { h.state == .connected && h.events.unavailable.count == 2 }

        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.sig.setMediaPreferencesCallCount, 2, "the application's connect and the setup after method not found")
        // The republish of the stream published before the loss is the only publish offer
        await h.assertNoActionWasSent(localTracksBefore: tracksBefore, offersBefore: offersBefore + 1)
        XCTAssertEqual(h.pcm.publishedStreamIds(), [published.streamId])
        XCTAssertEqual(h.events.errors, [])
    }

    // MARK: - Failed attempts and the window

    func test_R44_socketDropsBeforeTheRecoverSessionReplyIsAFailedAttempt() async throws {
        let (h, original) = try await inACall()
        let sig = h.sig
        sig.recoverSessionScript = { [weak sig] params in
            if params.attempt == 1 {
                // The recovery socket closes, which fails the request waiting on it
                sig?.triggerEvent("close", data: closeData(closeCode: 1006))
                throw BandwidthRTCError.webSocketDisconnected
            }
            return RecoveryHarness.recoveredResult()
        }

        h.loseConnection()
        let recovered = await h.advanceUntil(step: pause) { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertTrue(recovered)

        XCTAssertEqual(recoveryConnects(h), [ConnectRecord(attempt: 1, at: 0), ConnectRecord(attempt: 2, at: pause)])
        XCTAssertEqual(h.events.recovered.first?.stream, original)
        XCTAssertEqual(h.events.unavailable, [])
        // Nothing reported for the failed attempt
        XCTAssertLessThan(h.events.firstIndex(of: "sig:connect(2)") ?? Int.max, h.events.firstIndex(of: "SR:call-1") ?? -1)
    }

    func test_R45_attemptsFailingForTheWholeWindowEndTheSessionWhenTheWindowEnds() async throws {
        let (h, _) = try await inACall()
        let idBefore = h.sut.uniqueId
        h.connectPolicy.set { attempt in
            return attempt == nil ? nil : refusedConnect
        }

        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended, "the session ends when the window ends")
        await waitFor("session ended") { h.state == .idle }

        let times = RecoveryHarness.attemptTimes(window: window, pause: pause)
        XCTAssertEqual(recoveryConnects(h).map { $0.attempt }, attempts(times.count))
        XCTAssertEqual(recoveryConnects(h).map { $0.at }, times, "one at a time, a pause apart, none at or after the end of the window")
        h.assertEndedForGood(heldStreams: ["call-1"], at: window)
        // Nothing before the end: no callback for any failed attempt
        XCTAssertEqual(h.appCallbacks(afterFirst: "sig:connect(1)"), ["SU:call-1", "error"])
        XCTAssertEqual(h.sut.uniqueId, idBefore)
        h.assertNothingFollowsTheEnd()
    }

    func test_R46_attemptWhoseSocketHasNotOpenedAtTheEndOfTheWindowIsAbandonedAndTheSessionEnds() async throws {
        let (h, _) = try await inACall()
        h.sig.socketOpen = false
        h.sig.holdRecoverSession = true

        h.loseConnection()
        await waitFor("recoverSession waiting") { h.sig.isRecoverSessionPending }
        await h.clock.waitForSleepers(1)
        XCTAssertEqual(h.clock.nextDeadline, window)

        h.clock.advance(by: window)
        await waitFor("session ended") { h.events.errors.count == 1 || h.connectsWithoutRecoverAfterTheFirst > 0 }
        await waitFor("idle") { h.state == .idle }

        XCTAssertFalse(h.sig.isRecoverSessionPending, "the attempt was abandoned")
        XCTAssertEqual(h.connectAttempts, [nil, 1], "no connect of any kind after the window")
        h.assertEndedForGood(heldStreams: ["call-1"], at: window)
        h.assertNothingFollowsTheEnd()
    }

    /// Holds attempt 1 open with its socket open until the window has ended, and checks it was not
    /// abandoned.
    private func openAttemptPastTheWindow() async throws -> (RecoveryHarness, RtcStream) {
        let (h, original) = try await inACall()
        h.sig.socketOpen = true
        h.sig.holdRecoverSession = true

        h.loseConnection()
        await waitFor("recoverSession waiting") { h.sig.isRecoverSessionPending }
        await h.clock.waitForSleepers(1)
        h.clock.advance(by: window)
        // The window check has looked at the socket and left the attempt alone
        await waitFor("socket checked") { h.sig.isSocketOpenCallCount >= 1 }
        XCTAssertTrue(h.sig.isRecoverSessionPending, "an open attempt is never abandoned")
        XCTAssertEqual(h.connectAttempts, [nil, 1])
        return (h, original)
    }

    func test_R47_openAttemptAtTheEndOfTheWindowIsLeftToSucceed() async throws {
        let (h, original) = try await openAttemptPastTheWindow()

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("session back") { h.state == .connected && h.events.recovered.count == 1 }

        XCTAssertEqual(h.connectAttempts, [nil, 1])
        XCTAssertEqual(h.events.recovered.first?.stream, original)
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.available.count, 1)
        XCTAssertEqual(h.events.errors, [])
    }

    /// The open attempt fails after the window ended: the session ends at once, with no pause and
    /// no further attempt.
    private func assertOpenAttemptPastTheWindowThatFailsEndsTheSessionAtOnce(
        _ outcome: Result<RecoverSessionResult, Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let (h, _) = try await openAttemptPastTheWindow()

        h.sig.releaseRecoverSession(with: outcome)
        // The clock does not move: the end comes without waiting out a pause
        await waitFor("session ended", file: file, line: line) { h.events.errors.count == 1 || h.connectsWithoutRecoverAfterTheFirst > 0 }
        await waitFor("idle", file: file, line: line) { h.state == .idle }

        XCTAssertEqual(h.connectAttempts, [nil, 1], "no further connect of any kind", file: file, line: line)
        h.assertEndedForGood(heldStreams: ["call-1"], at: window, file: file, line: line)
        h.assertNothingFollowsTheEnd(file: file, line: line)
    }

    func test_R47_openAttemptAtTheEndOfTheWindowThatFailsEndsTheSessionAtOnce() async throws {
        try await assertOpenAttemptPastTheWindowThatFailsEndsTheSessionAtOnce(.failure(BandwidthRTCError.webSocketDisconnected))
    }

    func test_R47_openAttemptAtTheEndOfTheWindowThatIsRefusedEndsTheSessionAtOnce() async throws {
        try await assertOpenAttemptPastTheWindowThatFailsEndsTheSessionAtOnce(.success(RecoveryHarness.cannotRecoverResult()))
    }

    func test_R48_secondLossDuringRecoveryIsAFailedAttemptAndKeepsTheWindow() async throws {
        let (h, _) = try await inACall()
        h.sig.holdRecoverSession = true
        // Attempts 1 to 5 are refused, attempt 6 opens and waits for its reply, the rest are refused
        h.connectPolicy.set { attempt in
            guard let attempt else {
                return nil
            }
            return attempt == 6 ? nil : refusedConnect
        }

        h.loseConnection()
        let reachedSix = await h.advanceUntil(step: pause) { h.sig.isRecoverSessionPending }
        XCTAssertTrue(reachedSix)
        let secondLossAt = h.clock.elapsed
        XCTAssertGreaterThanOrEqual(secondLossAt, 5 * pause)

        // A second loss while attempt 6 waits: its socket closes and the request fails
        h.loseConnection()
        h.sig.releaseRecoverSession(with: .failure(BandwidthRTCError.webSocketDisconnected))

        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended)
        await waitFor("session ended") { h.state == .idle }

        // The window still ends W after the first loss, not W after the second
        h.assertEndedForGood(heldStreams: ["call-1"], at: window)
        XCTAssertTrue(recoveryConnects(h).allSatisfy { $0.at < window })
        XCTAssertEqual(recoveryConnects(h).map { $0.attempt }, attempts(recoveryConnects(h).count), "the attempt count continues")
    }

    func test_R49_lossBeforeTheNewPeersConnectIsAFailedAttemptOfTheSameRecovery() async throws {
        let (h, original) = try await inACall()
        // The first rebuilt subscribe peer fails before it connects
        let fired = LockedBox(false)
        let pcm = h.pcm
        pcm.onWaitForSubscribeIce = { [weak pcm] in
            if !fired.value {
                fired.value = true
                pcm?.onSubscribingIceConnectionStateChange?(.failed)
            }
        }

        h.loseConnection()
        let recovered = await h.advanceUntil(step: pause) { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertTrue(recovered)

        XCTAssertEqual(recoveryConnects(h), [ConnectRecord(attempt: 1, at: 0), ConnectRecord(attempt: 2, at: pause)])
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [1, 2])
        XCTAssertEqual(h.events.recovered.count, 1, "no streamRecovered for the half-built attempt")
        XCTAssertEqual(h.events.recovered.first?.stream, original)
        XCTAssertLessThan(h.events.firstIndex(of: "sig:connect(2)") ?? Int.max, h.events.firstIndex(of: "SR:call-1") ?? -1)
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.events.available.count, 1)
        // Each attempt built its own pair; the recovery ends with the previous pair closed
        XCTAssertEqual(h.pcm.beginPeerReplacementCallCount, 2)
        XCTAssertEqual(h.pcm.peerEvents.last, "closeRetiredPeerConnections")
        XCTAssertEqual(h.connectsWithoutRecoverAfterTheFirst, 0)
    }

    func test_R50_secondRecoveryContinuesTheAttemptCountSameFacade() async throws {
        let (h, original) = try await inACall()

        h.loseConnection()
        await waitFor("first recovery") { h.state == .connected && h.events.recovered.count == 1 }

        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered-again", mid: "0")])
        h.clock.advance(by: 100)
        h.loseConnection()
        await waitFor("second recovery") { h.state == .connected && h.events.recovered.count == 2 }

        XCTAssertEqual(h.connectAttempts, [nil, 1, 2], "the second loss starts at recover=2, not 1")
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [1, 2])
        XCTAssertEqual(h.sig.recoverSessionCalls.last?.subscribeStreams, [RecoverSessionSubscribeStream(streamId: "call-1", mid: "0")])
        XCTAssertEqual(h.events.recovered.map { $0.stream }, [original, original])
        XCTAssertTrue(h.events.recovered.allSatisfy { $0.stream.mediaStream === original.mediaStream })
        XCTAssertEqual(h.events.recovered.last?.trackIds, ["track-1-recovered": "track-1-recovered-again"])
        XCTAssertEqual(h.events.available.count, 1)
        XCTAssertEqual(h.events.unavailable, [])
    }

    // MARK: - Refused recovery connects

    /// Every recovery connect is refused with `status`, the way the signaling client reports a
    /// refused upgrade: a close carrying the status, and the connect failing. Retried every pause
    /// until the window ends, whatever the status; then the session ends.
    private func assertRefusedRecoveryConnectsEndTheSessionWhenTheWindowEnds(status: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        let (h, _) = try await inACall()
        let idBefore = h.sut.uniqueId
        let sig = h.sig
        h.connectPolicy.set { [weak sig] attempt in
            guard attempt != nil else {
                return nil
            }
            sig?.triggerEvent("close", data: closeData(statusCode: status))
            return refusedConnect
        }

        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended, file: file, line: line)
        await waitFor("session ended", file: file, line: line) { h.state == .idle }

        // Retried every pause until the window ended, not stopped by the status
        let times = RecoveryHarness.attemptTimes(window: window, pause: pause)
        XCTAssertEqual(recoveryConnects(h).map { $0.attempt }, attempts(times.count), file: file, line: line)
        XCTAssertEqual(recoveryConnects(h).map { $0.at }, times, file: file, line: line)
        h.assertEndedForGood(heldStreams: ["call-1"], at: window, file: file, line: line)
        XCTAssertEqual(h.sut.uniqueId, idBefore, file: file, line: line)
        h.assertNothingFollowsTheEnd(file: file, line: line)
    }

    func test_R51_http403OnEveryRecoveryConnectEndsTheSessionWhenTheWindowEnds() async throws {
        try await assertRefusedRecoveryConnectsEndTheSessionWhenTheWindowEnds(status: 403)
    }

    func test_R52_http409OnEveryRecoveryConnectEndsTheSessionWhenTheWindowEnds() async throws {
        try await assertRefusedRecoveryConnectsEndTheSessionWhenTheWindowEnds(status: 409)
    }

    func test_R53_http503OnEarlyAttemptsThenAccepted() async throws {
        let (h, original) = try await inACall()
        let sig = h.sig
        h.connectPolicy.set { [weak sig] attempt in
            guard let attempt, attempt < 3 else {
                return nil
            }
            sig?.triggerEvent("close", data: closeData(statusCode: 503))
            return refusedConnect
        }

        h.loseConnection()
        let recovered = await h.advanceUntil(step: pause) { h.state == .connected && h.events.recovered.count == 1 }
        XCTAssertTrue(recovered)

        XCTAssertEqual(recoveryConnects(h).map { $0.attempt }, [1, 2, 3])
        XCTAssertEqual(h.events.recovered.map { $0.stream }, [original])
        XCTAssertEqual(h.events.unavailable, [])
        XCTAssertEqual(h.connectsWithoutRecoverAfterTheFirst, 0)
    }
}
