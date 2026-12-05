import Foundation

/// One subscribed stream the SDK held when the connection was lost: the gateway's stream id
/// (the msid) and the m-section mid it was negotiated on.
struct RecoverSessionSubscribeStream: Codable, Equatable {
    let streamId: String
    let mid: String
}

/// `recoverSession`: the first RPC on a recovery connect. Carries the stream ids the SDK holds so
/// the gateway can rebuild the peers with the same ids, and the session's `autoAccept`.
struct RecoverSessionParams: Codable, Equatable {
    /// The same attempt count as the `recover` query param on the WebSocket URL.
    let attempt: Int
    /// msid of each local stream being published.
    let publishStreamIds: [String]
    let subscribeStreams: [RecoverSessionSubscribeStream]
    /// The value this session's `setMediaPreferences` carried, sent on every recovery connect.
    var autoAccept: Bool = true
}

/// The `setMediaPreferences` result shape plus `recovered`. A gateway that cannot recover the
/// session answers `recovered: false` with a `reason` and closes the socket.
struct RecoverSessionResult: Decodable {
    let endpointId: String?
    let deviceId: String?
    let publishSdpOffer: SdpOffer?
    let subscribeSdpOffer: SdpOffer?
    let recovered: Bool?
    let reason: String?
}
