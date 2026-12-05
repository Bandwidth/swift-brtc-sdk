import Foundation

/// Default BRTC WebSocket gateway URL.
private let defaultGatewayURL = "wss://gateway.pv.prod.global.aws.bandwidth.com/prod/gateway-service/api/v1/endpoints"

/// SDK version reported to the gateway.
private let sdkVersion = SDKVersion.current

/// Ping interval in seconds.
private let defaultPingInterval: TimeInterval = 60

/// How long a signaling `ping` request may go unanswered before the connection is treated as
/// lost, in seconds. Matches the JS SDK's reply timeout.
private let defaultPingReplyTimeout: TimeInterval = 45
/// The reply timeout for every JSON-RPC request (45 s, as in the JavaScript and Kotlin SDKs).
private let defaultRpcReplyTimeout: TimeInterval = 45

/// HTTP status of a completed WebSocket upgrade.
private let switchingProtocolsStatus = 101

/// How often buffered SDK logs are sent to the gateway while connected, in seconds.
private let defaultDiagnosticsFlushInterval: TimeInterval = 5 * 60

/// How long disconnect() waits for the final diagnostics batch to be written before closing the
/// socket anyway, in seconds.
private let diagnosticsSendTimeout: TimeInterval = 2

/// HTTP statuses on a rejected WebSocket handshake that will keep recurring for as long as the
/// underlying condition holds (e.g. a stale token, or another device holding the endpoint).
/// Callers should treat these as non-retryable rather than reconnecting.
private let fatalHandshakeStatusMessages: [Int: String] = [
    403: "Authentication error: Invalid token",
    409: "Endpoint already has an active connection from a different device",
]

/// Payload passed to the "close" event handler describing why the socket closed, when known.
struct WebSocketCloseInfo: Codable {
    /// HTTP status of a rejected upgrade handshake (e.g. 403, 409). Only set when the gateway
    /// refused the connection outright, before any WebSocket close frame could exist.
    let statusCode: Int?
    /// The WebSocket close code (e.g. 1000, 1001, 4409, 1011). nil means no close frame was ever
    /// received - the connection dropped abnormally (e.g. a network drop).
    let closeCode: Int?

    init(statusCode: Int? = nil, closeCode: Int? = nil) {
        self.statusCode = statusCode
        self.closeCode = closeCode
    }
}

/// Actor that manages the WebSocket connection and JSON-RPC signaling with the BRTC gateway.
actor SignalingClient {
    private let log = Logger.shared

    /// Factory that creates a WebSocket connection for a given URL and returns the socket plus
    /// an optional URLSession to invalidate on disconnect.
    private let webSocketFactory: (URL) -> (any WebSocketProtocol, URLSession?)

    // WebSocket state
    private var webSocket: (any WebSocketProtocol)?
    /// The current connection's number: one more at every connect. A request is written only on
    /// the connection it names (see `SignalingClientProtocol`).
    private var connectionNumber = 0
    private var urlSession: URLSession?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var diagnosticsTask: Task<Void, Never>?

    // SDK logs shipped to the gateway as "deviceDiagnostics"
    private let diagnostics: DiagnosticsBatcher
    private let diagnosticsFlushInterval: TimeInterval

    /// Sent as the `uniqueId` query param on every connect(). The gateway derives the device
    /// identity from it, so it never changes (every recovery connect included). BandwidthRTCClient
    /// builds a new SignalingClient after a session is torn down and passes its own id in; the
    /// default only covers a client used on its own, where it is still one id per client.
    private let uniqueId: String

    /// Seconds between signaling pings, and how long each may go unanswered. Overridable so
    /// tests do not have to wait a minute.
    private let pingInterval: TimeInterval
    private let pingReplyTimeout: TimeInterval
    /// How long any request may wait for its reply before it fails.
    private let rpcReplyTimeout: TimeInterval

    // JSON-RPC request/response correlation
    private var pendingRequests: [String: CheckedContinuation<AnyCodable?, Error>] = [:]
    private var nextRequestId: Int = 1

    // Event handlers for server notifications (sdpOffer, ready, established, etc.)
    private var eventHandlers: [String: @Sendable (Data) -> Void] = [:]

    // Connection state
    private(set) var isConnected = false

    // MARK: - Init

    init(
        webSocketFactory: @escaping (URL) -> (any WebSocketProtocol, URLSession?) = { url in
            let session = URLSession(configuration: .default)
            return (session.webSocketTask(with: url), session)
        },
        diagnosticsFlushInterval: TimeInterval = defaultDiagnosticsFlushInterval,
        diagnostics: DiagnosticsBatcher = DiagnosticsBatcher(),
        uniqueId: String = UUID().uuidString,
        pingInterval: TimeInterval = defaultPingInterval,
        pingReplyTimeout: TimeInterval = defaultPingReplyTimeout,
        rpcReplyTimeout: TimeInterval = defaultRpcReplyTimeout
    ) {
        self.pingInterval = pingInterval
        self.pingReplyTimeout = pingReplyTimeout
        self.rpcReplyTimeout = rpcReplyTimeout
        self.webSocketFactory = webSocketFactory
        self.diagnosticsFlushInterval = diagnosticsFlushInterval
        self.diagnostics = diagnostics
        self.uniqueId = uniqueId
    }

    deinit {
        receiveTask?.cancel()
        pingTask?.cancel()
        diagnosticsTask?.cancel()
    }

    // MARK: - Connection

    func connect(authParams: RtcAuthParams, options: RtcOptions?) async throws {
        try await connect(authParams: authParams, options: options, recoverAttempt: nil)
    }

    /// Opens the WebSocket. `recoverAttempt` is nil for the application's connect; for a recovery
    /// connect it is the session's attempt count, sent as `recover=<n>`, and the caller's first RPC
    /// on the socket must then be `recoverSession`.
    @discardableResult
    func connect(authParams: RtcAuthParams, options: RtcOptions?, recoverAttempt: Int?) async throws -> Int {
        guard !isConnected else { throw BandwidthRTCError.alreadyConnected }

        let baseURL = options?.websocketUrl ?? defaultGatewayURL

        guard var components = URLComponents(string: baseURL),
              components.scheme != nil,
              components.host != nil else {
            throw BandwidthRTCError.connectionFailed("Invalid gateway URL")
        }
        var queryItems = [
            URLQueryItem(name: "client", value: "ios"),
            URLQueryItem(name: "sdkVersion", value: sdkVersion),
            URLQueryItem(name: "uniqueId", value: uniqueId),
            URLQueryItem(name: "endpointToken", value: authParams.endpointToken),
        ]
        if let recoverAttempt {
            queryItems.append(URLQueryItem(name: "recover", value: String(recoverAttempt)))
        }
        components.queryItems = queryItems

        guard let url = components.url else {
            throw BandwidthRTCError.connectionFailed("Invalid gateway URL")
        }

        // From here on every SDK log line is buffered, so lines logged while offline still ship
        // once the socket is back.
        diagnostics.start()

        // Log lines are also sent to the gateway in the diagnostics batch, so the token is
        // replaced before the URL is logged.
        log.debug("Gateway URL: \(Self.redactingToken(in: components))")
        log.info("Connecting to \(url.host ?? "unknown")\(recoverAttempt.map { " (recovery attempt \($0))" } ?? "")")

        // Release anything left over from a previous session so a reconnect does not leak
        // receive/ping tasks or URLSessions.
        teardownTransport()

        let (ws, session) = webSocketFactory(url)
        ws.resume()

        self.urlSession = session
        self.webSocket = ws
        self.connectionNumber += 1
        self.isConnected = true

        // Start receiving messages
        startReceiveLoop()

        // Start ping keepalive
        startPingLoop()

        // Start periodic diagnostics flush
        startDiagnosticsLoop()

        log.debug("WebSocket connection initiated")
        return connectionNumber
    }

    func disconnect() async {
        log.info("Disconnecting")

        // Send leave notification (fire-and-forget)
        sendNotification(method: "leave", params: EmptyParams())
        log.debug("Leave notification sent")

        // The final batch has to be written before the socket closes
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        await flushDiagnostics()
        diagnostics.stop()
        diagnostics.discard()

        teardownTransport()
        isConnected = false

        // Fail any pending requests
        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: BandwidthRTCError.webSocketDisconnected)
        }
        pendingRequests.removeAll()
    }

    func currentConnectionNumber() -> Int {
        return connectionNumber
    }

    /// Drops the socket without telling the gateway anything: no `leave`, so the session can still
    /// be resumed by a recovery. Used when the connection is already considered lost (a failed peer,
    /// an abandoned recovery attempt). Pending requests fail; buffered diagnostics are kept for the
    /// next socket.
    func abandon() async {
        log.info("Dropping the WebSocket without leave")
        teardownTransport()
        isConnected = false
        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: BandwidthRTCError.webSocketDisconnected)
        }
        pendingRequests.removeAll()
    }

    /// Whether the current socket's upgrade has completed. A recovery attempt that has not got
    /// this far when the recovery window ends is abandoned; one that has is left to finish.
    /// See `SignalingClientProtocol.waitUntilCloseProcessed()`. An actor method runs only after the
    /// step in progress, so its call is the wait; there is nothing else to do.
    func waitUntilCloseProcessed() async {
    }

    func isSocketOpen() async -> Bool {
        guard let response = webSocket?.response as? HTTPURLResponse else {
            return false
        }
        return response.statusCode == switchingProtocolsStatus
    }

    /// The gateway URL as it may be logged: the endpoint token is replaced.
    static func redactingToken(in components: URLComponents) -> String {
        var redacted = components
        redacted.queryItems = components.queryItems?.map { item in
            guard item.name == "endpointToken" else {
                return item
            }
            return URLQueryItem(name: item.name, value: "<redacted>")
        }
        return redacted.string ?? "<unprintable URL>"
    }

    /// Cancel the receive/ping loops and release the socket and its URLSession.
    private func teardownTransport() {
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        diagnosticsTask?.cancel()
        diagnosticsTask = nil

        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
    }

    // MARK: - Event Handlers

    func onEvent(_ method: String, handler: @escaping @Sendable (Data) -> Void) async {
        eventHandlers[method] = handler
    }

    func removeEventHandler(_ method: String) async {
        eventHandlers.removeValue(forKey: method)
    }

    // MARK: - RPC Methods

    func setMediaPreferences(autoAccept: Bool = true, on connection: Int) async throws -> SetMediaPreferencesResult {
        let result = try await call(method: "setMediaPreferences", params: SetMediaPreferencesParams(autoAccept: autoAccept), on: connection)
        guard let result else {
            return SetMediaPreferencesResult(endpointId: nil, deviceId: nil, publishSdpOffer: nil, subscribeSdpOffer: nil)
        }
        return try result.decode(SetMediaPreferencesResult.self)
    }

    func recoverSession(params: RecoverSessionParams, on connection: Int) async throws -> RecoverSessionResult {
        let result = try await call(method: "recoverSession", params: params, on: connection)
        guard let result else {
            throw BandwidthRTCError.sdpNegotiationFailed("No result from recoverSession")
        }
        return try result.decode(RecoverSessionResult.self)
    }

    func offerSdp(sdpOffer: String, peerType: String, on connection: Int) async throws -> OfferSdpResult {
        let params = OfferSdpParams(sdpOffer: sdpOffer, peerType: peerType)
        let result = try await call(method: "offerSdp", params: params, on: connection)
        guard let result else {
            throw BandwidthRTCError.sdpNegotiationFailed("No result from offerSdp")
        }
        return try result.decode(OfferSdpResult.self)
    }

    func answerSdp(sdpAnswer: String, peerType: String, on connection: Int) async throws {
        let params = AnswerSdpParams(peerType: peerType, sdpAnswer: sdpAnswer)
        _ = try await call(method: "answerSdp", params: params, on: connection)
    }

    func requestOutboundConnection(id: String, type: EndpointType, on connection: Int) async throws -> OutboundConnectionResult {
        let params = RequestOutboundConnectionParams(id: id, type: type)
        let result = try await call(method: "requestOutboundConnection", params: params, on: connection)
        guard let result else {
            return OutboundConnectionResult(accepted: false)
        }
        return try result.decode(OutboundConnectionResult.self)
    }

    func hangupConnection(endpoint: String, type: EndpointType, on connection: Int) async throws -> HangupResult {
        let params = HangupConnectionParams(endpoint: endpoint, type: type)
        let result = try await call(method: "hangupConnection", params: params, on: connection)
        guard let result else {
            return HangupResult(result: nil)
        }
        // When hanging up a ringing call, the server may return a bare string
        // (e.g. "bye") instead of an object like {"result": "bye"}.
        if let stringResult = result.value as? String {
            return HangupResult(result: stringResult)
        }
        return try result.decode(HangupResult.self)
    }

    func acceptStream(on connection: Int) async throws {
        _ = try await call(method: "acceptStream", params: EmptyParams(), on: connection)
    }

    func declineStream(on connection: Int) async throws {
        _ = try await call(method: "declineStream", params: EmptyParams(), on: connection)
    }

    // MARK: - Private: JSON-RPC Call/Notify

    private func call<P: Encodable>(method: String, params: P, on connection: Int) async throws -> AnyCodable? {
        guard let webSocket, isConnected else {
            throw BandwidthRTCError.notConnected
        }
        // A request is written only on the connection it names: after that connection is lost it
        // fails with notConnected and is never sent, on a recovery's connection or later
        guard connection == connectionNumber else {
            log.info("RPC \(method) refused: it belongs to connection \(connection), the current one is \(connectionNumber)")
            throw BandwidthRTCError.notConnected
        }

        let id = generateRequestId()
        let request = JsonRpcRequest(id: id, method: method, params: params)
        let data = try JSONEncoder().encode(request)
        let message = String(data: data, encoding: .utf8)!

        log.debug("RPC call: \(method) id=\(id)")

        let replyTimeout = rpcReplyTimeout
        return try await withCheckedThrowingContinuation { continuation in
            pendingRequests[id] = continuation

            webSocket.send(.string(message)) { [weak self] error in
                if let error {
                    Task { [weak self] in
                        await self?.handleSendError(error, requestId: id, method: method, from: webSocket)
                    }
                }
            }
            // Every request has a bounded wait: one that is not answered within the reply
            // timeout fails (a no-op if the reply, or a socket failure, came first)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(replyTimeout * 1_000_000_000))
                await self?.failPendingRequest(
                    id: id,
                    error: BandwidthRTCError.signalingError("No reply to \(method) within \(Int(replyTimeout))s")
                )
            }
        }
    }

    /// Sends a notification (no id, no reply). `completion` runs once the write finishes, with the
    /// error if it failed or the notification could not be sent at all.
    private func sendNotification<P: Encodable>(
        method: String,
        params: P,
        completion: (@Sendable (Error?) -> Void)? = nil
    ) {
        guard let webSocket, isConnected else {
            completion?(BandwidthRTCError.notConnected)
            return
        }

        let notification = JsonRpcNotification(method: method, params: params)
        guard let data = try? JSONEncoder().encode(notification),
              let message = String(data: data, encoding: .utf8) else {
            completion?(BandwidthRTCError.rpcError(code: -32700, message: "Failed to encode \(method)"))
            return
        }

        log.debug("RPC notify: \(method)")
        webSocket.send(.string(message)) { error in completion?(error) }
    }

    private func generateRequestId() -> String {
        let id = nextRequestId
        nextRequestId += 1
        return String(id)
    }

    private func failPendingRequest(id: String, error: Error) {
        if let continuation = pendingRequests.removeValue(forKey: id) {
            continuation.resume(throwing: error)
        }
    }

    /// A request's write failed: the socket can no longer carry the session. The request fails
    /// with `notConnected`, the SDK's signal to an application action that the connection is
    /// gone and the action can be made again once the session is back; only the setup's
    /// setMediaPreferences keeps the write's own error, which connect() throws as it always has.
    /// In the same step the socket is handled as closed (`handleReceiveError`: the other pending
    /// requests fail and the close is reported, with the socket's close code if it has one). So a
    /// caller that judges the failed request after a call into this client finds the loss already
    /// decided, as for a close the receive loop reports. A socket a newer connect() has replaced
    /// is not handled as closed.
    private func handleSendError(_ error: Error, requestId id: String, method: String, from socket: any WebSocketProtocol) {
        failPendingRequest(id: id, error: method == "setMediaPreferences" ? error : BandwidthRTCError.notConnected)
        guard socket === webSocket else {
            return
        }
        log.error("WebSocket write failed: \(error.localizedDescription)")
        handleReceiveError(error, from: socket)
    }

    // MARK: - Private: WebSocket Receive Loop

    private func startReceiveLoop() {
        receiveTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                guard let ws = await self.webSocket else { break }
                do {
                    let message = try await ws.receive()
                    await self.handleMessage(message, from: ws)
                } catch {
                    // Pass the socket this specific receive() call was watching, not whatever
                    // self.webSocket happens to be by the time this catch runs - a stale loop
                    // whose old socket only just finished tearing down can otherwise land here
                    // after a newer connect() has already replaced it with a healthy one.
                    await self.handleReceiveError(error, from: ws)
                    break
                }
            }
        }
    }

    private func handleMessage(_ message: URLSessionWebSocketTask.Message, from socket: any WebSocketProtocol) {
        // A message read from a socket a newer connect() has replaced belongs to a connection that
        // is gone: it is not delivered as if it came from the current one
        guard socket === webSocket else {
            log.debug("Ignoring a message from a WebSocket a newer connect() already replaced")
            return
        }
        let data: Data
        switch message {
        case .string(let text):
            guard let textData = text.data(using: .utf8) else { return }
            data = textData
        case .data(let binaryData):
            log.debug("Received binary WebSocket message (\(binaryData.count) bytes)")
            data = binaryData
        @unknown default:
            return
        }

        let rawString = String(data: data, encoding: .utf8) ?? "?"
        log.debug("WS received: \(String(rawString.prefix(200)))")

        guard let incoming = try? JSONDecoder().decode(JsonRpcIncoming.self, from: data) else {
            log.warn("Failed to decode incoming JSON-RPC message")
            return
        }

        if incoming.isResponse {
            handleResponse(incoming)
        } else if incoming.isNotification {
            handleNotification(incoming, rawData: data)
        }
    }

    private func handleResponse(_ response: JsonRpcIncoming) {
        guard let id = response.id else { return }

        guard let continuation = pendingRequests.removeValue(forKey: id) else {
            log.warn("Received response for unknown request id=\(id)")
            return
        }

        if let error = response.error {
            log.error("RPC error id=\(id): \(error.message)")
            if error.code == 403 || error.message.lowercased().contains("invalid token") {
                continuation.resume(throwing: BandwidthRTCError.invalidToken)
            } else {
                continuation.resume(throwing: BandwidthRTCError.rpcError(code: error.code, message: error.message))
            }
        } else {
            log.debug("RPC response id=\(id)")
            continuation.resume(returning: response.result)
        }
    }

    private func handleNotification(_ notification: JsonRpcIncoming, rawData: Data) {
        guard let method = notification.method else { return }
        log.debug("Server notification: \(method)")

        // Extract the params portion and re-encode for the handler. The handler runs with the
        // number of the connection the notification arrived on (`deliveringConnection`).
        if let registered = eventHandlers[method] {
            let connection = connectionNumber
            let handler: (Data) -> Void = { data in
                SignalingRequestOrigin.$deliveringConnection.withValue(connection) {
                    registered(data)
                }
            }
            if let params = notification.params {
                if let paramsData = try? JSONSerialization.data(withJSONObject: params.value) {
                    handler(paramsData)
                } else {
                    log.warn("Failed to re-encode params for \(method)")
                    handler(Data())
                }
            } else {
                log.debug("Notification \(method) has no params")
                handler(Data())
            }
        } else {
            log.warn("No handler registered for notification: \(method)")
        }
    }

    private func handleReceiveError(_ error: Error, from socket: any WebSocketProtocol) {
        guard socket === webSocket else {
            log.debug("Ignoring receive error from a WebSocket a newer connect() already replaced")
            return
        }
        let statusCode = (socket.response as? HTTPURLResponse)?.statusCode
        // `.invalid` means no close frame was ever received (e.g. the connection dropped
        // abnormally over a network loss) rather than a deliberate close by either side - treat
        // it as "no code known", the same as a code this SDK doesn't recognize.
        let closeCode: Int? = socket.closeCode == .invalid ? nil : socket.closeCode.rawValue
        if let statusCode, let fatalMessage = fatalHandshakeStatusMessages[statusCode] {
            log.error(fatalMessage)
        } else {
            log.error("WebSocket receive error: \(error.localizedDescription) (closeCode=\(closeCode.map(String.init) ?? "none"))")
        }
        let wasConnected = isConnected
        isConnected = false

        // Fail all pending requests
        for (_, continuation) in pendingRequests {
            continuation.resume(throwing: BandwidthRTCError.webSocketDisconnected)
        }
        pendingRequests.removeAll()

        if wasConnected {
            // Notify disconnect handler with the classified close reason, if known. The reconnect
            // loop reads this to decide whether the gateway's refusal is worth retrying at all.
            if let handler = eventHandlers["close"] {
                let closeInfo = WebSocketCloseInfo(statusCode: statusCode, closeCode: closeCode)
                handler((try? JSONEncoder().encode(closeInfo)) ?? Data())
            }
        }
    }

    // MARK: - Private: Ping Keepalive

    private func startPingLoop() {
        let interval = pingInterval
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { break }
                await self.pingAndAwaitReply()
            }
        }
    }

    /// Sends `ping` as a request and waits up to `pingReplyTimeout` for any reply. Any answer,
    /// including an RPC error, proves the gateway is reachable. With no answer in time the socket
    /// is cancelled, which surfaces through the receive loop as an ordinary close, so the caller
    /// handles it like any other lost connection.
    private func pingAndAwaitReply() async {
        guard let socket = webSocket, isConnected else {
            return
        }
        let replied = PingReplyFlag()
        // This connection's: a ping that only gets to run after a newer connect() is not written
        // on the newer connection
        let connection = connectionNumber
        Task { [weak self] in
            // Any answer counts, an RPC error included; a request that failed without an answer
            // (the reply timeout, a dropped socket) does not
            do {
                _ = try await self?.call(method: "ping", params: EmptyParams(), on: connection)
                replied.set()
            } catch BandwidthRTCError.rpcError {
                replied.set()
            } catch {
                return
            }
        }
        log.debug("Ping sent")
        try? await Task.sleep(nanoseconds: UInt64(pingReplyTimeout * 1_000_000_000))
        guard !Task.isCancelled, !replied.isSet, socket === webSocket, isConnected else {
            return
        }
        log.warn("No reply to ping within \(Int(pingReplyTimeout))s - treating the connection as lost")
        socket.cancel(with: .goingAway, reason: nil)
    }

    // MARK: - Private: Diagnostics

    private func startDiagnosticsLoop() {
        let intervalNanoseconds = UInt64(diagnosticsFlushInterval * 1_000_000_000)
        // The loop belongs to this connection: a flush that only gets to run after a newer
        // connect() does not write on the newer connection (the newer one has its own loop)
        let connection = connectionNumber
        diagnosticsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
                guard !Task.isCancelled, let self else { break }
                await self.flushDiagnostics(onlyOn: connection)
            }
        }
    }

    /// Sends the buffered logs as a `deviceDiagnostics` notification and waits for the write. Skips
    /// an empty batch, and leaves the buffer alone while there is no socket to send it on. A failed
    /// send is logged and its batch dropped; that log only lands in the buffer for the next flush,
    /// so a failure can never trigger another send.
    private func flushDiagnostics(onlyOn connection: Int? = nil) async {
        guard isConnected, webSocket != nil else { return }
        if let connection, connection != connectionNumber {
            return
        }
        let logs = diagnostics.drain()
        guard !logs.isEmpty else { return }

        let log = self.log
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = DiagnosticsSendGate(continuation)
            sendNotification(method: "deviceDiagnostics", params: DeviceDiagnosticsParams(logs: logs)) { error in
                if let error {
                    log.error("Error sending diagnostics: \(error.localizedDescription)")
                }
                once.resume()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + diagnosticsSendTimeout) { once.resume() }
        }
    }
}

/// Set once a ping has been answered (or has failed outright); read by the ping timeout check.
private final class PingReplyFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Resumes a continuation at most once, whichever of two racing callers gets there first.
private final class DiagnosticsSendGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}
