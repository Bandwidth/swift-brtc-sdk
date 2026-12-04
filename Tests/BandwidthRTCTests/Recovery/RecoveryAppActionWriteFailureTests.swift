import XCTest
import WebRTC
@testable import BandwidthRTC

/// An application action whose request write fails because its socket is ending, through the
/// real signaling client. The failed write is the loss of that connection: the action fails with
/// `notConnected`, the SDK's documented signal to call again once the session is back, the
/// recovery completes, and the action made after `onReconnected` is sent (R-117 f).
final class RecoveryAppActionWriteFailureTests: XCTestCase {

    /// A socket that answers like the gateway: setMediaPreferences and recoverSession with both
    /// offers, answerSdp with an empty result, offerSdp with an answer. The first write of
    /// `failingMethod` fails, as a write on a connection that is going does; nothing is written
    /// after it.
    private final class ScriptedGatewaySocket: WebSocketProtocol, @unchecked Sendable {
        let inner = MockWebSocket()
        private let lock = NSLock()
        private let failingMethod: String?
        private var ended = false
        private var written: [String] = []
        private var failed: [String] = []

        init(failingMethod: String? = nil) {
            self.failingMethod = failingMethod
        }

        /// The request methods written, in order (a failed write is not written).
        var writtenMethods: [String] {
            lock.lock()
            defer {
                lock.unlock()
            }
            return written
        }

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
            return .invalid
        }

        func receive() async throws -> URLSessionWebSocketTask.Message {
            return try await inner.receive()
        }

        func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping (Error?) -> Void) {
            guard case .string(let text) = message,
                  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let method = object["method"] as? String,
                  let id = object["id"] as? String else {
                // Notifications (diagnostics, leave) are not part of the script
                inner.send(message, completionHandler: completionHandler)
                return
            }
            lock.lock()
            let fails = ended || method == failingMethod
            if fails {
                ended = true
                failed.append(method)
            } else {
                written.append(method)
            }
            lock.unlock()
            if fails {
                completionHandler(URLError(.networkConnectionLost))
                return
            }
            inner.send(message, completionHandler: completionHandler)
            if let result = Self.result(for: method) {
                inner.enqueue(.string("{\"jsonrpc\":\"2.0\",\"id\":\"\(id)\",\"result\":\(result)}"))
            }
            if method == "setMediaPreferences" {
                // The gateway sends the session's ready once the setup is answered
                inner.enqueue(.string("{\"jsonrpc\":\"2.0\",\"method\":\"ready\",\"params\":{}}"))
            }
        }

        func resume() {
            inner.resume()
        }

        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            inner.cancel(with: closeCode, reason: reason)
        }

        private static let offers = """
        "endpointId":"write-endpoint","deviceId":"write-device",\
        "publishSdpOffer":{"peerType":"publish","sdpOffer":"write-publish-offer"},\
        "subscribeSdpOffer":{"peerType":"subscribe","sdpOffer":"write-subscribe-offer"}
        """

        private static func result(for method: String) -> String? {
            switch method {
            case "setMediaPreferences":
                return "{\(offers)}"
            case "recoverSession":
                return "{\(offers),\"recovered\":true}"
            case "offerSdp":
                return "{\"sdpAnswer\":\"write-publish-answer\"}"
            case "answerSdp":
                return "{}"
            default:
                return nil
            }
        }
    }

    /// A client on the real signaling client: `first` for the application's connect, `second`
    /// for the first recovery connect.
    private func makeClient(
        first: ScriptedGatewaySocket,
        second: ScriptedGatewaySocket,
        pcm: MockPeerConnectionManager
    ) -> (sut: BandwidthRTCClient, reconnected: LockedBox<Int>, errors: LockedBox<[BandwidthRTCError]>) {
        let sut = BandwidthRTCClient(signaling: nil, peerConnectionManager: pcm, audioDevice: MockMixingAudioDevice())
        sut.recoveryClock = ManualRecoveryClock()
        sut.networkMonitor = FakeNetworkPathMonitor()
        let sockets = LockedBox(0)
        sut.webSocketFactory = { _ in
            sockets.value += 1
            return (sockets.value == 1 ? first : second, nil)
        }
        let reconnected = LockedBox(0)
        sut.onReconnected = {
            reconnected.value += 1
        }
        let errors = LockedBox<[BandwidthRTCError]>([])
        sut.onDisconnected = { error in
            errors.value.append(error)
        }
        return (sut, reconnected, errors)
    }

    /// publish()'s offer write fails because the socket is ending: publish() throws
    /// `notConnected` and leaves nothing published, the recovery completes with nothing to offer
    /// again, and the publish() made after `onReconnected` is sent on the recovery's connection
    /// and is the only stream published.
    func test_R117f_publishWhoseWriteFailsAsTheSocketEndsThrowsNotConnectedAndThePublishAfterTheRecoveryIsSent() async throws {
        let first = ScriptedGatewaySocket(failingMethod: "offerSdp")
        let second = ScriptedGatewaySocket()
        let pcm = MockPeerConnectionManager()
        let (sut, reconnected, errors) = makeClient(first: first, second: second, pcm: pcm)
        try await sut.connect(
            authParams: RtcAuthParams(endpointToken: "write-token"),
            options: RtcOptions(websocketUrl: "wss://gateway.example.test/v1/endpoints")
        )

        do {
            _ = try await sut.publish(audio: true)
            XCTFail("publish() succeeded with its offer write failed")
        } catch {
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected, "the documented signal to publish again, not \(error)")
        }
        XCTAssertEqual(first.failedWrites, ["offerSdp"])
        XCTAssertEqual(pcm.publishedStreamIds(), [], "nothing left published by the failed publish()")

        await waitFor("the recovery completed") { reconnected.value == 1 }
        XCTAssertEqual(second.writtenMethods.first, "recoverSession")
        XCTAssertFalse(second.writtenMethods.contains("offerSdp"), "nothing published to offer again")
        XCTAssertEqual(errors.value, [])

        // The application publishes again once the session is back
        let published = try await sut.publish(audio: true)
        XCTAssertEqual(second.writtenMethods.filter { $0 == "offerSdp" }.count, 1, "sent on the recovery's connection")
        XCTAssertEqual(pcm.publishedStreamIds(), [published.streamId], "the only stream published")

        await sut.disconnect()
    }

    /// requestOutboundConnection()'s write fails because the socket is ending: it throws
    /// `notConnected`, and the recovery completes.
    func test_R117f_outboundRequestWhoseWriteFailsAsTheSocketEndsThrowsNotConnected() async throws {
        let first = ScriptedGatewaySocket(failingMethod: "requestOutboundConnection")
        let second = ScriptedGatewaySocket()
        let (sut, reconnected, errors) = makeClient(first: first, second: second, pcm: MockPeerConnectionManager())
        try await sut.connect(
            authParams: RtcAuthParams(endpointToken: "write-token"),
            options: RtcOptions(websocketUrl: "wss://gateway.example.test/v1/endpoints")
        )

        do {
            _ = try await sut.requestOutboundConnection(id: "+15550000117", type: .phoneNumber)
            XCTFail("requestOutboundConnection() succeeded with its write failed")
        } catch {
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected, "the documented signal to call again, not \(error)")
        }
        XCTAssertEqual(first.failedWrites, ["requestOutboundConnection"])

        await waitFor("the recovery completed") { reconnected.value == 1 }
        XCTAssertEqual(errors.value, [])
        await sut.disconnect()
    }
}
