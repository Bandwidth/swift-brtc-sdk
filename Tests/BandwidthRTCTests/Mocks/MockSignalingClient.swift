import Foundation
@testable import BandwidthRTC

/// Mock SignalingClient for testing BandwidthRTC without real network connections.
/// Implemented as a class (not actor) so tests can configure it without `await`.
final class MockSignalingClient: @unchecked Sendable, SignalingClientProtocol {

    private let lock = NSLock()

    // MARK: - Configuration (set before calling connect)

    var shouldThrowOnConnect: Error? = nil
    var shouldThrowOnSetMediaPreferences: Error? = nil
    var shouldThrowOnOfferSdp: Error? = nil
    var shouldThrowOnAnswerSdp: Error? = nil
    var shouldThrowOnRequestOutbound: Error? = nil
    var shouldThrowOnHangup: Error? = nil
    var shouldThrowOnAcceptStream: Error? = nil
    var shouldThrowOnDeclineStream: Error? = nil

    var setMediaPreferencesResult = SetMediaPreferencesResult(
        endpointId: "mock-endpoint",
        deviceId: "mock-device",
        publishSdpOffer: nil,
        subscribeSdpOffer: nil
    )
    var offerSdpResult = OfferSdpResult(sdpAnswer: "mock-sdp-answer")
    /// The gateway's `ready` for the session, delivered as setMediaPreferences answers (just
    /// before its result returns). nil: no `ready` comes by itself; the test triggers it.
    var readyAfterSetup: Data? = Data("{}".utf8)
    var requestOutboundResult = OutboundConnectionResult(accepted: true)
    var hangupResult = HangupResult(result: "ok")

    // MARK: - Concurrency support

    /// Optional delay (in milliseconds) to simulate network latency on connect.
    var connectDelayMs: UInt64 = 0
    /// Optional delay (in milliseconds) to simulate network latency on offerSdp.
    var offerSdpDelayMs: UInt64 = 0
    /// Optional delay (in milliseconds) to simulate network latency on setMediaPreferences.
    var setMediaPreferencesDelayMs: UInt64 = 0

    // MARK: - Captured calls

    // Every record below is written by the mock's methods while they hold `lock`, often on the
    // SDK's recovery task, and read by tests from their own task while it runs (polled in
    // waits). Reading an array while another thread appends to it is a data race that can crash
    // the test process, so each record has private storage and a getter that takes `lock`.
    // `lock` is an NSLock and not recursive: inside this mock, while `lock` is held, use the
    // storage names (`...Storage`) and never these getters.

    private var connectCalledCountStorage: Int = 0
    private var disconnectCalledCountStorage: Int = 0
    private var answerSdpCallsStorage: [(sdpAnswer: String, peerType: String)] = []
    private var offerSdpCallCountStorage: Int = 0
    private var registeredEventsStorage: [String] = []
    private var removedEventsStorage: [String] = []
    private var requestOutboundCallsStorage: [(id: String, type: EndpointType)] = []
    private var hangupCallsStorage: [(endpoint: String, type: EndpointType)] = []
    private var connectRecoverAttemptsStorage: [Int?] = []
    private var abandonCalledCountStorage: Int = 0
    private var recoverSessionCallsStorage: [RecoverSessionParams] = []
    private var setMediaPreferencesCallCountStorage: Int = 0
    private var acceptStreamCallCountStorage: Int = 0
    private var declineStreamCallCountStorage: Int = 0
    private var setMediaPreferencesAutoAcceptArgsStorage: [Bool] = []
    private var isSocketOpenCallCountStorage: Int = 0

    var connectCalledCount: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return connectCalledCountStorage
    }

    var disconnectCalledCount: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return disconnectCalledCountStorage
    }

    var answerSdpCalls: [(sdpAnswer: String, peerType: String)] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return answerSdpCallsStorage
    }

    var offerSdpCallCount: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return offerSdpCallCountStorage
    }

    var registeredEvents: [String] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return registeredEventsStorage
    }

    var removedEvents: [String] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return removedEventsStorage
    }

    var requestOutboundCalls: [(id: String, type: EndpointType)] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return requestOutboundCallsStorage
    }

    var hangupCalls: [(endpoint: String, type: EndpointType)] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return hangupCallsStorage
    }

    /// The `recoverAttempt` of every connect, in order: nil for the application's connect.
    var connectRecoverAttempts: [Int?] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return connectRecoverAttemptsStorage
    }

    var abandonCalledCount: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return abandonCalledCountStorage
    }

    var recoverSessionCalls: [RecoverSessionParams] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return recoverSessionCallsStorage
    }

    var setMediaPreferencesCallCount: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return setMediaPreferencesCallCountStorage
    }

    var acceptStreamCallCount: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return acceptStreamCallCountStorage
    }

    var declineStreamCallCount: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return declineStreamCallCountStorage
    }

    /// The `autoAccept` of every setMediaPreferences, in order.
    var setMediaPreferencesAutoAcceptArgs: [Bool] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return setMediaPreferencesAutoAcceptArgsStorage
    }

    var isSocketOpenCallCount: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return isSocketOpenCallCountStorage
    }

    /// Called with a short name for every protocol call as it happens ("connect(nil)",
    /// "connect(2)", "recoverSession(2)", "setMediaPreferences", "answerSdp(publish)",
    /// "offerSdp(publish)", "abandon", "disconnect", "hangupConnection", "acceptStream",
    /// "declineStream", "requestOutboundConnection"), so a test can check the order of calls
    /// against the SDK's own callbacks.
    var onCall: (@Sendable (String) -> Void)?

    // MARK: - Recovery scripting

    /// Runs inside connect() after it is counted; throw from it to fail that connect.
    var connectScript: (@Sendable (Int?) async throws -> Void)?
    /// Answers recoverSession; nil answers `recoveredResult()`.
    var recoverSessionScript: (@Sendable (RecoverSessionParams) async throws -> RecoverSessionResult)?
    /// When true, recoverSession waits for `releaseRecoverSession` or `abandon()`.
    var holdRecoverSession = false
    /// What isSocketOpen() reports.
    var socketOpen = true
    private var pendingRecoverSession: CheckedContinuation<RecoverSessionResult, Error>?
    /// When it returns true for a connect's `recoverAttempt`, that connect (after
    /// `connectScript` ran) waits until `abandon()` fails it or `releaseConnect()` lets it finish.
    /// Stands in for a WebSocket handshake that never completes.
    var holdConnect: (@Sendable (Int?) -> Bool)?
    private var pendingConnect: CheckedContinuation<Void, Error>?
    /// When true, requestOutboundConnection waits for `abandon()`, which fails it the way a
    /// dropped socket fails every request still waiting for a reply.
    var holdRequestOutbound = false
    private var pendingRequestOutbound: CheckedContinuation<OutboundConnectionResult, Error>?
    /// When true, answerSdp (after it is counted) waits for `releaseAnswerSdp`, `disconnect()` or
    /// `abandon()`. Stands in for an answer the gateway has not replied to; closing the socket
    /// fails it, as the real client fails every request still waiting for a reply.
    var holdAnswerSdp = false
    private var pendingAnswerSdp: CheckedContinuation<Void, Error>?
    /// Runs inside offerSdp after it is counted; throw from it to fail that offer.
    var offerSdpScript: (@Sendable () async throws -> Void)?
    /// Runs inside hangupConnection after it is recorded, before its result (or error) returns.
    var hangupScript: (@Sendable () async throws -> Void)?

    // MARK: - Application requests tied to their connection

    /// Models the real client: a request is refused on any connection but the one it names. A
    /// refused request is not counted as sent; it is listed here and fails with `notConnected`.
    private var refusedApplicationRequestsStorage: [String] = []

    var refusedApplicationRequests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return refusedApplicationRequestsStorage
    }

    /// The current connection's number: one more at every connect (models the real client).
    private var connectionNumberStorage = 0
    /// Runs inside currentConnectionNumber() after the number is read and before it is returned:
    /// a test can hold an application action there while the connection is lost and recovered.
    var currentConnectionNumberScript: (@Sendable () async -> Void)?

    func currentConnectionNumber() async -> Int {
        lock.lock()
        let number = connectionNumberStorage
        let script = currentConnectionNumberScript
        lock.unlock()
        if let script {
            await script()
        }
        return number
    }

    /// Throws `notConnected` for a request that names another connection than the current one.
    private func refuseIfApplicationRequestNotAllowed(_ name: String, on connection: Int) throws {
        lock.lock()
        let allowed = (connection == connectionNumberStorage)
        if !allowed {
            refusedApplicationRequestsStorage.append(name)
        }
        let callLog = onCall
        lock.unlock()
        if !allowed {
            callLog?("refused:\(name)")
            throw BandwidthRTCError.notConnected
        }
    }

    // MARK: - Internal event handlers

    private var eventHandlers: [String: @Sendable (Data) -> Void] = [:]

    // MARK: - SignalingClientProtocol

    @discardableResult
    func connect(authParams: RtcAuthParams, options: RtcOptions?, recoverAttempt: Int?) async throws -> Int {
        lock.lock()
        connectCalledCountStorage += 1
        connectRecoverAttemptsStorage.append(recoverAttempt)
        connectionNumberStorage += 1
        let number = connectionNumberStorage
        let error = shouldThrowOnConnect
        let delay = connectDelayMs
        let script = connectScript
        let hold = holdConnect
        let callLog = onCall
        lock.unlock()
        callLog?("connect(\(recoverAttempt.map(String.init) ?? "nil"))")
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay * 1_000_000)
        }
        if let script {
            try await script(recoverAttempt)
        }
        if let hold, hold(recoverAttempt) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                pendingConnect = continuation
                lock.unlock()
            }
        }
        if let error {
            throw error
        }
        return number
    }

    /// Lets a connect that `holdConnect` is keeping open finish.
    func releaseConnect() {
        lock.lock()
        let pending = pendingConnect
        pendingConnect = nil
        lock.unlock()
        pending?.resume()
    }

    var isConnectPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingConnect != nil
    }

    func disconnect() async {
        lock.lock()
        disconnectCalledCountStorage += 1
        let answerPending = pendingAnswerSdp
        pendingAnswerSdp = nil
        let callLog = onCall
        lock.unlock()
        callLog?("disconnect")
        answerPending?.resume(throwing: BandwidthRTCError.webSocketDisconnected)
    }

    func abandon() async {
        lock.lock()
        abandonCalledCountStorage += 1
        let pending = pendingRecoverSession
        pendingRecoverSession = nil
        let connectPending = pendingConnect
        pendingConnect = nil
        let outboundPending = pendingRequestOutbound
        pendingRequestOutbound = nil
        let answerPending = pendingAnswerSdp
        pendingAnswerSdp = nil
        let callLog = onCall
        lock.unlock()
        callLog?("abandon")
        answerPending?.resume(throwing: BandwidthRTCError.webSocketDisconnected)
        pending?.resume(throwing: BandwidthRTCError.webSocketDisconnected)
        connectPending?.resume(throwing: BandwidthRTCError.webSocketDisconnected)
        outboundPending?.resume(throwing: BandwidthRTCError.webSocketDisconnected)
    }

    /// The mock reports a close (`triggerEvent("close")`) at once, so there is nothing to wait for.
    func waitUntilCloseProcessed() async {
    }

    func isSocketOpen() async -> Bool {
        lock.lock()
        defer { lock.unlock() }
        isSocketOpenCallCountStorage += 1
        return socketOpen
    }

    func recoverSession(params: RecoverSessionParams, on connection: Int) async throws -> RecoverSessionResult {
        try refuseIfApplicationRequestNotAllowed("recoverSession(\(params.attempt))", on: connection)
        lock.lock()
        recoverSessionCallsStorage.append(params)
        let script = recoverSessionScript
        let holds = holdRecoverSession
        let callLog = onCall
        lock.unlock()
        callLog?("recoverSession(\(params.attempt))")
        if holds {
            // Left unanswered until the test releases it or the socket is abandoned
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                pendingRecoverSession = continuation
                lock.unlock()
            }
        }
        if let script {
            return try await script(params)
        }
        return recoveredResult()
    }

    /// The recovered result a gateway sends when nothing special is scripted.
    func recoveredResult() -> RecoverSessionResult {
        RecoverSessionResult(
            endpointId: "mock-endpoint",
            deviceId: "mock-device",
            publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "mock-recovered-publish-offer"),
            subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: "mock-recovered-subscribe-offer"),
            recovered: true,
            reason: nil
        )
    }

    /// Answers a recoverSession that `holdRecoverSession` is keeping open.
    func releaseRecoverSession(with result: Result<RecoverSessionResult, Error>) {
        lock.lock()
        let pending = pendingRecoverSession
        pendingRecoverSession = nil
        lock.unlock()
        pending?.resume(with: result)
    }

    var isRecoverSessionPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingRecoverSession != nil
    }

    func onEvent(_ method: String, handler: @escaping @Sendable (Data) -> Void) async {
        lock.lock()
        registeredEventsStorage.append(method)
        eventHandlers[method] = handler
        lock.unlock()
    }

    func removeEventHandler(_ method: String) async {
        lock.lock()
        removedEventsStorage.append(method)
        eventHandlers.removeValue(forKey: method)
        lock.unlock()
    }

    func setMediaPreferences(autoAccept: Bool = true, on connection: Int) async throws -> SetMediaPreferencesResult {
        try refuseIfApplicationRequestNotAllowed("setMediaPreferences", on: connection)
        lock.lock()
        setMediaPreferencesCallCountStorage += 1
        setMediaPreferencesAutoAcceptArgsStorage.append(autoAccept)
        let error = shouldThrowOnSetMediaPreferences
        let result = setMediaPreferencesResult
        let delay = setMediaPreferencesDelayMs
        let callLog = onCall
        let ready = readyAfterSetup
        lock.unlock()
        callLog?("setMediaPreferences")
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay * 1_000_000)
        }
        if let error { throw error }
        if let ready {
            triggerEvent("ready", data: ready)
        }
        return result
    }

    func offerSdp(sdpOffer: String, peerType: String, on connection: Int) async throws -> OfferSdpResult {
        try refuseIfApplicationRequestNotAllowed("offerSdp(\(peerType))", on: connection)
        lock.lock()
        let error = shouldThrowOnOfferSdp
        let result = offerSdpResult
        let delay = offerSdpDelayMs
        offerSdpCallCountStorage += 1
        let script = offerSdpScript
        let callLog = onCall
        lock.unlock()
        callLog?("offerSdp(\(peerType))")
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay * 1_000_000)
        }
        if let script {
            try await script()
        }
        if let error { throw error }
        return result
    }

    func answerSdp(sdpAnswer: String, peerType: String, on connection: Int) async throws {
        try refuseIfApplicationRequestNotAllowed("answerSdp(\(peerType))", on: connection)
        lock.lock()
        answerSdpCallsStorage.append((sdpAnswer: sdpAnswer, peerType: peerType))
        let error = shouldThrowOnAnswerSdp
        let holds = holdAnswerSdp
        let callLog = onCall
        let hook = answerSdpHook
        lock.unlock()
        callLog?("answerSdp(\(peerType))")
        if let hook {
            await hook(peerType)
        }
        if holds {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                pendingAnswerSdp = continuation
                lock.unlock()
            }
        }
        if let error { throw error }
    }

    var isAnswerSdpPending: Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        return pendingAnswerSdp != nil
    }

    /// Lets a held answerSdp return, or throw `error`.
    func releaseAnswerSdp(throwing error: Error? = nil) {
        lock.lock()
        let pending = pendingAnswerSdp
        pendingAnswerSdp = nil
        lock.unlock()
        if let error {
            pending?.resume(throwing: error)
        } else {
            pending?.resume()
        }
    }

    /// Runs (and is awaited) inside answerSdp after the call is recorded, with its peer type.
    /// Lets a test send a gateway notification at an exact point of the SDK's own setup.
    var onAnswerSdp: (@Sendable (String) async -> Void)? {
        get {
            lock.lock()
            defer {
                lock.unlock()
            }
            return answerSdpHook
        }
        set {
            lock.lock()
            answerSdpHook = newValue
            lock.unlock()
        }
    }
    private var answerSdpHook: (@Sendable (String) async -> Void)?

    func requestOutboundConnection(id: String, type: EndpointType, on connection: Int) async throws -> OutboundConnectionResult {
        try refuseIfApplicationRequestNotAllowed("requestOutboundConnection", on: connection)
        lock.lock()
        requestOutboundCallsStorage.append((id: id, type: type))
        let result = requestOutboundResult
        let error = shouldThrowOnRequestOutbound
        let holds = holdRequestOutbound
        let callLog = onCall
        lock.unlock()
        callLog?("requestOutboundConnection")
        if holds {
            // Left unanswered until the socket is abandoned
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                pendingRequestOutbound = continuation
                lock.unlock()
            }
        }
        if let error { throw error }
        return result
    }

    var isRequestOutboundPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingRequestOutbound != nil
    }

    func hangupConnection(endpoint: String, type: EndpointType, on connection: Int) async throws -> HangupResult {
        try refuseIfApplicationRequestNotAllowed("hangupConnection", on: connection)
        lock.lock()
        hangupCallsStorage.append((endpoint: endpoint, type: type))
        let result = hangupResult
        let error = shouldThrowOnHangup
        let callLog = onCall
        let script = hangupScript
        lock.unlock()
        callLog?("hangupConnection")
        if let script {
            try await script()
        }
        if let error { throw error }
        return result
    }

    func acceptStream(on connection: Int) async throws {
        try refuseIfApplicationRequestNotAllowed("acceptStream", on: connection)
        lock.lock()
        acceptStreamCallCountStorage += 1
        let error = shouldThrowOnAcceptStream
        let callLog = onCall
        lock.unlock()
        callLog?("acceptStream")
        if let error { throw error }
    }

    func declineStream(on connection: Int) async throws {
        try refuseIfApplicationRequestNotAllowed("declineStream", on: connection)
        lock.lock()
        declineStreamCallCountStorage += 1
        let error = shouldThrowOnDeclineStream
        let callLog = onCall
        lock.unlock()
        callLog?("declineStream")
        if let error { throw error }
    }

    // MARK: - Test helpers

    /// Simulate the server delivering an event notification.
    /// Delivered as from the current connection (see `SignalingRequestOrigin.deliveringConnection`).
    func triggerEvent(_ method: String, data: Data = Data()) {
        lock.lock()
        let handler = eventHandlers[method]
        let connection = connectionNumberStorage
        lock.unlock()
        SignalingRequestOrigin.$deliveringConnection.withValue(connection) {
            handler?(data)
        }
    }

    /// Check if a specific event handler is registered.
    func hasEventHandler(for method: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return eventHandlers[method] != nil
    }
}
