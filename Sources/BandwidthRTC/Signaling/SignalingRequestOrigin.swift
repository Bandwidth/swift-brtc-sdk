import Foundation

/// Marks the signaling requests an application action makes (publish, unpublish, hangup, accept,
/// decline, an outbound request), as opposed to the SDK's own requests (setup, recovery, answers,
/// the republish, ping).
///
/// An application action checks that the session is connected when it starts, then awaits other
/// work before it sends its request. If the connection is lost meanwhile and a recovery connects
/// again, the request would otherwise be written on the recovery's connection. The signaling
/// client refuses a marked request on a recovery connection until the recovery has completed
/// (`allowApplicationRequests()`), so it fails with `notConnected` and is never sent.
enum SignalingRequestOrigin {
    @TaskLocal static var isApplicationAction = false
    /// The signaling connection the application action started on (see
    /// `SignalingClientProtocol.currentConnectionNumber()`), nil for the SDK's own requests.
    @TaskLocal static var applicationConnection: Int?

    /// Runs `body` with its signaling requests marked as an application action's that started on
    /// signaling connection `connection`.
    static func applicationAction<T>(on connection: Int, _ body: () async throws -> T) async rethrows -> T {
        return try await $isApplicationAction.withValue(true) {
            try await $applicationConnection.withValue(connection) {
                try await body()
            }
        }
    }

    /// Runs `body` with its signaling requests marked as an application action's.
    static func applicationAction<T>(_ body: () async throws -> T) async rethrows -> T {
        return try await $isApplicationAction.withValue(true) {
            try await body()
        }
    }
}
