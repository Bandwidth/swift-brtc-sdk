import XCTest
@testable import BandwidthRTC

/// The gateway derives the device identity from the `uniqueId` query param, so it must stay the
/// same for every connect() of one BandwidthRTCClient (including recovery connects); otherwise the
/// gateway sees each reconnect as a different device and rejects it with 409 while the previous
/// device is still connected. It never changes for the life of the instance, whatever happens to
/// the connection (Recovery/RecoveryIdentityTests).
final class UniqueIdTests: XCTestCase {

    private let authParams = RtcAuthParams(endpointToken: "test-token-abc")

    /// Thread-safe collector for the URLs the websocket factory is asked to open.
    private final class URLRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []

        func record(_ url: URL) {
            lock.lock()
            urls.append(url)
            lock.unlock()
        }

        var all: [URL] {
            lock.lock()
            defer { lock.unlock() }
            return urls
        }
    }

    private func uniqueId(in url: URL) -> String? {
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "uniqueId" })?.value
    }

    /// Starts connect() and waits until the signaling layer has asked for a websocket. The
    /// handshake never completes (the mock socket stays silent), so the caller ends it with
    /// disconnect(), which fails the pending setMediaPreferences request and lets the task finish.
    /// The wait polls for the websocket request rather than sleeping a fixed time; the request is
    /// made at the start of connect(), so the poll normally ends on its first check.
    private func startConnect(_ client: BandwidthRTCClient, recorder: URLRecorder, expectedCount: Int) async throws -> Task<Void, Never> {
        let authParams = self.authParams
        let task = Task {
            _ = try? await client.connect(authParams: authParams)
        }
        for _ in 0..<100 {
            if recorder.all.count >= expectedCount {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return task
    }

    private func makeClient(recorder: URLRecorder) -> BandwidthRTCClient {
        let client = BandwidthRTCClient(
            signaling: nil,
            peerConnectionManager: MockPeerConnectionManager()
        )
        client.webSocketFactory = { url in
            recorder.record(url)
            return (MockWebSocket(), nil)
        }
        return client
    }

    func testSameClientReusesUniqueIdAcrossConnects() async throws {
        let recorder = URLRecorder()
        let client = makeClient(recorder: recorder)

        let first = try await startConnect(client, recorder: recorder, expectedCount: 1)
        await client.disconnect()
        // Let the first connect() finish failing before the second one starts
        await first.value

        // disconnect() drops the peer connection manager; re-inject the mock so the second
        // connect() does not build a real WebRTC stack.
        client.peerConnectionManager = MockPeerConnectionManager()
        let second = try await startConnect(client, recorder: recorder, expectedCount: 2)
        await client.disconnect()
        await second.value

        let urls = recorder.all
        XCTAssertEqual(urls.count, 2, "Expected two websocket opens, got \(urls.count)")
        guard urls.count == 2 else {
            return
        }
        let id1 = uniqueId(in: urls[0])
        let id2 = uniqueId(in: urls[1])
        XCTAssertNotNil(id1)
        XCTAssertEqual(id1, id2, "uniqueId must be stable across connect() calls on one client")
    }

    func testDifferentClientsGetDifferentUniqueIds() async throws {
        let recorderA = URLRecorder()
        let recorderB = URLRecorder()
        let clientA = makeClient(recorder: recorderA)
        let clientB = makeClient(recorder: recorderB)

        let taskA = try await startConnect(clientA, recorder: recorderA, expectedCount: 1)
        let taskB = try await startConnect(clientB, recorder: recorderB, expectedCount: 1)
        await clientA.disconnect()
        await clientB.disconnect()
        await taskA.value
        await taskB.value

        guard let urlA = recorderA.all.first, let urlB = recorderB.all.first else {
            XCTFail("Both clients should have opened a websocket")
            return
        }
        let idA = uniqueId(in: urlA)
        let idB = uniqueId(in: urlB)
        XCTAssertNotNil(idA)
        XCTAssertNotNil(idB)
        XCTAssertNotEqual(idA, idB, "Separate client instances must not share a uniqueId")
    }
}
