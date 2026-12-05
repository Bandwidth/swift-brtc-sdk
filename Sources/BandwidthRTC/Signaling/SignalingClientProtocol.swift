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

    // Every request names the connection it belongs to (`on:`): the signaling client numbers its
    // connections (one more at every connect: the application's and each recovery attempt's) and
    // refuses a request on any other connection, with notConnected and without writing it.
    // - An application action (publish, unpublish, hangup, accept, decline, an outbound request)
    //   reads the current number before its connected check: its request is never sent after a
    //   loss, on the recovery's connection or later, also when its wait outlasts the whole
    //   recovery. publish() and unpublish() also check the number again after their wait for the
    //   publishing peer: once it has changed they take no step on a peer.
    // - The answer to a gateway offer names the connection the offer arrived on
    //   (`SignalingRequestOrigin.deliveringConnection`): an answer ready only after that
    //   connection was lost is dropped.
    // - A setup's or recovery attempt's own requests (setMediaPreferences, recoverSession, the
    //   answers to their offers, the republish) name the connection that connect returned: one
    //   still pending when that connection is lost abandons its step.
    // - The client's own ping names the connection it was started for.
    // Nothing is queued across a recovery, and nothing but a recovery's own requests goes out on
    // its connection.
    func setMediaPreferences(autoAccept: Bool, on connection: Int) async throws -> SetMediaPreferencesResult
    func recoverSession(params: RecoverSessionParams, on connection: Int) async throws -> RecoverSessionResult
    func offerSdp(sdpOffer: String, peerType: String, on connection: Int) async throws -> OfferSdpResult
    func answerSdp(sdpAnswer: String, peerType: String, on connection: Int) async throws
    func requestOutboundConnection(id: String, type: EndpointType, on connection: Int) async throws -> OutboundConnectionResult
    func hangupConnection(endpoint: String, type: EndpointType, on connection: Int) async throws -> HangupResult
    func acceptStream(on connection: Int) async throws
    func declineStream(on connection: Int) async throws
    /// The number of the current connection: it goes up by one at every connect, the
    /// application's and each recovery attempt's. A request is refused on any connection but the
    /// one it names.
    func currentConnectionNumber() async -> Int
}

extension SignalingClient: SignalingClientProtocol {}
