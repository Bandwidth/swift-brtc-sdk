import Foundation

struct SetMediaPreferencesParams: Codable {
    let `protocol`: String
    let autoAccept: Bool
    /// Opts this connection in to session recovery, so that after a lost connection a later
    /// `recoverSession` can resume the session. Always true from this SDK; a server without
    /// session recovery ignores the unknown field.
    let supportsRecovery: Bool

    init(autoAccept: Bool = true) {
        self.protocol = "WEBRTC"
        self.autoAccept = autoAccept
        self.supportsRecovery = true
    }

    enum CodingKeys: String, CodingKey {
        case `protocol` = "protocol"
        case autoAccept = "autoAccept"
        case supportsRecovery = "supportsRecovery"
    }
}

struct SdpOffer: Decodable {
    let peerType: String?
    let sdpOffer: String
    /// Caller details for the calls this offer carries, keyed by track id (a subscribe offer of a
    /// session that is in a call, in the setMediaPreferences and recoverSession answers).
    var trackMetadata: [String: TrackMetadata]? = nil
    /// The same details keyed by stream id; sent only by gateways that list them this way.
    var streamMetadata: [String: TrackMetadata]? = nil
}

struct SetMediaPreferencesResult: Decodable {
    let endpointId: String?
    let deviceId: String?
    let publishSdpOffer: SdpOffer?
    let subscribeSdpOffer: SdpOffer?
}
