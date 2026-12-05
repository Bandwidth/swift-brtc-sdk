import XCTest
import WebRTC
@testable import BandwidthRTC

/// Identity, parameters, logging and the error contract (catalogue section 7). The URL and log
/// checks drive the real `SignalingClient` over a mock socket; the sequencing checks drive the
/// client through the harness.
final class RecoveryIdentityTests: XCTestCase {

    // MARK: - Helpers

    /// Opens one mock socket per connect and keeps every URL and socket.
    private final class SocketRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var opened: [(url: URL, socket: MockWebSocket)] = []

        func open(_ url: URL) -> (any WebSocketProtocol, URLSession?) {
            let socket = MockWebSocket()
            lock.lock()
            opened.append((url, socket))
            lock.unlock()
            return (socket, nil)
        }

        var urls: [URL] {
            lock.lock()
            defer { lock.unlock() }
            return opened.map { $0.url }
        }

        var sockets: [MockWebSocket] {
            lock.lock()
            defer { lock.unlock() }
            return opened.map { $0.socket }
        }
    }

    private func query(_ name: String, in url: URL) -> String? {
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == name })?.value
    }

    /// A `recoverSession` request for the signaling-client tests.
    private static let recoverParams = RecoverSessionParams(attempt: 1, publishStreamIds: [], subscribeStreams: [])

    private var window: TimeInterval {
        return RecoveryHarness.defaultRecoveryWindow
    }

    private var pause: TimeInterval {
        return RecoveryHarness.defaultAttemptInterval
    }

    private func makeSignalingClient(_ recorder: SocketRecorder, uniqueId: String) -> SignalingClient {
        return SignalingClient(
            webSocketFactory: { url in recorder.open(url) },
            diagnosticsFlushInterval: 3600,
            uniqueId: uniqueId
        )
    }

    // MARK: - Refused and opened sockets on the real signaling client

    /// A recovery connect refused at the upgrade (HTTP 409): the `recoverSession` on it fails and
    /// the socket does not count as opened, so an attempt still in that state when the window
    /// ends is abandoned.
    func test_R46_refusedUpgradeFailsTheRequestAndDoesNotCountAsOpened() async throws {
        let recorder = SocketRecorder()
        let sut = makeSignalingClient(recorder, uniqueId: "refused")
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "t"), options: nil, recoverAttempt: 1)
        let socket = try XCTUnwrap(recorder.sockets.first)
        socket.response = HTTPURLResponse(url: URL(string: "wss://gateway.example")!, statusCode: 409, httpVersion: nil, headerFields: nil)
        socket.enqueueError(URLError(.badServerResponse))

        await XCTAssertThrowsErrorAsync(try await sut.recoverSession(params: Self.recoverParams, on: sut.currentConnectionNumber())) { _ in }
        let opened = await sut.isSocketOpen()
        XCTAssertFalse(opened)
    }

    /// A recovery connect whose socket opened (HTTP 101) and then closed: the `recoverSession` on
    /// it fails and the socket still counts as opened. The window's end never abandons an attempt
    /// whose socket opened.
    func test_R47_openedSocketStillCountsAsOpenedAfterItCloses() async throws {
        let recorder = SocketRecorder()
        let sut = makeSignalingClient(recorder, uniqueId: "opened")
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "t"), options: nil, recoverAttempt: 1)
        let socket = try XCTUnwrap(recorder.sockets.first)
        socket.response = HTTPURLResponse(url: URL(string: "wss://gateway.example")!, statusCode: 101, httpVersion: nil, headerFields: nil)
        socket.enqueueError(URLError(.networkConnectionLost))

        await XCTAssertThrowsErrorAsync(try await sut.recoverSession(params: Self.recoverParams, on: sut.currentConnectionNumber())) { _ in }
        let opened = await sut.isSocketOpen()
        XCTAssertTrue(opened)
    }

    /// A request that is never answered fails at the reply timeout. For a `recoverSession` on an
    /// opened socket that outlives the window, this is what ends the attempt (and so the
    /// session): the window's end leaves an open attempt alone.
    func test_R47_unansweredRequestFailsAtTheReplyTimeout() async throws {
        let recorder = SocketRecorder()
        let sut = SignalingClient(
            webSocketFactory: { url in recorder.open(url) },
            diagnosticsFlushInterval: 3600,
            uniqueId: "reply-timeout",
            rpcReplyTimeout: 0.3
        )
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "t"), options: nil, recoverAttempt: 1)
        let socket = try XCTUnwrap(recorder.sockets.first)
        socket.response = HTTPURLResponse(url: URL(string: "wss://gateway.example")!, statusCode: 101, httpVersion: nil, headerFields: nil)

        let outcome = LockedBox<Error?>(nil)
        let failed = LockedBox(false)
        Task {
            do {
                _ = try await sut.recoverSession(params: Self.recoverParams, on: sut.currentConnectionNumber())
            } catch {
                outcome.value = error
            }
            failed.value = true
        }
        await waitFor("request failed", timeout: 5) { failed.value }

        guard case .signalingError? = outcome.value as? BandwidthRTCError else {
            XCTFail("Expected a signalingError for the unanswered request, got \(String(describing: outcome.value))")
            return
        }
        let opened = await sut.isSocketOpen()
        XCTAssertTrue(opened, "the socket opened, so the window's end does not abandon the attempt")
        await sut.disconnect()
    }

    // MARK: - uniqueId

    /// The client builds one signaling client per session and reuses it for every recovery
    /// connect; that signaling client sends the instance's id on every connect.
    func test_R90_signalingClientSendsTheSameIdOnEveryConnect() async throws {
        let recorder = SocketRecorder()
        let sut = makeSignalingClient(recorder, uniqueId: "device-instance-1")
        let auth = RtcAuthParams(endpointToken: "r90-token")

        try await sut.connect(authParams: auth, options: nil, recoverAttempt: nil)
        await sut.abandon()
        try await sut.connect(authParams: auth, options: nil, recoverAttempt: 1)
        await sut.abandon()
        try await sut.connect(authParams: auth, options: nil, recoverAttempt: 2)
        await sut.abandon()
        try await sut.connect(authParams: auth, options: nil, recoverAttempt: nil)
        await sut.disconnect()

        XCTAssertEqual(recorder.urls.count, 4)
        XCTAssertEqual(recorder.urls.map { query("uniqueId", in: $0) }, Array(repeating: "device-instance-1", count: 4))
    }

    /// A new token, or a disconnect and connect again, does not change the id; only a new client
    /// instance does (see UniqueIdTests.testDifferentClientsGetDifferentUniqueIds).
    func test_R91_uniqueIdDoesNotChangeWithANewTokenOrAReconnect() async throws {
        let recorder = SocketRecorder()
        let sut = makeSignalingClient(recorder, uniqueId: "device-instance-2")

        try await sut.connect(authParams: RtcAuthParams(endpointToken: "token-a"), options: nil, recoverAttempt: nil)
        await sut.disconnect()
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "token-b"), options: nil, recoverAttempt: nil)
        await sut.disconnect()

        XCTAssertEqual(recorder.urls.map { query("uniqueId", in: $0) }, ["device-instance-2", "device-instance-2"])
    }

    /// Through a recovery, a recovery whose first attempt was refused, and a recovery that ended
    /// the session when its window ended, the instance's id never changes; the application's
    /// connect() afterwards carries it too. (The recovery connects' URLs are checked on a real
    /// socket in RecoveryRealSocketTests.)
    func test_R90_R91_theIdNeverChangesThroughRecoveriesRefusalsAndTheEndOfTheSession() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        let originalId = h.sut.uniqueId

        // A recovery
        h.loseConnection()
        await waitFor("first recovery") { h.state == .connected && h.sig.recoverSessionCalls.count == 1 }

        // A recovery whose first attempt is refused
        h.sig.recoverSessionScript = { params in
            return params.attempt == 2 ? RecoveryHarness.cannotRecoverResult() : RecoveryHarness.recoveredResult()
        }
        h.loseConnection()
        let second = await h.advanceUntil(step: pause) {
            (h.state == .connected && h.sig.recoverSessionCalls.count == 3) || h.connectsWithoutRecoverAfterTheFirst > 0
        }
        XCTAssertTrue(second)
        XCTAssertEqual(h.sut.uniqueId, originalId)

        // A recovery refused for its whole window: the session ends
        h.gatewayCannotRecover()
        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended)
        guard ended else {
            return
        }
        await waitFor("session ended") { h.state == .idle }
        XCTAssertEqual(h.connectsWithoutRecoverAfterTheFirst, 0, "every connect after the first was a recovery connect")
        XCTAssertEqual(h.sut.uniqueId, originalId)

        // The application connects again: the same id
        let url = try await h.urlOfTheNextConnect()
        XCTAssertEqual(query("uniqueId", in: url), originalId)
        XCTAssertNil(query("recover", in: url))
        XCTAssertEqual(h.sut.uniqueId, originalId)
    }

    /// disconnect() and connect() again on the same instance keep the id.
    func test_R91_disconnectThenConnectKeepsTheId() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        let originalId = h.sut.uniqueId
        await h.sut.disconnect()
        await waitFor("disconnected") { h.state == .idle }

        let url = try await h.urlOfTheNextConnect()

        XCTAssertEqual(query("uniqueId", in: url), originalId)
        XCTAssertEqual(h.sut.uniqueId, originalId)
    }

    // MARK: - recover=N

    func test_R92_recoverParamIsAbsentOnTheFirstConnectAndCarriesTheAttemptOtherwise() async throws {
        let recorder = SocketRecorder()
        let sut = makeSignalingClient(recorder, uniqueId: "r92")
        let auth = RtcAuthParams(endpointToken: "r92-token")

        try await sut.connect(authParams: auth, options: nil, recoverAttempt: nil)
        await sut.abandon()
        try await sut.connect(authParams: auth, options: nil, recoverAttempt: 3)
        await sut.disconnect()

        XCTAssertEqual(recorder.urls.map { query("recover", in: $0) }, [nil, "3"])
    }

    /// The attempt number counts for the whole session, across losses, and never starts again:
    /// not after a refused connect, not after a refused `recoverSession`. `recoverSession.attempt`
    /// always equals it.
    func test_R92_attemptCountsForTheWholeSessionAndNeverRestarts() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.connectPolicy.set { attempt in
            return attempt == 1 ? refusedConnect : nil
        }
        h.sig.recoverSessionScript = { params in
            return params.attempt == 4 ? RecoveryHarness.cannotRecoverResult() : RecoveryHarness.recoveredResult()
        }

        // Loss 1: attempt 1 refused, attempt 2 recovers
        h.loseConnection()
        let first = await h.advanceUntil(step: pause) { h.state == .connected && h.sig.recoverSessionCalls.count == 1 }
        XCTAssertTrue(first)

        // Loss 2: attempt 3 recovers
        h.loseConnection()
        await waitFor("second recovery") { h.state == .connected && h.sig.recoverSessionCalls.count == 2 }

        // Loss 3: attempt 4 is refused by the gateway, attempt 5 recovers
        h.loseConnection()
        let third = await h.advanceUntil(step: pause) {
            (h.state == .connected && h.sig.recoverSessionCalls.count == 4) || h.connectsWithoutRecoverAfterTheFirst > 0
        }
        XCTAssertTrue(third)

        // Loss 4: attempt 6
        h.loseConnection()
        await waitFor("fourth recovery") {
            (h.state == .connected && h.sig.recoverSessionCalls.count == 5) || h.connectsWithoutRecoverAfterTheFirst > 0
        }

        XCTAssertEqual(h.connectAttempts, [nil, 1, 2, 3, 4, 5, 6])
        XCTAssertEqual(h.sig.recoverSessionCalls.map { $0.attempt }, [2, 3, 4, 5, 6])
    }

    // MARK: - setMediaPreferences

    func test_R93_setMediaPreferencesCarriesSupportsRecoveryAndTheConfiguredAutoAccept() throws {
        let data = try JSONEncoder().encode(SetMediaPreferencesParams(autoAccept: false))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["supportsRecovery"] as? Bool, true)
        XCTAssertEqual(object["autoAccept"] as? Bool, false)
        XCTAssertEqual(object["protocol"] as? String, "WEBRTC")
    }

    /// setMediaPreferences is sent on the application's connect(), and not on a recovery socket
    /// whether the gateway recovers, refuses, or the window ends (the one exception, method not
    /// found, is test_R93_setMediaPreferencesOnARecoverySocketOnlyAfterMethodNotFound). The
    /// application's next connect() sends it again, with that connect's `autoAccept`.
    func test_R93_setMediaPreferencesOnTheApplicationsConnect() async throws {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(autoAccept: false))

        // Recovered at once
        h.loseConnection()
        await waitFor("recovered") { h.state == .connected && h.sig.recoverSessionCalls.count == 1 }
        XCTAssertEqual(h.sig.setMediaPreferencesAutoAcceptArgs, [false])

        // Refused once, then recovered
        h.sig.recoverSessionScript = { params in
            return params.attempt == 2 ? RecoveryHarness.cannotRecoverResult() : RecoveryHarness.recoveredResult()
        }
        h.loseConnection()
        let back = await h.advanceUntil(step: pause) {
            (h.state == .connected && h.sig.recoverSessionCalls.count == 3) || h.connectsWithoutRecoverAfterTheFirst > 0
        }
        XCTAssertTrue(back)
        XCTAssertEqual(h.sig.setMediaPreferencesAutoAcceptArgs, [false], "not after a refused recoverSession")

        // Refused for the whole window: the session ends
        h.gatewayCannotRecover()
        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended)
        XCTAssertEqual(h.sig.setMediaPreferencesAutoAcceptArgs, [false], "not when the window ends")
        XCTAssertEqual(h.connectsWithoutRecoverAfterTheFirst, 0)
        guard ended else {
            return
        }
        await waitFor("session ended") { h.state == .idle }

        // The application connects again
        h.sut.signaling = h.sig
        h.sut.peerConnectionManager = h.pcm
        h.sig.recoverSessionScript = nil
        try await h.connect(options: RtcOptions(autoAccept: true))
        XCTAssertEqual(h.sig.setMediaPreferencesAutoAcceptArgs, [false, true])
        XCTAssertEqual(h.connectAttempts.last, .some(nil), "the application's connect carries no recover")
    }

    /// A recovery socket carries setMediaPreferences in exactly one case: right after the gateway
    /// answered its recoverSession with method not found, with the configured `autoAccept`. Any
    /// other JSON-RPC error is a refused attempt and carries none.
    func test_R93_setMediaPreferencesOnARecoverySocketOnlyAfterMethodNotFound() async throws {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(autoAccept: false))
        h.sig.recoverSessionScript = { params in
            switch params.attempt {
            case 1:
                throw BandwidthRTCError.rpcError(code: -32000, message: "cannot recover")
            case 3:
                throw BandwidthRTCError.rpcError(code: -32601, message: "method not found")
            default:
                return RecoveryHarness.recoveredResult()
            }
        }

        // Loss 1: attempt 1 refused with another JSON-RPC error, attempt 2 recovers
        h.loseConnection()
        let first = await h.advanceUntil(step: pause) {
            (h.state == .connected && h.sig.recoverSessionCalls.count == 2) || h.connectsWithoutRecoverAfterTheFirst > 0
        }
        XCTAssertTrue(first)
        XCTAssertEqual(h.sig.setMediaPreferencesAutoAcceptArgs, [false], "not after another JSON-RPC error")

        // Loss 2: attempt 3 is answered method not found; the session is set up on that socket
        h.loseConnection()
        await waitFor("set up on recovery socket 3") {
            (h.state == .connected && h.sig.setMediaPreferencesCallCount == 2) || h.connectAttempts.count > 4
        }

        XCTAssertEqual(h.connectAttempts, [nil, 1, 2, 3])
        XCTAssertEqual(h.sig.setMediaPreferencesAutoAcceptArgs, [false, false], "the configured autoAccept")
        let timeline = h.events.timeline
        let fromAttempt3 = timeline[(timeline.firstIndex(of: "sig:recoverSession(3)") ?? timeline.count)...].filter { $0.hasPrefix("sig:") }
        XCTAssertEqual(Array(fromAttempt3.prefix(2)), ["sig:recoverSession(3)", "sig:setMediaPreferences"], "on that socket, right after its recoverSession")
    }

    func test_R93_signalingClientSendsSupportsRecoveryOnTheWire() async throws {
        let recorder = SocketRecorder()
        let sut = makeSignalingClient(recorder, uniqueId: "r93")
        try await sut.connect(authParams: RtcAuthParams(endpointToken: "r93-token"), options: nil, recoverAttempt: nil)
        let request = Task {
            try await sut.setMediaPreferences(autoAccept: true, on: sut.currentConnectionNumber())
        }
        let socket = try XCTUnwrap(recorder.sockets.first)
        await waitFor("setMediaPreferences sent") { socket.sentStrings().contains { $0.contains("setMediaPreferences") } }

        let sent = try XCTUnwrap(socket.sentStrings().first { $0.contains("setMediaPreferences") })
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])
        let params = try XCTUnwrap(object["params"] as? [String: Any])
        XCTAssertEqual(params["supportsRecovery"] as? Bool, true)
        XCTAssertEqual(params["autoAccept"] as? Bool, true)

        await sut.disconnect()
        _ = try? await request.value
    }

    // MARK: - Endpoint token in logs

    func test_R94_endpointTokenNeverAppearsInLogsOrDiagnostics() async throws {
        let token = "r94-secret-endpoint-token-8d2e"
        let log = RecoveryLogCapture()
        let recorder = SocketRecorder()
        let sut = makeSignalingClient(recorder, uniqueId: "r94")
        let auth = RtcAuthParams(endpointToken: token)

        // First connect, two recovery connects, the application's next connect; then disconnect,
        // which sends the buffered log lines as one diagnostics batch
        try await sut.connect(authParams: auth, options: nil, recoverAttempt: nil)
        await sut.abandon()
        try await sut.connect(authParams: auth, options: nil, recoverAttempt: 1)
        await sut.abandon()
        try await sut.connect(authParams: auth, options: nil, recoverAttempt: 2)
        await sut.abandon()
        try await sut.connect(authParams: auth, options: nil, recoverAttempt: nil)
        await sut.disconnect()

        // The connect URL was logged, with the token replaced
        let gatewayLines = log.all.filter { $0.hasPrefix("Gateway URL:") && $0.contains("uniqueId=r94") }
        XCTAssertEqual(gatewayLines.count, 4)
        XCTAssertTrue(gatewayLines.allSatisfy { $0.contains("endpointToken=") })
        XCTAssertFalse(log.all.contains { $0.contains(token) }, "token found in a log line")

        // The diagnostics batch was sent and carries the URL lines, without the token
        let sent = recorder.sockets.flatMap { $0.sentStrings() }
        XCTAssertTrue(sent.contains { $0.contains("deviceDiagnostics") && $0.contains("Gateway URL:") })
        XCTAssertFalse(sent.contains { $0.contains(token) }, "token found in a message sent on the socket")
        // The URLs themselves still carry it: the gateway needs it
        XCTAssertTrue(recorder.urls.allSatisfy { query("endpointToken", in: $0) == token })
    }

    /// The client itself logs nothing with the token through a recovery, a refused attempt and a
    /// recovery that ends the session.
    func test_R94_clientLogsNoTokenThroughRecoveries() async throws {
        let log = RecoveryLogCapture()
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(recoveryWindow: 3))
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")

        h.loseConnection()
        await waitFor("recovered") { h.state == .connected && h.sig.recoverSessionCalls.count == 1 }
        h.gatewayCannotRecover()
        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended)
        await h.sut.disconnect()

        XCTAssertFalse(log.all.isEmpty)
        XCTAssertFalse(log.all.contains { $0.contains(RecoveryHarness.token) })
    }

    // MARK: - Options

    /// The defaults: window 60 s, pause 1 s, heartbeat timeout 10 s. This is the one test that
    /// writes the window's number; every other test reads it from the option.
    func test_R95_optionDefaults() {
        let options = RtcOptions()
        XCTAssertEqual(options.recoveryWindow, 60)
        XCTAssertEqual(options.recoveryAttemptInterval, 1)
        XCTAssertEqual(options.heartbeatTimeout, 10)
    }

    /// With no options at all the client uses the default window: a recovery that never succeeds
    /// ends the session when `RtcOptions().recoveryWindow` has passed, not before.
    func test_R95_noOptionsUsesTheDefaultWindow() async throws {
        let h = RecoveryHarness()
        try await h.connect(options: nil)
        h.connectPolicy.set { attempt in
            return attempt == nil ? nil : refusedConnect
        }

        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(ended)

        XCTAssertEqual(h.recoveryConnects.map { $0.at }, RecoveryHarness.attemptTimes(window: window, pause: pause))
        h.assertEndedForGood(heldStreams: [], at: window)
    }

    func test_R95_configuredWindowAndPauseAreHonoured() async throws {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(recoveryWindow: 5, recoveryAttemptInterval: 2, heartbeatTimeout: 3))
        h.connectPolicy.set { attempt in
            return attempt == nil ? nil : refusedConnect
        }

        h.loseConnection()
        let ended = await h.advanceUntilTheSessionEnds(step: 2)
        XCTAssertTrue(ended)

        XCTAssertEqual(h.recoveryConnects.map { $0.at }, [0, 2, 4], "a 2 s pause, no attempt at or after 5 s")
        h.assertEndedForGood(heldStreams: [])
        // Not before the window ends; at the latest when the pause running at its end is over
        let endedAt = h.events.errorTimes.first ?? -1
        XCTAssertGreaterThanOrEqual(endedAt, 5)
        XCTAssertLessThanOrEqual(endedAt, 6)
    }

    func test_R95_configuredHeartbeatTimeoutIsHonoured() async throws {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(heartbeatTimeout: 3))

        h.pcm.onHeartbeat?()
        await h.clock.waitForSleepers(1)
        XCTAssertEqual(h.clock.nextDeadline, 3)

        h.clock.advance(by: 3)
        await waitFor("recovery connect") { h.connectAttempts == [nil, 1] }
        XCTAssertEqual(h.events.connects.last, ConnectRecord(attempt: 1, at: 3))
    }

    // MARK: - terminal flag

    func test_R96_terminalIsTrueExactlyWhenTheSessionHasEnded() {
        XCTAssertTrue(BandwidthRTCError.reconnectFailed("x").terminal)
        XCTAssertTrue(BandwidthRTCError.nonRetryableClose(4401).terminal)
        XCTAssertTrue(BandwidthRTCError.nonRetryableClose(4409).terminal)
        XCTAssertTrue(BandwidthRTCError.connectionFailed("x").terminal, "connect() could not set the session up")
        XCTAssertFalse(BandwidthRTCError.publishFailed("x").terminal)

        XCTAssertEqual(BandwidthRTCError.reconnectFailed("x").code, .connectionLost)
        XCTAssertEqual(BandwidthRTCError.nonRetryableClose(4401).code, .connectionClosed)
        XCTAssertEqual(BandwidthRTCError.publishFailed("x").code, .republishFailed)
        XCTAssertEqual(BandwidthRTCError.connectionFailed("x").code, .connectFailed)
        XCTAssertEqual(BandwidthRTCErrorCode.connectionLost.rawValue, "CONNECTION_LOST")
        XCTAssertEqual(BandwidthRTCErrorCode.connectionClosed.rawValue, "CONNECTION_CLOSED")
        XCTAssertEqual(BandwidthRTCErrorCode.republishFailed.rawValue, "REPUBLISH_FAILED")
    }

    /// Every error delivered through onDisconnected, in each way it can be delivered, has a code
    /// and the right terminal flag.
    func test_R96_everyDeliveredErrorCarriesTheTerminalFlag() async throws {
        // Terminal close
        let closed = RecoveryHarness()
        try await closed.connect()
        closed.loseConnection(closeCode: 4409)
        await waitFor("terminal close") { closed.events.errors.count == 1 }

        // Every recovery attempt is refused until the window ends
        let lost = RecoveryHarness()
        try await lost.connect(options: RtcOptions(recoveryWindow: 3))
        lost.gatewayCannotRecover()
        lost.loseConnection()
        let lostEnded = await lost.advanceUntilTheSessionEnds(step: pause)
        XCTAssertTrue(lostEnded)

        // Republish fails after a recovery
        let republish = RecoveryHarness()
        try await republish.connect()
        try await republish.publish()
        republish.sig.shouldThrowOnOfferSdp = BandwidthRTCError.sdpNegotiationFailed("rejected")
        republish.loseConnection()
        await waitFor("republish failed") { republish.events.errors.count == 1 }

        let delivered = closed.events.errors + lost.events.errors + republish.events.errors
        XCTAssertEqual(delivered.map { $0.code }, [.connectionClosed, .connectionLost, .republishFailed])
        XCTAssertEqual(delivered.map { $0.terminal }, [true, true, false])
    }
}
