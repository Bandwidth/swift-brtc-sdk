import XCTest
import WebRTC
@testable import BandwidthRTC

/// A write that fails inside connect(), through the real signaling client: the socket reports the
/// failed write to the request's completion, and the receive loop has not reported the socket's
/// end yet. After the setup reply the session exists, so the failed write is a loss of that
/// connection like any other (R-14 b): connect() settles with the recovery, or with the end of the
/// session when the socket's close code says so. Before the setup reply connect() fails, as for
/// any loss there (R-14 a).
final class RecoveryConnectWriteFailureTests: XCTestCase {

    /// The error a socket reports for a write on a connection that has gone.
    private static let writeError = URLError(.networkConnectionLost)

    /// The first socket of the session. It answers setMediaPreferences, unless `failSetupWrite`,
    /// in which case that write fails. Once the setup reply is queued, every answerSdp write fails.
    /// The receive loop is told nothing: the socket's end reaches it only through
    /// `deliverClose()`, which the tests call once connect() has acted on the failed write.
    private final class SetupThenFailingWriteSocket: WebSocketProtocol, @unchecked Sendable {
        let inner = MockWebSocket()
        private let lock = NSLock()
        private let failSetupWrite: Bool
        private let closeCodeAtTheFailedWrite: URLSessionWebSocketTask.CloseCode
        private var currentCloseCode: URLSessionWebSocketTask.CloseCode = .invalid
        private var setupAnswered = false
        private var failed: [String] = []

        init(failSetupWrite: Bool = false, closeCodeAtTheFailedWrite: URLSessionWebSocketTask.CloseCode = .invalid) {
            self.failSetupWrite = failSetupWrite
            self.closeCodeAtTheFailedWrite = closeCodeAtTheFailedWrite
        }

        /// The methods whose writes failed, in order.
        var failedWrites: [String] {
            lock.lock()
            defer {
                lock.unlock()
            }
            return failed
        }

        var response: URLResponse? {
            return inner.response
        }

        var closeCode: URLSessionWebSocketTask.CloseCode {
            lock.lock()
            defer {
                lock.unlock()
            }
            return currentCloseCode
        }

        func receive() async throws -> URLSessionWebSocketTask.Message {
            return try await inner.receive()
        }

        func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping (Error?) -> Void) {
            guard case .string(let text) = message,
                  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let method = object["method"] as? String else {
                inner.send(message, completionHandler: completionHandler)
                return
            }
            lock.lock()
            let fails = (method == "setMediaPreferences" && failSetupWrite) || (method == "answerSdp" && setupAnswered)
            if fails {
                failed.append(method)
                currentCloseCode = closeCodeAtTheFailedWrite
            }
            if method == "setMediaPreferences" && !failSetupWrite {
                setupAnswered = true
            }
            lock.unlock()
            if fails {
                completionHandler(URLError(.networkConnectionLost))
                return
            }
            inner.send(message, completionHandler: completionHandler)
            if method == "setMediaPreferences", let id = object["id"] as? String {
                inner.enqueue(.string(Self.setupReply(id: id)))
                inner.enqueue(.string("{\"jsonrpc\":\"2.0\",\"method\":\"ready\",\"params\":{}}"))
            }
        }

        func resume() {
            inner.resume()
        }

        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            inner.cancel(with: closeCode, reason: reason)
        }

        /// The receive loop learns of the socket's end.
        func deliverClose() {
            inner.enqueueError(URLError(.networkConnectionLost))
        }

        private static func setupReply(id: String) -> String {
            return """
            {"jsonrpc":"2.0","id":"\(id)","result":{"endpointId":"write-endpoint","deviceId":"write-device",\
            "publishSdpOffer":{"peerType":"publish","sdpOffer":"write-publish-offer"},\
            "subscribeSdpOffer":{"peerType":"subscribe","sdpOffer":"write-subscribe-offer"}}}
            """
        }
    }

    /// A client whose signaling client is real, on `first` for the application's connect and on
    /// sockets that never answer for each recovery connect. Returns the client, the recovery
    /// connects' `recover` values, and the callbacks it saw.
    private func makeClient(first: SetupThenFailingWriteSocket) -> (
        sut: BandwidthRTCClient,
        recoverValues: LockedBox<[String?]>,
        reconnecting: LockedBox<Int>,
        errors: LockedBox<[BandwidthRTCError]>
    ) {
        let sut = BandwidthRTCClient(signaling: nil, peerConnectionManager: MockPeerConnectionManager(), audioDevice: MockMixingAudioDevice())
        sut.recoveryClock = ManualRecoveryClock()
        sut.networkMonitor = FakeNetworkPathMonitor()
        let recoverValues = LockedBox<[String?]>([])
        let sockets = LockedBox(0)
        sut.webSocketFactory = { url in
            sockets.value += 1
            if sockets.value == 1 {
                return (first, nil)
            }
            let recover = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "recover" }?.value
            recoverValues.value.append(recover)
            return (MockWebSocket(), nil)
        }
        let reconnecting = LockedBox(0)
        sut.onReconnecting = {
            reconnecting.value += 1
        }
        let errors = LockedBox<[BandwidthRTCError]>([])
        sut.onDisconnected = { error in
            errors.value.append(error)
        }
        return (sut, recoverValues, reconnecting, errors)
    }

    private func startConnect(_ sut: BandwidthRTCClient) -> LockedBox<Result<Void, Error>?> {
        let outcome = LockedBox<Result<Void, Error>?>(nil)
        Task {
            do {
                try await sut.connect(
                    authParams: RtcAuthParams(endpointToken: "write-token"),
                    options: RtcOptions(websocketUrl: "wss://gateway.example.test/v1/endpoints")
                )
                outcome.value = .success(())
            } catch {
                outcome.value = .failure(error)
            }
        }
        return outcome
    }

    /// After the setup reply, connect()'s first answer write fails, and the socket's end reaches
    /// the receive loop only after connect() has acted on it. The failed write is the loss of
    /// that connection: a recovery starts (`onReconnecting`, a recovery connect with recover=1),
    /// connect() waits for its outcome, and nothing goes to the error callback.
    func test_R14b_failedWriteAfterTheSetupReplyStartsARecovery() async throws {
        let socket = SetupThenFailingWriteSocket()
        let (sut, recoverValues, reconnecting, errors) = makeClient(first: socket)

        let outcome = startConnect(sut)
        await waitFor("connect() acted on the failed write") {
            outcome.value != nil || (!recoverValues.value.isEmpty && reconnecting.value >= 1)
        }
        // The socket's end reaches the receive loop only now
        socket.deliverClose()

        XCTAssertEqual(socket.failedWrites, ["answerSdp"], "the setup was answered; the first answer write failed")
        if case .failure(let error)? = outcome.value {
            XCTFail("connect() failed with \(error) and the session was not recovered")
        }
        XCTAssertEqual(recoverValues.value, ["1"], "a recovery connect")
        XCTAssertEqual(reconnecting.value, 1, "onReconnecting once")
        XCTAssertEqual(errors.value, [], "nothing to the error callback")

        await sut.disconnect()
        await waitFor("connect() settled after disconnect()") { outcome.value != nil }
    }

    /// The same failed write, with the socket's close code at that moment one reserved for "do not
    /// come back" (4401): the session ends as for that close. connect() throws, the terminal error
    /// is reported once, and there is no recovery.
    func test_R14b_R05_failedWriteAfterTheSetupReplyWithCloseCode4401EndsTheSession() async throws {
        let code = try XCTUnwrap(URLSessionWebSocketTask.CloseCode(rawValue: 4401))
        let socket = SetupThenFailingWriteSocket(closeCodeAtTheFailedWrite: code)
        let (sut, recoverValues, reconnecting, errors) = makeClient(first: socket)

        let outcome = startConnect(sut)
        await waitFor("connect() settled") { outcome.value != nil }
        await waitFor("the terminal error") { !errors.value.isEmpty }
        socket.deliverClose()

        guard case .failure? = outcome.value else {
            XCTFail("connect() returned for a session that ended")
            return
        }
        XCTAssertEqual(errors.value, [.nonRetryableClose(4401)], "the terminal error, once")
        XCTAssertEqual(recoverValues.value, [], "no recovery connect")
        XCTAssertEqual(reconnecting.value, 0)
        XCTAssertFalse(sut.isConnected)
    }

    /// Before the setup reply: the setup's own write fails, connect() throws, there is no
    /// recovery, and the failed connect() is reported once (R-139 (g)).
    func test_R14a_failedSetupWriteFailsConnectWithNoRecoveryAndOneReport() async throws {
        let socket = SetupThenFailingWriteSocket(failSetupWrite: true)
        let (sut, recoverValues, reconnecting, errors) = makeClient(first: socket)

        let outcome = startConnect(sut)
        await waitFor("connect() settled") { outcome.value != nil }
        socket.deliverClose()

        XCTAssertEqual(socket.failedWrites, ["setMediaPreferences"])
        guard case .failure(let error)? = outcome.value else {
            XCTFail("connect() returned with no setup")
            return
        }
        XCTAssertEqual((error as? URLError)?.code, Self.writeError.code, "the write's own error, as before")
        XCTAssertEqual(recoverValues.value, [], "no recovery connect")
        XCTAssertEqual(reconnecting.value, 0)
        await waitFor("the failed connect() reported") { !errors.value.isEmpty }
        XCTAssertEqual(errors.value.count, 1)
        XCTAssertEqual(errors.value.first?.code, .connectFailed)
        XCTAssertFalse(sut.isConnected)
    }
}
