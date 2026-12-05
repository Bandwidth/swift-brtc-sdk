import XCTest
import WebRTC
@testable import BandwidthRTC

/// Refused recovery connects through the real network stack: a real `SignalingClient` on a
/// real `URLSession` against a WebSocket server in the test process (`LocalWebSocketServer`).
/// With the mock signaling client a refused attempt is the mock's connect throwing; in production
/// `SignalingClient.connect()` returns before the socket opens and the refused upgrade surfaces as
/// a receive error that fails the attempt's `recoverSession`.
/// The peers are still mocked, and the manual clock drives the pause.
final class RecoveryRealSocketTests: XCTestCase {

    private var server: LocalWebSocketServer?

    override func tearDown() {
        server?.stop()
        server = nil
        super.tearDown()
    }

    /// The gateway this test stands in for admits the first connect; refuses the first recovery
    /// connect at the upgrade with 409; admits the second but answers its `recoverSession` with
    /// "cannot recover"; admits the third and recovers the session. Each refusal is a failed
    /// attempt: the next recovery connect follows the pause, with the instance's own id and the
    /// next `recover` number. No socket after the first carries setMediaPreferences.
    func test_R52_R42_realSocketRefusedRecoveryConnectsAreRetriedWithTheSameId() async throws {
        let server = try LocalWebSocketServer()
        self.server = server
        let clock = ManualRecoveryClock()
        // When (on the manual clock) each upgrade request arrived
        let requestTimes = LockedBox<[TimeInterval]>([])
        server.setUpgradeStatus { request in
            requestTimes.value.append(clock.elapsed)
            return request.index == 1 ? 409 : 101
        }
        let recoverSessionsAnswered = LockedBox(0)
        server.setRespond { method in
            switch method {
            case "setMediaPreferences":
                let result: [String: Any] = [
                    "endpointId": "local-endpoint",
                    "deviceId": "local-device",
                    "publishSdpOffer": ["peerType": "publish", "sdpOffer": "local-publish-offer"],
                    "subscribeSdpOffer": ["peerType": "subscribe", "sdpOffer": "local-subscribe-offer"],
                ]
                return result
            case "recoverSession":
                // Every reply runs on the server's serial queue
                recoverSessionsAnswered.value += 1
                if recoverSessionsAnswered.value == 1 {
                    let refused: [String: Any] = ["recovered": false, "reason": "cannotRecover"]
                    return refused
                }
                let recovered: [String: Any] = [
                    "endpointId": "local-endpoint",
                    "deviceId": "local-device",
                    "publishSdpOffer": ["peerType": "publish", "sdpOffer": "local-recovered-publish-offer"],
                    "subscribeSdpOffer": ["peerType": "subscribe", "sdpOffer": "local-recovered-subscribe-offer"],
                    "recovered": true,
                ]
                return recovered
            default:
                return [String: Any]()
            }
        }
        let port = try await server.start()

        // No injected signaling client: the client builds a real SignalingClient on URLSession
        let sut = BandwidthRTCClient(signaling: nil, peerConnectionManager: MockPeerConnectionManager(), audioDevice: MockMixingAudioDevice())
        sut.recoveryClock = clock
        let network = FakeNetworkPathMonitor()
        sut.networkMonitor = network
        let events = RecoveryEvents()
        sut.onDisconnected = { error in
            events.error(error)
        }
        let originalId = sut.uniqueId

        // Waited for with a bound, so a socket that can never reach the server fails the test
        // instead of hanging it
        let connected = LockedBox(false)
        let connect = Task {
            try await sut.connect(
                authParams: RtcAuthParams(endpointToken: "local-token"),
                options: RtcOptions(websocketUrl: "ws://127.0.0.1:\(port)/v1/endpoints")
            )
            connected.value = true
        }
        await waitFor("first connect through the local server") { connected.value }
        guard connected.value else {
            connect.cancel()
            await sut.disconnect()
            return
        }
        try await connect.value

        // The OS reports the network lost. Recovery connect 1 is refused at the upgrade: a failed
        // attempt, then the pause
        network.report(.lostOrChanged)
        await waitFor("recovery connect 1 refused, pause running") {
            server.requests.count >= 2 && Self.hasSleeperDue(clock, within: 1)
        }
        XCTAssertEqual(server.requests.count, 2, "no further connect before the pause ends")
        XCTAssertEqual(events.errors, [], "nothing reported for the refused attempt")

        // Recovery connect 2 is admitted and its recoverSession refused: a failed attempt, then
        // the pause again
        clock.advance(by: 1)
        await waitFor("recovery connect 2 refused by recoverSession, pause running") {
            let refusedBySession = server.messages.contains { $0.request == 2 && $0.method == "recoverSession" }
            return (refusedBySession && Self.hasSleeperDue(clock, within: 1)) || server.requests.count > 3
        }
        XCTAssertEqual(server.requests.count, 3, "after a refused recoverSession, nothing before the pause ends")
        guard server.requests.count == 3 else {
            await sut.disconnect()
            return
        }

        // Recovery connect 3 recovers the session
        clock.advance(by: 1)
        await waitFor("recovery connect 3 recovers the session") {
            (sut.lifecycle.currentState == .connected && server.requests.count == 4 && sut.isConnected) || server.requests.count > 4
        }

        let requests = server.requests
        XCTAssertEqual(requests.count, 4, "the first connect and three recovery connects")
        guard requests.count == 4 else {
            await sut.disconnect()
            return
        }
        XCTAssertEqual(requests.map { $0.query("recover") }, [nil, "1", "2", "3"])
        XCTAssertEqual(requestTimes.value, [0, 0, 1, 2], "each recovery connect after a refusal waits for the pause")
        XCTAssertEqual(requests.map { $0.query("uniqueId") }, Array(repeating: Optional(originalId), count: 4), "the instance's own id on every connect")
        XCTAssertEqual(sut.uniqueId, originalId)
        // The refused socket never carried a request; each admitted recovery socket started with
        // recoverSession; only the first socket carried setMediaPreferences
        let messages = server.messages
        XCTAssertEqual(messages.filter { $0.request == 1 }.map { $0.method }, [])
        XCTAssertEqual(messages.filter { $0.request == 2 }.map { $0.method }.first, "recoverSession")
        XCTAssertEqual(messages.filter { $0.request == 3 }.map { $0.method }.first, "recoverSession")
        XCTAssertEqual(messages.filter { $0.request == 3 && $0.method == "answerSdp" }.count, 2)
        XCTAssertEqual(messages.filter { $0.method == "setMediaPreferences" }.map { $0.request }, [0])
        XCTAssertEqual(events.errors, [])
        XCTAssertTrue(sut.isConnected)

        await sut.disconnect()
    }

    private static func hasSleeperDue(_ clock: ManualRecoveryClock, within seconds: TimeInterval) -> Bool {
        guard let next = clock.nextDeadline else {
            return false
        }
        return next <= clock.elapsed + seconds
    }
}
