import Foundation

/// Binds a signaling request to the connection it belongs to. The signaling client numbers its
/// connections (one more at every connect: the application's and each recovery attempt's) and
/// refuses a bound request on any other connection, without writing it.
///
/// - An application action (publish, unpublish, hangup, accept, decline, an outbound request)
///   reads the current number before its connected check: its request is never sent after a
///   loss, on the recovery's connection or later, also when its wait outlasts the whole recovery.
///   publish() and unpublish() also check the number again after their wait for the publishing
///   peer: once it has changed they take no step on a peer.
/// - The answer to a gateway offer is bound to the connection the offer arrived on
///   (`deliveringConnection`): an answer ready only after that connection was lost is dropped.
/// - A setup's or recovery attempt's own requests (setMediaPreferences, recoverSession, the
///   answers to their offers, the republish) are bound to the connection that connect returned:
///   one still pending when that connection is lost abandons its step.
/// - The client's own ping is bound to the connection it was started for.
///
/// Nothing is queued across a recovery, and nothing but a recovery's own requests goes out on its
/// connection.
enum SignalingRequestOrigin {
    /// The connection the request being made belongs to; nil for an unbound request.
    @TaskLocal static var boundConnection: Int?
    /// Set by the signaling client while it delivers a server notification: the number of the
    /// connection the notification arrived on. An event handler reads it synchronously.
    @TaskLocal static var deliveringConnection: Int?

    /// Runs `body` with its signaling requests bound to signaling connection `connection` (nil:
    /// unbound).
    static func boundTo<T>(_ connection: Int?, _ body: () async throws -> T) async rethrows -> T {
        return try await $boundConnection.withValue(connection) {
            try await body()
        }
    }
}
