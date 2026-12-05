import XCTest
@testable import BandwidthRTC

final class SignalingClientTests: XCTestCase {

    private let validAuthParams = RtcAuthParams(endpointToken: "test-token-abc")

    // MARK: - Connection — URL Building

    func testConnectBuildsCorrectURL() async throws {
        var capturedURL: URL?
        let mockWS = MockWebSocket()
        let sut = SignalingClient { url in
            capturedURL = url
            return (mockWS, nil)
        }

        // connect() will block on the receive loop; cancel the task after triggering the URL capture
        let task = Task {
            try await sut.connect(authParams: self.validAuthParams, options: nil)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        guard let url = capturedURL else {
            XCTFail("webSocketFactory was not called")
            return
        }

        let query = url.query ?? ""
        XCTAssertTrue(query.contains("endpointToken=test-token-abc"), "Query missing endpointToken: \(query)")
        XCTAssertTrue(query.contains("client=ios"), "Query missing client=ios: \(query)")
        XCTAssertTrue(query.contains("sdkVersion="), "Query missing sdkVersion: \(query)")
    }

    func testConnectSetsIsConnected() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let task = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        let connected = await sut.isConnected
        XCTAssertTrue(connected)
    }

    func testConnectThrowsIfAlreadyConnected() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        // First connect
        let task = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        // Second connect — should throw
        await XCTAssertThrowsErrorAsync(
            try await sut.connect(authParams: self.validAuthParams, options: nil)
        ) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .alreadyConnected)
        }
    }

    func testConnectThrowsOnInvalidGatewayURL() async {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let badOptions = RtcOptions(websocketUrl: ":::invalid:::")
        await XCTAssertThrowsErrorAsync(
            try await sut.connect(authParams: self.validAuthParams, options: badOptions)
        ) { error in
            guard case .connectionFailed = error as? BandwidthRTCError else {
                XCTFail("Expected connectionFailed, got \(error)")
                return
            }
        }
    }

    // MARK: - Connection — uniqueId

    private func uniqueIdOf(_ url: URL) -> String? {
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "uniqueId" })?.value
    }

    func testUniqueIdIsStableAcrossConnectsOnSameClient() async throws {
        var capturedURLs: [URL] = []
        let sut = SignalingClient { url in
            capturedURLs.append(url)
            return (MockWebSocket(), nil)
        }

        try await sut.connect(authParams: validAuthParams, options: nil)
        await sut.disconnect()
        try await sut.connect(authParams: validAuthParams, options: nil)
        await sut.disconnect()

        XCTAssertEqual(capturedURLs.count, 2)
        guard capturedURLs.count == 2 else {
            return
        }
        XCTAssertNotNil(uniqueIdOf(capturedURLs[0]))
        XCTAssertEqual(
            uniqueIdOf(capturedURLs[0]),
            uniqueIdOf(capturedURLs[1]),
            "uniqueId must be reused on every connect of the same client"
        )
    }

    func testUniqueIdPassedToInitIsUsedByEveryClient() async throws {
        var capturedURLs: [URL] = []
        let factory: (URL) -> (any WebSocketProtocol, URLSession?) = { url in
            capturedURLs.append(url)
            return (MockWebSocket(), nil)
        }

        // BandwidthRTCClient builds a fresh SignalingClient per session, handing each the same id
        let first = SignalingClient(webSocketFactory: factory, uniqueId: "instance-id")
        try await first.connect(authParams: validAuthParams, options: nil)
        await first.disconnect()
        let second = SignalingClient(webSocketFactory: factory, uniqueId: "instance-id")
        try await second.connect(authParams: validAuthParams, options: nil)
        await second.disconnect()

        XCTAssertEqual(capturedURLs.compactMap { uniqueIdOf($0) }, ["instance-id", "instance-id"])
    }

    // MARK: - Disconnect

    func testDisconnectSetsNotConnected() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let task = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        await sut.disconnect()
        let connected = await sut.isConnected
        XCTAssertFalse(connected)
    }

    func testDisconnectFailsPendingRequests() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        // Connect
        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        // Start an RPC call that will block waiting for a response
        let rpcTask = Task<SetMediaPreferencesResult?, Never> {
            try? await sut.setMediaPreferences(on: sut.currentConnectionNumber())
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        // Disconnect should fail pending requests
        await sut.disconnect()
        let result = await rpcTask.value
        // result is nil because the continuation threw
        XCTAssertNil(result)
    }

    // MARK: - RPC Error Routing

    func testRpcErrorCode403ThrowsInvalidToken() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        // Launch RPC call
        let rpcTask = Task {
            try await sut.setMediaPreferences(on: sut.currentConnectionNumber())
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        // Deliver a 403 error response for request id "1"
        let errorJson = """
        {"jsonrpc":"2.0","id":"1","error":{"code":403,"message":"Unauthorized"}}
        """.data(using: .utf8)!
        mockWS.enqueue(.data(errorJson))

        await XCTAssertThrowsErrorAsync(try await rpcTask.value) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .invalidToken)
        }
    }

    func testRpcErrorWithInvalidTokenMessageThrowsInvalidToken() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        let rpcTask = Task { try await sut.setMediaPreferences(on: sut.currentConnectionNumber()) }
        try await Task.sleep(nanoseconds: 20_000_000)

        let errorJson = """
        {"jsonrpc":"2.0","id":"1","error":{"code":401,"message":"invalid token provided"}}
        """.data(using: .utf8)!
        mockWS.enqueue(.data(errorJson))

        await XCTAssertThrowsErrorAsync(try await rpcTask.value) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .invalidToken)
        }
    }

    func testRpcGenericErrorThrowsRpcError() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        let rpcTask = Task { try await sut.setMediaPreferences(on: sut.currentConnectionNumber()) }
        try await Task.sleep(nanoseconds: 20_000_000)

        let errorJson = """
        {"jsonrpc":"2.0","id":"1","error":{"code":500,"message":"Internal server error"}}
        """.data(using: .utf8)!
        mockWS.enqueue(.data(errorJson))

        await XCTAssertThrowsErrorAsync(try await rpcTask.value) { error in
            guard case .rpcError(let code, let message) = error as? BandwidthRTCError else {
                XCTFail("Expected rpcError")
                return
            }
            XCTAssertEqual(code, 500)
            XCTAssertEqual(message, "Internal server error")
        }
    }

    func testCallThrowsWhenNotConnected() async {
        let sut = SignalingClient { _ in (MockWebSocket(), nil) }
        await XCTAssertThrowsErrorAsync(try await sut.setMediaPreferences(on: sut.currentConnectionNumber())) { error in
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected)
        }
    }

    func testUnknownRequestIdIgnored() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        // Response for unknown request id — should not crash
        let unknownResponse = """
        {"jsonrpc":"2.0","id":"999","result":{}}
        """.data(using: .utf8)!
        mockWS.enqueue(.string(String(data: unknownResponse, encoding: .utf8)!))
        try await Task.sleep(nanoseconds: 50_000_000)
        // No crash = pass
    }

    // MARK: - Event Handling

    func testOnEventHandlerCalledForNotification() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        var receivedData: Data?
        await sut.onEvent("ready") { data in receivedData = data }

        let notification = """
        {"jsonrpc":"2.0","method":"ready","params":{"endpointId":"ep-1"}}
        """.data(using: .utf8)!
        mockWS.enqueue(.string(String(data: notification, encoding: .utf8)!))
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertNotNil(receivedData)
    }

    func testRemoveEventHandlerPreventsCallback() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        var callCount = 0
        await sut.onEvent("ready") { _ in callCount += 1 }
        await sut.removeEventHandler("ready")

        let notification = """
        {"jsonrpc":"2.0","method":"ready","params":{}}
        """.data(using: .utf8)!
        mockWS.enqueue(.string(String(data: notification, encoding: .utf8)!))
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(callCount, 0)
    }

    func testCloseEventOnReceiveError() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        let closeExpectation = expectation(description: "close event fired")
        await sut.onEvent("close") { _ in closeExpectation.fulfill() }

        // Inject a receive error to simulate WebSocket drop
        mockWS.enqueueError(URLError(.networkConnectionLost))
        // The error is queued regardless of when the receive loop actually starts, so this only
        // needs to be generous enough for a loaded CI runner to schedule that loop at all - not
        // a measure of how long the loop itself takes to run.
        await fulfillment(of: [closeExpectation], timeout: 10.0)

        let connected = await sut.isConnected
        XCTAssertFalse(connected)
    }

    func testCloseEventCarriesStatusCodeOnRejectedHandshake() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        // Another device already holds this endpoint — gateway rejects the handshake with 409.
        mockWS.response = HTTPURLResponse(url: URL(string: "wss://example.com")!, statusCode: 409, httpVersion: nil, headerFields: nil)

        let closeExpectation = expectation(description: "close event fired")
        var receivedData: Data?
        await sut.onEvent("close") { data in
            receivedData = data
            closeExpectation.fulfill()
        }

        mockWS.enqueueError(URLError(.badServerResponse))
        await fulfillment(of: [closeExpectation], timeout: 2.0)

        let closeInfo = try JSONDecoder().decode(WebSocketCloseInfo.self, from: receivedData ?? Data())
        XCTAssertEqual(closeInfo.statusCode, 409)
    }

    func testCloseEventCarriesCloseCodeFromSocket() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        // The gateway sent a close frame with code 1001 (Going Away) before the socket died.
        mockWS.closeCode = .goingAway

        let closeExpectation = expectation(description: "close event fired")
        var receivedData: Data?
        await sut.onEvent("close") { data in
            receivedData = data
            closeExpectation.fulfill()
        }

        mockWS.enqueueError(URLError(.networkConnectionLost))
        await fulfillment(of: [closeExpectation], timeout: 2.0)

        let closeInfo = try JSONDecoder().decode(WebSocketCloseInfo.self, from: receivedData ?? Data())
        XCTAssertEqual(closeInfo.closeCode, 1001)
    }

    func testCloseEventReportsNoCloseCodeOnAbnormalClosure() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }

        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()

        // No close frame was ever received (e.g. a raw network drop) - `.invalid` is the default.
        XCTAssertEqual(mockWS.closeCode, .invalid)

        let closeExpectation = expectation(description: "close event fired")
        var receivedData: Data?
        await sut.onEvent("close") { data in
            receivedData = data
            closeExpectation.fulfill()
        }

        mockWS.enqueueError(URLError(.networkConnectionLost))
        await fulfillment(of: [closeExpectation], timeout: 2.0)

        let closeInfo = try JSONDecoder().decode(WebSocketCloseInfo.self, from: receivedData ?? Data())
        XCTAssertNil(closeInfo.closeCode)
    }

    // MARK: - Application requests in flight across a loss (R-117 f)

    /// An application action's request is tied to the connection it started on: after the
    /// client has connected again (a recovery connect), it is refused with `notConnected` and
    /// nothing is written, also when it reaches the client much later. A request that started on
    /// the current connection is written.
    func test_R117f_applicationRequestFromAnEarlierConnectionIsNeverWritten() async throws {
        // Each connect gets its own socket, so the second connection is open when the request
        // from the first one arrives: only the connection it names can refuse it
        let sockets = LockedBox<[MockWebSocket]>([])
        let sut = SignalingClient { _ in
            let socket = MockWebSocket()
            sockets.value.append(socket)
            return (socket, nil)
        }
        let first = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        first.cancel()
        let startedOn = await sut.currentConnectionNumber()

        await sut.abandon()
        let second = Task { try await sut.connect(authParams: self.validAuthParams, options: nil, recoverAttempt: 2) }
        try await Task.sleep(nanoseconds: 50_000_000)
        second.cancel()
        let current = await sut.currentConnectionNumber()
        XCTAssertNotEqual(startedOn, current, "each connect is a new connection")
        XCTAssertEqual(sockets.value.count, 2, "a socket per connect")
        let secondOpen = await sut.isConnected
        XCTAssertTrue(secondOpen, "the second connection is open")

        let refused = LockedBox<Error?>(nil)
        let stale = Task {
            do {
                _ = try await sut.offerSdp(sdpOffer: "stale-offer", peerType: "publish", on: startedOn)
            } catch {
                refused.value = error
            }
        }
        await waitFor("the request from the earlier connection settled") { refused.value != nil }
        XCTAssertEqual(refused.value as? BandwidthRTCError, .notConnected)
        for (index, socket) in sockets.value.enumerated() {
            XCTAssertFalse(socket.sentStrings().contains(where: { $0.contains("stale-offer") }), "nothing written on socket \(index + 1)")
        }

        await sut.abandon()
        _ = await stale.value
    }

    /// A request marked with the connection it is made on is written.
    func test_R117f_applicationRequestOnTheConnectionItStartedOnIsWritten() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }
        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()
        let current = await sut.currentConnectionNumber()

        let appTask = Task {
            _ = try? await sut.offerSdp(sdpOffer: "app-offer", peerType: "publish", on: current)
        }
        await waitFor("the application request written") { mockWS.sentStrings().contains(where: { $0.contains("app-offer") }) }
        await sut.abandon()
        _ = await appTask.value
    }

    /// A server notification is delivered with the number of the connection it arrived on, so a
    /// handler can bind its answer to that connection (R-100, R-117 f).
    func test_R100_R117f_notificationIsDeliveredWithTheConnectionItArrivedOn() async throws {
        let mockWS = MockWebSocket()
        let sut = SignalingClient { _ in (mockWS, nil) }
        let seen = LockedBox<Int?>(nil)
        let delivered = LockedBox(false)
        await sut.onEvent("sdpOffer") { _ in
            seen.value = SignalingRequestOrigin.deliveringConnection
            delivered.value = true
        }
        let connectTask = Task { try await sut.connect(authParams: self.validAuthParams, options: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        connectTask.cancel()
        let current = await sut.currentConnectionNumber()

        mockWS.enqueue(.string(#"{"jsonrpc":"2.0","method":"sdpOffer","params":{"peerType":"subscribe","sdpOffer":"v=0","sdpRevision":2}}"#))
        await waitFor("the notification delivered") { delivered.value }

        XCTAssertEqual(seen.value, current, "delivered with the connection it arrived on")
        await sut.abandon()
    }
}
