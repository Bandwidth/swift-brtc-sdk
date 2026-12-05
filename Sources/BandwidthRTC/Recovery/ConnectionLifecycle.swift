import Foundation

/// Wall-clock time and waiting, behind a seam so tests can drive the recovery timers by hand.
/// The recovery window and the heartbeat timeout are judged against `now()`, so time an app
/// spent suspended counts: a window that ran out while suspended has ended when the app resumes.
protocol RecoveryClock: Sendable {
    func now() -> Date
    /// Returns once `now()` has reached `deadline`, or early if the task is cancelled.
    func sleep(until deadline: Date) async
}

struct SystemRecoveryClock: RecoveryClock {
    func now() -> Date {
        return Date()
    }

    func sleep(until deadline: Date) async {
        let interval = deadline.timeIntervalSinceNow
        guard interval > 0 else {
            return
        }
        try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
    }
}

/// What a lost connection was, as far as the decision about it goes.

enum ConnectionLoss: Equatable, CustomStringConvertible {
    /// The WebSocket closed or failed. `closeCode` is nil when no close frame arrived;
    /// `statusCode` is the HTTP status of a refused upgrade.
    case socketClosed(closeCode: Int?, statusCode: Int?)
    /// No gateway heartbeat on a data channel for the heartbeat timeout.
    case heartbeatTimeout
    /// A peer connection's ICE reached failed.
    case peerFailed
    /// The OS reported that the default network was lost or changed.
    case networkChanged

    var description: String {
        switch self {
        case let .socketClosed(closeCode, statusCode):
            return "socket closed (closeCode=\(closeCode.map(String.init) ?? "none"), status=\(statusCode.map(String.init) ?? "none"))"
        case .heartbeatTimeout:
            return "heartbeat timeout"
        case .peerFailed:
            return "peer connection failed"
        case .networkChanged:
            return "network changed"
        }
    }

    /// Close codes reserved for "do not retry". A close with one of them ends the session at once
    /// instead of starting a recovery.
    static let terminalCloseCodes: Set<Int> = [4401, 4409]

    var isTerminal: Bool {
        if case let .socketClosed(closeCode?, _) = self {
            return Self.terminalCloseCodes.contains(closeCode)
        }
        return false
    }
}

/// What a recovery reports against: the call streams held at the loss that started it, the remote
/// track each of them held then, and the end of its recovery window.
struct RecoveryBaseline {
    let streams: Set<String>
    let trackIds: [String: String]
    let deadline: Date
}

/// The connection lifecycle: which state the session is in, the recovery attempt count, the
/// application's connect() calls waiting for a recovery's outcome, and whether the application
/// asked to leave. No other application action waits for a recovery: each fails at once. All
/// decisions about a lost connection are made in `decide(_:)`, called from the client's single
/// `connectionLost` entry point.
///
/// Thread-safe: losses arrive from the WebSocket receive loop, WebRTC callbacks and timers,
/// while the application calls in from its own context.
final class ConnectionLifecycle: @unchecked Sendable {

    enum State: Equatable {
        /// No session: before connect(), after disconnect(), or after the session ended.
        case idle
        /// The application's connect() is setting the session up. A loss before the setup reply
        /// (the answer to `setMediaPreferences`) has reached the SDK fails connect(); a loss after
        /// it starts a recovery, which connect() settles with, and a reserved close after it ends
        /// the session, as for an established one.
        case connecting
        /// The session is established.
        case connected
        /// Recovery attempts are running.
        case recovering
        /// A recovery attempt has brought the session back and rebuilt the peers; the published
        /// streams are being offered again, and the recovery completes next
        /// (`recoveryComplete(recovery:)`). The session is established, as in
        /// `connected`, but the recovery is still under way: application actions fail at once and
        /// a connect() waits for its outcome. A loss here continues the same recovery.
        case republishing
    }

    /// The step of a recovery under way.
    enum RecoveryStep: Equatable {
        /// Connecting and asking the gateway to recover the session, or pausing between attempts.
        case attempting
        /// `recoverSession` answered `recovered: true` and the attempt is rebuilding the peers:
        /// the session is resumed on that socket, so a disconnect() sends the leave at once
        /// (`claimLeaveDuringRebuild()`).
        case rebuilding
    }

    /// `State`, with the step of a recovery under way.
    private enum Stage: Equatable {
        case idle
        case connecting
        case connected
        case recovering(RecoveryStep)
        case republishing

        var state: State {
            switch self {
            case .idle:
                return .idle
            case .connecting:
                return .connecting
            case .connected:
                return .connected
            case .recovering:
                return .recovering
            case .republishing:
                return .republishing
            }
        }
    }

    enum Decision: Equatable {
        /// Nothing to do: no session, or the application asked to leave.
        case ignore
        /// Start a recovery.
        case startRecovery
        /// A loss while a recovery is running; that attempt fails on its own and the running loop
        /// decides what follows.
        case noteDuringRecovery
        /// End the session for good (a terminal close code).
        case endSession
    }

    private let lock = NSLock()
    /// Where the session is, with the step of a recovery under way. `state` is the same without
    /// the step.
    private var stage: Stage = .idle
    /// The state the session is in (`stage` without a recovery's step). The caller holds `lock`.
    private var state: State {
        return stage.state
    }
    /// Bumped whenever a running recovery must stop (a new connect(), disconnect()); a loop that
    /// sees a different value exits without touching the session.
    private var generation = 0
    /// Recovery connects made in this session. It keeps counting across losses and starts again
    /// only with a new session (the application's connect()).
    private var attempts = 0
    /// Set by a loss while a recovery step is in flight, so the step does not report success
    /// for a connection that is already gone.
    private var lossDuringStep = false
    /// The most recent loss behind `lossDuringStep`, handed back by `settleRebuild()`.
    private var pendingLoss: ConnectionLoss?
    /// The terminal close code that arrived during a recovery, if one did.
    private var terminalCode: Int?
    private var leaveRequested = false
    /// Counts the application's sessions: one per connect(). A recovery continues the same
    /// session.
    private var sessionSerial = 0
    /// The session the application last called disconnect() in. That session delivers no further
    /// stream callbacks and no terminal error.
    private var leftSessionSerial: Int?
    /// The session that last ended for good (see `beginEnding`). A recovery callback of that
    /// session still waiting on the main queue is not delivered.
    private var endedForGoodSessionSerial: Int?
    /// The terminal error the session of `endedForGoodSessionSerial` ended with, the one
    /// onDisconnected gets. A call still in flight in that session fails with it.
    private var endedForGoodError: BandwidthRTCError?
    /// No connect() may wait for this session any more: it cannot come back and is being torn
    /// down (its streams are being reported ended), so nothing would release a waiting call. Set
    /// only by `beginEnding`, under the lock and for the current generation, while the state is
    /// `idle` (after a reserved close) or `recovering` (the recovery could not bring the session
    /// back); cleared only by the reset. Read only by `refusesWaitersHoldingLock`.
    private var sessionEndingForGood = false
    /// The application's connect(): its setup reply, and the hand-over of a loss during it.
    private var connectSetup = ConnectSetup()
    /// The application's connect() calls made during a recovery, waiting for its outcome.
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private var pauseWaker: (() -> Void)?
    /// The session whose `onReady` has been delivered.
    private var readySessionSerial: Int?
    /// The session whose first `ready` has released connect() (`releaseConnectAtReady()`).
    private var readyReleasedSessionSerial: Int?
    /// The application's connect() waiting for the session's first `ready` (`waitForFirstReady()`).
    private var readyWaiter: CheckedContinuation<Void, Error>?
    /// What the republish of the recovery that completed last failed with; nil when it offered
    /// every published stream again (`recordRepublishOutcome`).
    private var lastRepublishError: Error?
    /// The leave was sent during a rebuild (`RecoveryStep.rebuilding`); the recovery then finishes
    /// without sending it again. It belongs to the recovery, not to the step: the recovery reads
    /// it after the rebuild has ended (`endRebuild()`, `settleRebuild()`), and it stays set until
    /// the session is reset.
    private var leaveSentDuringRebuild = false
    /// Counts the recoveries started: a recovery completes only while it is still the latest one.
    private var recoverySerial = 0
    /// The baseline of the recovery under way, kept until it completes. A loss before completion
    /// (during the republish) starts the attempts again on a new task, which carries it over: the
    /// streams and tracks of the original loss, and the same window.
    private var baseline: RecoveryBaseline?
    /// `onReconnecting` has been delivered (or claimed) for the recovery under way and
    /// `onReconnected` has not: a loss before that recovery completes is part of it.
    private var onReconnectingDelivered = false
    /// From the completion of a recovery until its `onReconnected` has returned.
    private var reconnectedInFlight = false
    /// A recovery started while `reconnectedInFlight`: its `onReconnecting` is delivered right
    /// after that `onReconnected`, by the task delivering it.
    private var reconnectingOwed = false

    var currentState: State {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    var currentGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func isCurrent(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation
    }

    var isRecovering: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state == .recovering
    }

    /// The step of the recovery under way; nil when no recovery is under way.
    var currentRecoveryStep: RecoveryStep? {
        lock.lock()
        defer { lock.unlock() }
        if case let .recovering(step) = stage {
            return step
        }
        return nil
    }

    /// From the loss until the recovery completes: while recovering, and after the peers were
    /// rebuilt while the published streams are offered again. Every application action fails
    /// during it, and a connect() waits for its outcome.
    var isRecoveryUnderWay: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recoveryUnderWayHoldingLock
    }

    /// The test itself; the caller holds `lock`.
    private var recoveryUnderWayHoldingLock: Bool {
        return state == .recovering || state == .republishing
    }

    var isLeaveRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return leaveRequested
    }

    /// The application's disconnect() is still tearing the session down: it has been called
    /// outside a recovery and has not reset the lifecycle yet (`ended(generation:)` at its end).
    /// False during a recovery the application has left: the leave is owed to the attempts that
    /// go on, and a connect() starts a new session.
    var isTearingDown: Bool {
        lock.lock()
        defer { lock.unlock() }
        return leaveRequested && state != .recovering
    }

    /// `recoverSession` answered `recovered: true` and the attempt is rebuilding the peers.
    func beginRebuild() {
        lock.lock()
        if state == .recovering {
            stage = .recovering(.rebuilding)
        }
        lock.unlock()
    }

    /// The attempt's rebuild is over (it failed, or the attempt ended): a disconnect() from here on
    /// is not during a rebuild.
    func endRebuild() {
        lock.lock()
        endRebuildHoldingLock()
        lock.unlock()
    }

    /// A recovery that was rebuilding goes back to attempting. The caller holds `lock`.
    private func endRebuildHoldingLock() {
        if stage == .recovering(.rebuilding) {
            stage = .recovering(.attempting)
        }
    }

    /// Called by disconnect() during a recovery: true when an attempt is rebuilding a recovered
    /// session, so the leave must be sent now; the recovery then sends nothing more.
    func claimLeaveDuringRebuild() -> Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        guard stage == .recovering(.rebuilding), !leaveSentDuringRebuild else {
            return false
        }
        leaveSentDuringRebuild = true
        return true
    }

    /// Whether disconnect() already sent the leave during a rebuild.
    var isLeaveSentDuringRebuild: Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        return leaveSentDuringRebuild
    }

    /// True the first time it is called in a session, false afterwards: `onReady` is delivered
    /// once per session.
    func claimReady() -> Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        if readySessionSerial == sessionSerial {
            return false
        }
        readySessionSerial = sessionSerial
        return true
    }

    /// The session's first `ready` has been delivered to the application: a connect() waiting for
    /// it returns.
    func releaseConnectAtReady() {
        lock.lock()
        readyReleasedSessionSerial = sessionSerial
        let waiter = readyWaiter
        readyWaiter = nil
        lock.unlock()
        waiter?.resume()
    }

    /// connect() has set the session up and waits for the session's first `ready`. Returns once it
    /// has arrived (at once if it already has). A loss before it: waits for that recovery's
    /// outcome, like a connect() made during a recovery. Throws `notConnected` when the
    /// application calls disconnect() or the session ends first. No timer bounds the wait.
    func waitForFirstReady() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if readyReleasedSessionSerial == sessionSerial {
                lock.unlock()
                continuation.resume()
                return
            }
            let admitted: Bool
            switch state {
            case .recovering, .republishing:
                admitted = admitWaiterHoldingLock(continuation, until: .recoveryOutcome)
            case .connected:
                admitted = admitWaiterHoldingLock(continuation, until: .firstReady)
            case .idle, .connecting:
                admitted = false
            }
            lock.unlock()
            if !admitted {
                continuation.resume(throwing: BandwidthRTCError.notConnected)
            }
        }
    }

    /// What a waiting call waits for.
    private enum Wait {
        /// The outcome of the recovery under way (`waiters`).
        case recoveryOutcome
        /// The session's first `ready` (`readyWaiter`).
        case firstReady
    }

    /// Whether a call may no longer start waiting on this session: the application has left, or
    /// the session is ending for good. The caller holds `lock`.
    private var refusesWaitersHoldingLock: Bool {
        return leaveRequested || sessionEndingForGood
    }

    /// Every call that waits on the lifecycle starts waiting here, so no place that admits one
    /// can miss the check: false, and nothing kept, when `refusesWaitersHoldingLock`; the caller
    /// then fails the call with `notConnected` once it has released the lock. The caller holds
    /// `lock`.
    private func admitWaiterHoldingLock(_ continuation: CheckedContinuation<Void, Error>, until wait: Wait) -> Bool {
        guard !refusesWaitersHoldingLock else {
            return false
        }
        switch wait {
        case .recoveryOutcome:
            waiters.append(continuation)
        case .firstReady:
            readyWaiter = continuation
        }
        return true
    }

    /// Moves a connect() waiting for the first `ready` to the calls waiting for the outcome of the
    /// recovery (or the end) that a loss has just started. Returns it when it may not wait any
    /// more; the caller fails it with `notConnected`. The caller holds `lock`.
    private func moveReadyWaiterToRecoveryOutcomeHoldingLock() -> CheckedContinuation<Void, Error>? {
        guard let readyWaiter = takeReadyWaiterHoldingLock() else {
            return nil
        }
        return admitWaiterHoldingLock(readyWaiter, until: .recoveryOutcome) ? nil : readyWaiter
    }

    /// The outcome of a recovery's republish, recorded just before that recovery completes.
    func recordRepublishOutcome(_ error: Error?) {
        lock.lock()
        lastRepublishError = error
        lock.unlock()
    }

    /// The republish error of the recovery that completed last, if its republish failed.
    var republishErrorOfLastCompletion: Error? {
        lock.lock()
        defer {
            lock.unlock()
        }
        return lastRepublishError
    }

    /// The connect() waiting for the first `ready`, taken out; the caller holds `lock`.
    private func takeReadyWaiterHoldingLock() -> CheckedContinuation<Void, Error>? {
        let waiter = readyWaiter
        readyWaiter = nil
        return waiter
    }

    // MARK: Application connect / disconnect

    /// The application called connect(). Stops any running recovery (its loop sees the new
    /// generation) and starts a new session with a new attempt count.
    func beginConnect() {
        lock.lock()
        sessionSerial &+= 1
        lock.unlock()
        let pending = lockedReset(to: .connecting)
        failWaiters(pending)
    }

    /// The application's current session (see `sessionSerial`).
    var currentSession: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessionSerial
    }

    /// Whether the application has called disconnect() in `session`. Once it has, nothing more
    /// is reported for that session: no stream callback and no terminal error.
    func hasLeft(session: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return leftSessionSerial == session
    }

    /// Whether `session` has ended for good: its terminal end has begun. A queued
    /// `onReconnecting` of that session is then not delivered.
    /// The terminal error the session `session` ended with, or nil while it has not ended for
    /// good. A call that was in flight in that session fails with it.
    func terminalError(ofSession session: Int) -> BandwidthRTCError? {
        lock.lock()
        defer {
            lock.unlock()
        }
        return endedForGoodSessionSerial == session ? endedForGoodError : nil
    }

    /// The current session has ended for good with `error`; the caller holds `lock`.
    private func recordEndedForGoodHoldingLock(_ error: BandwidthRTCError) {
        endedForGoodSessionSerial = sessionSerial
        endedForGoodError = error
    }

    /// The terminal error of a loss that ends the session (a reserved close), as onDisconnected
    /// gets it.
    private static func terminalError(of loss: ConnectionLoss) -> BandwidthRTCError {
        if case let .socketClosed(closeCode, _) = loss {
            return .nonRetryableClose(closeCode)
        }
        return .nonRetryableClose(nil)
    }

    func hasEndedForGood(session: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return endedForGoodSessionSerial == session
    }

    /// How connect()'s setup ends once its last reply has arrived (`connectSucceeded()`).
    enum ConnectSetupEnd: Equatable {
        /// The session is connected from here.
        case connected
        /// A loss after the setup reply has started a recovery meanwhile: connect() has claimed
        /// the hand-over and settles with that recovery
        /// (`waitForRecoveryOutcome(releasingConnect: true)`).
        case handedOver
        /// The application called disconnect() during the setup: the session is not connected
        /// (the state stays as disconnect() left it), and connect() fails with `notConnected`.
        case left
    }

    /// connect() has finished its setup: decides, under the lock, whether the session is
    /// connected, handed over to a recovery a loss started meanwhile, or left by a disconnect()
    /// made meanwhile (also when that disconnect() has already returned).
    func connectSucceeded() -> ConnectSetupEnd {
        lock.lock()
        defer { lock.unlock() }
        if leftSessionSerial == sessionSerial {
            connectSetup.endSetup()
            return .left
        }
        if connectSetup.handOver == .pending {
            connectSetup.handOver = .claimed
            return .handedOver
        }
        stage = .connected
        connectSetup.endSetup()
        return .connected
    }

    func connectFailed() {
        lock.lock()
        defer { lock.unlock() }
        stage = .idle
        connectSetup.endSetup()
    }

    // MARK: A loss during connect()

    /// Where a recovery started by a loss during connect() stands with that connect(). The
    /// recovery makes its first attempt only once connect() has stopped using the session and is
    /// waiting for the recovery's outcome, so the two never use the peers at the same time. A
    /// reserved close during connect() ends the session instead; that end waits for connect() the
    /// same way before it tears the session down.
    enum ConnectHandOver {
        /// No recovery is waiting for connect().
        case none
        /// A loss after the setup reply started a recovery; connect() is still running.
        case pending
        /// connect() has stopped and is about to wait for the recovery's outcome.
        case claimed
        /// connect() is waiting for the recovery's outcome; the recovery goes on.
        case done
    }

    /// Where the application's connect() stands with its setup reply and with a recovery (or a
    /// session end) started by a loss after that reply. Reset with the session.
    private struct ConnectSetup {
        /// connect() has received the setup reply: from here on a loss while it is still
        /// connecting starts a recovery.
        var replyReceived = false
        /// A socket close reported while connecting, before connect() took in the setup reply.
        /// When that reply has nevertheless arrived, it was read before the close, so the close is
        /// a loss after the setup reply (`setupReplyReceived()`).
        var closeBeforeReply: ConnectionLoss?
        /// Where a recovery started during connect() stands with that connect().
        var handOver: ConnectHandOver = .none
        /// The recovery task waiting for connect() to stop (`waitForConnectHandOver()`).
        var handOverWaiter: CheckedContinuation<Void, Never>?
        /// The loss behind `handOver` was a reserved close: connect() hands the session over to
        /// its end, and throws.
        var handOverEndsSession = false

        /// connect() is done with its setup (the session is up, or connect() failed). A hand-over
        /// already started is kept.
        mutating func endSetup() {
            replyReceived = false
            closeBeforeReply = nil
        }
    }

    /// connect() has received the setup reply. Returns a socket close reported before connect()
    /// took the reply in (the reply was read before that close): the caller reports it again, and
    /// it is then a loss after the setup reply. Nil otherwise.
    func setupReplyReceived() -> ConnectionLoss? {
        lock.lock()
        defer { lock.unlock() }
        guard state == .connecting else {
            return nil
        }
        connectSetup.replyReceived = true
        let loss = connectSetup.closeBeforeReply
        connectSetup.closeBeforeReply = nil
        return loss
    }

    /// Whether connect() has received the setup reply (until its session is up or it fails).
    var isSetupAnswered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connectSetup.replyReceived
    }

    /// Called by connect() once its setup has failed: true when a loss after the setup reply has
    /// started a recovery, which connect() then settles with
    /// (`waitForRecoveryOutcome(releasingConnect: true)`).
    func claimConnectHandOver() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard connectSetup.handOver == .pending else {
            return false
        }
        connectSetup.handOver = .claimed
        return true
    }

    /// Whether the recovery that is starting was started by a loss during connect(), and connect()
    /// has not handed the session over yet.
    var isConnectHandOverPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connectSetup.handOver == .pending || connectSetup.handOver == .claimed
    }

    /// The recovery's side of the hand-over: returns once connect() is waiting for this recovery's
    /// outcome, or at once when no connect() is to hand over. A new session (the lifecycle reset)
    /// also returns it.
    func waitForConnectHandOver() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            guard connectSetup.handOver == .pending || connectSetup.handOver == .claimed else {
                lock.unlock()
                continuation.resume()
                return
            }
            connectSetup.handOverWaiter = continuation
            lock.unlock()
        }
    }

    /// The application called disconnect(). Returns the state it was called in. A connect()
    /// waiting for the recovery fails at once; a running recovery goes on quietly and finishes
    /// with a leave instead of a session (its pauses are not cut short).
    @discardableResult
    func requestLeave() -> State {
        lock.lock()
        let was = state
        leaveRequested = true
        leftSessionSerial = sessionSerial
        var pending = waiters
        waiters.removeAll()
        if let readyWaiter = takeReadyWaiterHoldingLock() {
            pending.append(readyWaiter)
        }
        if was != .recovering {
            stage = .idle
            generation &+= 1
        }
        lock.unlock()
        failWaiters(pending)
        return was
    }

    /// The session cannot come back and is about to be torn down. A connect() waiting for the
    /// recovery (or for the first `ready`), and a publish() kept across the loss, fail now with
    /// `error`, the terminal error onDisconnected gets; one made from here on fails at once instead
    /// of waiting for a session that will not return.
    /// `gen` is the generation of the session that is ending; a newer one (a connect() made
    /// meanwhile) is left alone.
    func beginEnding(generation gen: Int, error: BandwidthRTCError) {
        lock.lock()
        guard generation == gen else {
            lock.unlock()
            return
        }
        sessionEndingForGood = true
        recordEndedForGoodHoldingLock(error)
        var pending = waiters
        waiters.removeAll()
        if let readyWaiter = takeReadyWaiterHoldingLock() {
            pending.append(readyWaiter)
        }
        lock.unlock()
        failWaiters(pending, with: error)
    }

    /// The session is gone for good (terminal event delivered or leave completed).
    func ended() {
        let pending = lockedReset(to: .idle)
        failWaiters(pending)
    }

    /// `ended()` for the session of generation `gen` only: if a connect() has already moved
    /// the lifecycle on to a newer session, that session's state is left as it is.
    func ended(generation gen: Int) {
        lock.lock()
        guard generation == gen else {
            lock.unlock()
            return
        }
        let pending = resetHoldingLock(to: .idle)
        lock.unlock()
        failWaiters(pending)
    }

    // MARK: Losses

    /// The decision for one loss. Moves connected to recovering atomically, so two losses that
    /// arrive together start one recovery.
    func decide(_ loss: ConnectionLoss) -> Decision {
        lock.lock()
        defer { lock.unlock() }
        if leaveRequested {
            return .ignore
        }
        switch state {
        case .idle:
            return .ignore
        case .connecting:
            guard connectSetup.replyReceived else {
                // connect() fails on its own. A close is kept in case the setup reply was read
                // before it (`setupReplyReceived()`).
                if case .socketClosed = loss {
                    connectSetup.closeBeforeReply = loss
                }
                return .ignore
            }
            if loss.isTerminal {
                // A reserved close ends the session, as it does for an established one. connect()
                // hands the session over to that end, which waits for connect() to stop, and throws
                stage = .idle
                generation &+= 1
                connectSetup.handOver = .pending
                connectSetup.handOverEndsSession = true
                recordEndedForGoodHoldingLock(Self.terminalError(of: loss))
                return .endSession
            }
            // The session exists from the setup reply on: the loss starts a recovery, and
            // connect() hands the session over to it (`ConnectHandOver`)
            stage = .recovering(.attempting)
            lossDuringStep = false
            terminalCode = nil
            recoverySerial &+= 1
            connectSetup.handOver = .pending
            return .startRecovery
        case .connected, .republishing:
            // During the republish the loss continues the same recovery: its baseline is kept
            // (`recoveryBaseline`) and onReconnecting is not delivered again (`claimReconnecting`)
            if loss.isTerminal {
                // No session from here on: a second loss before the teardown finishes is ignored.
                // A call still in flight in this session (a connect() waiting for the first ready,
                // a kept publish()) fails with the terminal error onDisconnected gets.
                let ending = Self.terminalError(of: loss)
                stage = .idle
                generation &+= 1
                recordEndedForGoodHoldingLock(ending)
                moveReadyWaiterToRecoveryOutcomeHoldingLock()?.resume(throwing: ending)
                return .endSession
            }
            stage = .recovering(.attempting)
            lossDuringStep = false
            terminalCode = nil
            recoverySerial &+= 1
            // A connect() still waiting for the first ready settles with this recovery's outcome
            moveReadyWaiterToRecoveryOutcomeHoldingLock()?.resume(throwing: BandwidthRTCError.notConnected)
            return .startRecovery
        case .recovering:
            lossDuringStep = true
            pendingLoss = loss
            if loss.isTerminal, case let .socketClosed(code, _) = loss {
                terminalCode = code
            }
            return .noteDuringRecovery
        }
    }

    // MARK: Recovery loop bookkeeping

    /// Starts one recovery attempt: returns the session-wide attempt number and clears the
    /// per-step loss flag.
    func nextAttempt() -> Int {
        lock.lock()
        defer { lock.unlock() }
        attempts += 1
        lossDuringStep = false
        endRebuildHoldingLock()
        return attempts
    }

    /// Reads and clears whether a loss arrived during the step in flight.
    func consumeLossDuringStep() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let value = lossDuringStep
        lossDuringStep = false
        pendingLoss = nil
        return value
    }

    /// The "do not retry" close code seen during the running recovery, or nil.
    var terminalCloseCode: Int? {
        lock.lock()
        defer { lock.unlock() }
        return terminalCode
    }

    /// The completion point of recovery `recovery`: true when it has completed, false when a loss
    /// after the peers were rebuilt (during the republish) has already started the attempts again
    /// (a waiting connect() then waits for those), or a newer recovery has. On completion a
    /// connect() made during the recovery returns now (nothing else waits for a recovery), the
    /// baseline is dropped, and `onReconnected` is in flight until `reconnectedDelivered()`.
    /// The session is connected from here, before a released connect() returns.
    func recoveryComplete(recovery: Int) -> Bool {
        lock.lock()
        guard state == .republishing || state == .connected, recoverySerial == recovery else {
            lock.unlock()
            return false
        }
        stage = .connected
        let pending = waiters
        waiters.removeAll()
        baseline = nil
        onReconnectingDelivered = false
        reconnectedInFlight = true
        lock.unlock()
        for waiter in pending {
            waiter.resume()
        }
        return true
    }

    /// How a recovery attempt whose peers are rebuilt is settled (`settleRebuild()`).
    enum RebuildSettlement: Equatable {
        /// The application has left. `leaveSent`: disconnect() already sent the leave during the
        /// rebuild. The session stays recovering until the caller finishes it.
        case left(leaveSent: Bool)
        /// The connection was lost again after the attempt's last check: the attempt failed. The
        /// session stays recovering.
        case lost(ConnectionLoss)
        /// The session is established again: a loss from here on starts the attempts again on a
        /// new task, and a disconnect() takes the ordinary path (a waiting connect() is released by
        /// `recoveryComplete(recovery:)` once publishing is restored).
        case back
    }

    /// The peers are rebuilt: decides, in one step under the lock, whether the application has
    /// left, the connection was lost again, or the session is back. The rebuild is over in every
    /// case, so a disconnect() still on its way to `claimLeaveDuringRebuild()` no longer sends the
    /// leave: either the caller sends it (`.left(leaveSent: false)`), or the session is back and
    /// that disconnect() leaves it the ordinary way.
    func settleRebuild() -> RebuildSettlement {
        lock.lock()
        defer {
            lock.unlock()
        }
        endRebuildHoldingLock()
        if leaveRequested {
            return .left(leaveSent: leaveSentDuringRebuild)
        }
        guard state == .recovering else {
            return .back
        }
        if lossDuringStep {
            let missed = pendingLoss ?? .socketClosed(closeCode: nil, statusCode: nil)
            lossDuringStep = false
            pendingLoss = nil
            return .lost(missed)
        }
        stage = .republishing
        return .back
    }

    /// The recovery started by the latest loss.
    var currentRecovery: Int {
        lock.lock()
        defer { lock.unlock() }
        return recoverySerial
    }

    /// The baseline of the recovery under way: the one kept from a loss before the previous
    /// recovery completed, or `current`, which is kept from now on.
    func recoveryBaseline(ifNone current: RecoveryBaseline) -> RecoveryBaseline {
        lock.lock()
        defer { lock.unlock() }
        if let kept = baseline {
            return kept
        }
        baseline = current
        return current
    }

    // MARK: onReconnecting / onReconnected

    /// Called as a recovery starts: true when its `onReconnecting` is to be delivered now. False
    /// when the application was already told of the recovery under way (a loss before it
    /// completed continues it), or when `onReconnected` is in flight: the task delivering that
    /// one then delivers this `onReconnecting` right after it (`reconnectedDelivered()`).
    func claimReconnecting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if reconnectedInFlight {
            reconnectingOwed = true
            onReconnectingDelivered = true
            return false
        }
        if onReconnectingDelivered {
            return false
        }
        onReconnectingDelivered = true
        return true
    }

    /// `onReconnected` has returned (or was not delivered, the application having left). True when
    /// a recovery started meanwhile, whose `onReconnecting` is to be delivered now.
    func reconnectedDelivered() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        reconnectedInFlight = false
        let owed = reconnectingOwed
        reconnectingOwed = false
        return owed
    }

    /// Whether a call stream that is new now is held rather than announced: while recovering, and
    /// until the `onReconnected` of the recovery has returned.
    var holdsNewCallAnnouncements: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state == .recovering || onReconnectingDelivered || reconnectedInFlight
    }

    /// The client's `isConnected`: the session is established and no recovery is under way. False
    /// from the moment the application calls disconnect() (`requestLeave()`).
    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state == .connected
    }

    /// Whether the session is established: connected, or republishing after a recovery. False
    /// once a later loss has started another recovery.
    var isConnectedState: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state == .connected || state == .republishing
    }

    // MARK: connect() during a recovery

    /// Returns at once unless a recovery is under way (`isRecoveryUnderWay`); then waits until it
    /// is complete (returns), or the session ends or the application leaves (throws
    /// `.notConnected`). Only connect() waits here: every other application action fails at once
    /// during a recovery.
    ///
    /// `releasingConnect`: the connect() whose setup a loss interrupted, after
    /// `claimConnectHandOver()` (or `connectSucceeded()` answering `.handedOver`). The recovery waiting for it goes
    /// on only once this connect() is registered here, so it cannot complete or end unseen.
    func waitForRecoveryOutcome(releasingConnect: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            var release: CheckedContinuation<Void, Never>?
            if releasingConnect {
                connectSetup.handOver = .done
                release = connectSetup.handOverWaiter
                connectSetup.handOverWaiter = nil
                if connectSetup.handOverEndsSession {
                    // A reserved close ended the session: there is no recovery to wait for, and
                    // connect() fails with the terminal error onDisconnected gets
                    let ending = endedForGoodSessionSerial == sessionSerial ? endedForGoodError : nil
                    lock.unlock()
                    release?.resume()
                    continuation.resume(throwing: ending ?? BandwidthRTCError.notConnected)
                    return
                }
            }
            guard recoveryUnderWayHoldingLock else {
                lock.unlock()
                release?.resume()
                continuation.resume()
                return
            }
            let admitted = admitWaiterHoldingLock(continuation, until: .recoveryOutcome)
            lock.unlock()
            release?.resume()
            if !admitted {
                continuation.resume(throwing: BandwidthRTCError.notConnected)
            }
        }
    }

    // MARK: Pause between attempts

    /// Waits until `deadline` on `clock`, or less if `cutPauseShort()` is called meanwhile (the OS
    /// reported a network became available) or a new session resets the lifecycle.
    func pause(until deadline: Date, clock: RecoveryClock) async {
        let gate = PauseGate()
        lock.lock()
        pauseWaker = { gate.open() }
        lock.unlock()
        let sleeper = Task {
            await clock.sleep(until: deadline)
            gate.open()
        }
        await gate.wait()
        sleeper.cancel()
        lock.lock()
        pauseWaker = nil
        lock.unlock()
    }

    /// Ends the current pause between attempts early. Never extends the window.
    func cutPauseShort() {
        lock.lock()
        let waker = pauseWaker
        pauseWaker = nil
        lock.unlock()
        waker?()
    }

    // MARK: Private

    private func lockedReset(to newState: Stage) -> [CheckedContinuation<Void, Error>] {
        lock.lock()
        defer { lock.unlock() }
        return resetHoldingLock(to: newState)
    }

    /// The reset itself; the caller holds `lock`.
    private func resetHoldingLock(to newState: Stage) -> [CheckedContinuation<Void, Error>] {
        stage = newState
        generation &+= 1
        attempts = 0
        lossDuringStep = false
        terminalCode = nil
        leaveRequested = false
        sessionEndingForGood = false
        // A recovery still waiting for a connect() that will not hand over goes on, and finds the
        // new generation
        connectSetup.handOverWaiter?.resume()
        connectSetup = ConnectSetup()
        leaveSentDuringRebuild = false
        // A republish error belongs to the recovery that completed with it: a later call does not
        // read it
        lastRepublishError = nil
        baseline = nil
        onReconnectingDelivered = false
        reconnectedInFlight = false
        reconnectingOwed = false
        var pending = waiters
        waiters.removeAll()
        if let readyWaiter = takeReadyWaiterHoldingLock() {
            pending.append(readyWaiter)
        }
        pauseWaker?()
        pauseWaker = nil
        return pending
    }

    private func failWaiters(_ pending: [CheckedContinuation<Void, Error>], with error: BandwidthRTCError = .notConnected) {
        for waiter in pending {
            waiter.resume(throwing: error)
        }
    }
}

/// A one-shot gate: `wait()` returns once `open()` has been called, whichever comes first.
private final class PauseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?

    func open() {
        lock.lock()
        isOpen = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }
}

/// Watches the gateway's data-channel heartbeat. Armed by the first `PING`; reports a loss when
/// `timeout` passes on the clock with no further `PING`. Never fires for a gateway that never
/// sends one.
final class HeartbeatWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var beat = 0

    /// A `PING` arrived: (re)starts the countdown.
    func heartbeat(timeout: TimeInterval, clock: RecoveryClock, onTimeout: @escaping @Sendable () -> Void) {
        lock.lock()
        beat &+= 1
        let myBeat = beat
        task?.cancel()
        let deadline = clock.now().addingTimeInterval(timeout)
        task = Task { [weak self] in
            await clock.sleep(until: deadline)
            guard !Task.isCancelled, let self, self.isCurrent(myBeat), clock.now() >= deadline else {
                return
            }
            self.disarm()
            onTimeout()
        }
        lock.unlock()
    }

    /// Stops watching until the next `PING`.
    func disarm() {
        lock.lock()
        beat &+= 1
        task?.cancel()
        task = nil
        lock.unlock()
    }

    private func isCurrent(_ myBeat: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return beat == myBeat
    }
}
