import Foundation

/// Counts the gateway `sdpOffer` notifications in progress: from the moment one arrives until it
/// has been applied and answered (or dropped). A recovery is not complete while any is in
/// progress, so `onStreamRecovered` never reports a session with an offer of the recovery round
/// still unapplied. There is no timeout: every offer ends, because applying it is bounded by the
/// peer connection and answering it by the RPC reply timeout; and the application leaving ends
/// the wait at once.
final class GatewayOfferTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var inProgress = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// An offer arrived. Call synchronously from the notification handler, before any hop, so a
    /// recovery that checks right after cannot miss it.
    func begin() {
        lock.lock()
        inProgress += 1
        lock.unlock()
    }

    /// The offer was applied and answered, or dropped. Releases the waiters once none is left.
    func end() {
        lock.lock()
        inProgress = max(0, inProgress - 1)
        var released: [CheckedContinuation<Void, Never>] = []
        if inProgress == 0 {
            released = waiters
            waiters.removeAll()
        }
        lock.unlock()
        for waiter in released {
            waiter.resume()
        }
    }

    var count: Int {
        lock.lock()
        defer {
            lock.unlock()
        }
        return inProgress
    }

    /// Returns once no offer is in progress (at once if none is), or once `releaseWaiters()` is
    /// called. `unless` is checked under the same lock as the waiter is added, so a caller that
    /// sets its condition and then calls `releaseWaiters()` can never leave a waiter behind.
    func waitUntilNoneInProgress(unless stop: @escaping () -> Bool = { false }) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if inProgress == 0 || stop() {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    /// Ends every wait at once, whatever is still in progress (the application left: the
    /// recovery finishes with a leave and the offers' answers are not sent).
    func releaseWaiters() {
        lock.lock()
        let released = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in released {
            waiter.resume()
        }
    }
}
