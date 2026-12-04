import Foundation

/// Marks the signaling requests an application action makes (publish, unpublish, hangup, accept,
/// decline, an outbound request), as opposed to the SDK's own requests (setup, recovery, answers,
/// the republish, ping), with the signaling connection the action started on.
///
/// An application action checks that the session is connected when it starts, then may await
/// other work before it sends its request. If the connection is lost meanwhile, a recovery
/// connects again (a new connection, with a new number). The signaling client refuses a marked
/// request on any connection other than the one it started on, without writing it: the action
/// fails with `notConnected` and its request is never sent, also when its wait outlasts the whole
/// recovery. Nothing is queued across a recovery.
enum SignalingRequestOrigin {
    /// The signaling connection the application action started on (see
    /// `SignalingClientProtocol.currentConnectionNumber()`), nil for the SDK's own requests.
    @TaskLocal static var applicationConnection: Int?
    /// Set by the signaling client while it delivers a server notification: the number of the
    /// connection the notification arrived on. An event handler reads it synchronously.
    @TaskLocal static var deliveringConnection: Int?

    /// Runs `body` with its signaling requests bound to signaling connection `connection`.
    static func boundTo<T>(_ connection: Int, _ body: () async throws -> T) async rethrows -> T {
        return try await $applicationConnection.withValue(connection) {
            try await body()
        }
    }

    /// Runs `body` with its signaling requests marked as an application action's that started on
    /// signaling connection `connection`.
    static func applicationAction<T>(on connection: Int, _ body: () async throws -> T) async rethrows -> T {
        return try await $applicationConnection.withValue(connection) {
            try await body()
        }
    }
}
