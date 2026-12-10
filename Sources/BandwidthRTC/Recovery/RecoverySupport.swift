import Foundation

// Small types the client's recovery procedure uses (BandwidthRTC.swift, under "Connection
// Lifecycle"). Module-internal; nothing here is public.

/// Classify a rejected-handshake HTTP status into the error it represents: 403 (invalid token)
/// and 409 (another device holds the endpoint). nil for any other status, including none at all.
func classifyFatalHandshake(_ statusCode: Int?) -> BandwidthRTCError? {
    switch statusCode {
    case 403: return .invalidToken
    case 409: return .endpointOccupied
    default: return nil
    }
}

/// The HTTP status of the most recent refused WebSocket upgrade, read when a recovery that ran
/// out of time says why. Written from the WebSocket close event, read from the recovery loop.
final class LastCloseStatus: @unchecked Sendable {
    private let lock = NSLock()
    private var statusCode: Int?

    func set(_ code: Int?) {
        lock.lock()
        statusCode = code
        lock.unlock()
    }

    func get() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return statusCode
    }
}

/// The running recovery task, so a new connect() can wait for it to stop.
final class RecoveryTaskSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    /// The lifecycle generation the task was started for.
    private var generation: Int?

    func set(_ newTask: Task<Void, Never>?, generation newGeneration: Int? = nil) {
        lock.lock()
        task = newTask
        generation = newGeneration
        lock.unlock()
    }

    func take() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        let current = task
        task = nil
        generation = nil
        return current
    }

    /// Empties the slot if it still holds the task started for `gen` (and not a newer one).
    func clear(ifGeneration gen: Int) {
        lock.lock()
        defer { lock.unlock() }
        if generation == gen {
            task = nil
            generation = nil
        }
    }
}

/// Set once when the recovery window abandons an attempt whose socket never opened.
final class AbandonFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// How one recovery attempt ended.
enum RecoveryAttemptOutcome {
    /// `recoverSession` succeeded and both new peers are connected.
    case recovered
    /// The gateway refused the recovery (`recovered: false`, or an error reply other than
    /// method-not-found); another attempt follows inside the window (see `retriesAfter`).
    case cannotRecover
    /// The attempt failed (refused, socket dropped, rebuild failed); another may follow.
    case failed
    /// The attempt's socket had not opened when the recovery window ended.
    case abandoned
    /// `recoverSession` answered `recovered: true` after the application's disconnect(): only the
    /// leave is owed, and it is sent on this socket.
    case leaveOwed
    /// Method-not-found after the application's disconnect(): the connection holds no session,
    /// so it was closed with no setup and no leave.
    case closedWithoutSession
}
