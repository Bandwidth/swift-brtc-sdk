import Foundation

/// The connection a server notification arrived on. The signaling client sets it while it
/// delivers a notification, and an event handler reads it synchronously: the answer to a gateway
/// offer names that connection (see `SignalingClientProtocol`), so an answer ready only after the
/// connection was lost is dropped.
enum SignalingRequestOrigin {
    /// Set by the signaling client while it delivers a server notification: the number of the
    /// connection the notification arrived on. An event handler reads it synchronously.
    @TaskLocal static var deliveringConnection: Int?
}
