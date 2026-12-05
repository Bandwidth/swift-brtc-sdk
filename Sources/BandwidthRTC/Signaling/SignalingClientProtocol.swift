import Foundation

/// Protocol abstracting SignalingClient for testability.
protocol SignalingClientProtocol: AnyObject, Sendable {
    /// `recoverAttempt` is nil for the application's connect and the session's attempt count for a
    /// recovery connect (sent as `recover=<n>`).
    /// Returns the new connection's number (see `currentConnectionNumber()`).
    @discardableResult
    func connect(authParams: RtcAuthParams, options: RtcOptions?, recoverAttempt: Int?) async throws -> Int
    func disconnect() async
    /// Drops the socket without sending `leave`.
    func abandon() async
    /// Whether the current socket's upgrade has completed.
    func isSocketOpen() async -> Bool
    /// Returns once the client has finished the step it is in. A closing socket fails the
    /// requests waiting for a reply and reports the close in one step, so once this returns, a
    /// close behind a request that just failed has been reported (and its loss decided).
    func waitUntilCloseProcessed() async
    func onEvent(_ method: String, handler: @escaping @Sendable (Data) -> Void) async
    func removeEventHandler(_ method: String) async
    func setMediaPreferences(autoAccept: Bool) async throws -> SetMediaPreferencesResult
    func recoverSession(params: RecoverSessionParams) async throws -> RecoverSessionResult
    func offerSdp(sdpOffer: String, peerType: String) async throws -> OfferSdpResult
    func answerSdp(sdpAnswer: String, peerType: String) async throws
    func requestOutboundConnection(id: String, type: EndpointType) async throws -> OutboundConnectionResult
    func hangupConnection(endpoint: String, type: EndpointType) async throws -> HangupResult
    func acceptStream() async throws
    func declineStream() async throws
    /// The number of the current connection: it goes up by one at every connect, the
    /// application's and each recovery attempt's. A bound request (`SignalingRequestOrigin`) is
    /// refused on any connection but its own.
    func currentConnectionNumber() async -> Int
}

extension SignalingClient: SignalingClientProtocol {}
