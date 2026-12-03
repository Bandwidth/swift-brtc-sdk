import Foundation

/// The call streams the application has been given, and those it ended with
/// `hangupConnection()`.
///
/// Every gateway offer is applied and answered: while an offer is unanswered the gateway defers
/// every later one. What a hang-up changes is what the application is shown: a stream it held when
/// `hangupConnection()` returned is not presented again (a late offer can still carry it). Any
/// other stream is presented as usual. A stream stops being held as ended once its
/// `onStreamUnavailable` has been delivered, and everything is forgotten when the session ends.
///
/// Thread-safe: stream callbacks arrive on the main queue while `hangupConnection()` returns on
/// whatever task called it.
final class EndedCallStreams: @unchecked Sendable {
    private let lock = NSLock()
    private var presented: Set<String> = []
    private var ended: Set<String> = []

    /// Whether to present a stream the peer connection reported. False for a stream the
    /// application ended; otherwise records it as presented and returns true.
    func shouldPresent(_ streamId: String) -> Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        if ended.contains(streamId) {
            return false
        }
        presented.insert(streamId)
        return true
    }

    /// The stream's `onStreamUnavailable` is being delivered: it is no longer presented or ended.
    func streamEnded(_ streamId: String) {
        lock.lock()
        presented.remove(streamId)
        ended.remove(streamId)
        lock.unlock()
    }

    /// The application's hang-up succeeded: every stream it holds now is ended.
    func hangupSucceeded() {
        lock.lock()
        ended.formUnion(presented)
        lock.unlock()
    }

    /// The session ended or a new one starts: nothing is presented or ended.
    func reset() {
        lock.lock()
        presented.removeAll()
        ended.removeAll()
        lock.unlock()
    }

    /// Ids the application ended whose `onStreamUnavailable` has not been delivered yet.
    var endedStreamIds: Set<String> {
        lock.lock()
        defer {
            lock.unlock()
        }
        return ended
    }
}
