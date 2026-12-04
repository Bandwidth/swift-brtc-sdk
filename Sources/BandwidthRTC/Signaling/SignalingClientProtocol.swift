import Foundation

/// Protocol abstracting SignalingClient for testability.
protocol SignalingClientProtocol: AnyObject, Sendable {
    /// `recoverAttempt` is nil for the application's connect and the session's attempt count for a
    /// recovery connect (sent as `recover=<n>`).
    func connect(authParams: RtcAuthParams, options: RtcOptions?, recoverAttempt: Int?) async throws
    func disconnect() async
    /// Drops the socket without sending `leave`.
    func abandon() async
    /// Whether the current socket's upgrade has completed.
    func isSocketOpen() async -> Bool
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
    /// Lets the requests of application actions (`SignalingRequestOrigin`) be sent on the current
    /// connection: called when a recovery completes. A recovery connect refuses them until then.
    func allowApplicationRequests() async
    /// The number of the current connection: it goes up by one at every connect, the
    /// application's and each recovery attempt's.
    func currentConnectionNumber() async -> Int
}

extension SignalingClient: SignalingClientProtocol {}
