import Foundation

/// Server-to-client notification containing a new SDP offer for subscribing.
struct SDPOfferNotification: Decodable {
    let endpointId: String?
    let peerType: String?
    let sdpOffer: String
    let sdpRevision: Int?
    /// Caller details keyed by track id (the id in the offer's `a=msid` line).
    let trackMetadata: [String: TrackMetadata]?
    /// The same details keyed by stream id; sent only by gateways that list them this way.
    let streamMetadata: [String: TrackMetadata]?
}
