import XCTest
import WebRTC
@testable import BandwidthRTC

// Shared fixtures for the session recovery tests. Test names in the recovery test files start
// with the scenario id of the SDK recovery scenario catalogue (for example `test_R22_...`), so the
// scenario-by-SDK table can be rebuilt with a search.

// MARK: - Manual clock

/// A `RecoveryClock` that only moves when the test calls `advance(by:)`. Every timer the recovery
/// uses (the recovery window, the pause between attempts, the heartbeat timeout) sleeps on it, so
/// a test can walk through a whole recovery window without waiting.
///
/// `sleep(until:)` returns once the clock has reached the deadline, or as soon as the sleeping
/// task is cancelled. A test that needs a timer to be armed before it moves the clock waits for
/// it with `waitForSleepers(_:)`.
final class ManualRecoveryClock: RecoveryClock, @unchecked Sendable {

    private struct Sleeper {
        let deadline: Date
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private let start: Date
    private var current: Date
    private var sleepers: [UUID: Sleeper] = [:]

    init(start: Date = Date(timeIntervalSinceReferenceDate: 1_000_000)) {
        self.start = start
        self.current = start
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Seconds the test has advanced the clock since it was created.
    var elapsed: TimeInterval {
        return now().timeIntervalSince(start)
    }

    /// Number of tasks currently suspended in `sleep(until:)`.
    var sleeperCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sleepers.count
    }

    /// The earliest deadline any sleeper is waiting for, as seconds since the clock was created.
    var nextDeadline: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return sleepers.values.map { $0.deadline.timeIntervalSince(start) }.min()
    }

    func sleep(until deadline: Date) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.lock.lock()
                // Cancelled before it got here (the handler below found nothing to resume), or
                // already due: return at once
                if Task.isCancelled || deadline <= self.current {
                    self.lock.unlock()
                    continuation.resume()
                    return
                }
                self.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                self.lock.unlock()
            }
        } onCancel: {
            self.lock.lock()
            let sleeper = self.sleepers.removeValue(forKey: id)
            self.lock.unlock()
            sleeper?.continuation.resume()
        }
    }

    /// Moves the clock forward and wakes every sleeper whose deadline has been reached.
    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        let reached = current
        let due = sleepers.filter { $0.value.deadline <= reached }
        for id in due.keys {
            sleepers.removeValue(forKey: id)
        }
        lock.unlock()
        for sleeper in due.values {
            sleeper.continuation.resume()
        }
    }

    /// Waits until at least `count` tasks are sleeping on this clock. Polls; the real-time
    /// `timeout` only bounds how long a failing test takes to report. Returns whether the count
    /// was reached.
    @discardableResult
    func waitForSleepers(_ count: Int, timeout: TimeInterval = 10) async -> Bool {
        return await eventually(timeout: timeout) { self.sleeperCount >= count }
    }
}

// MARK: - Fake network monitor

/// A `NetworkPathMonitoring` the test drives with `report(_:)` instead of the OS.
final class FakeNetworkPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (NetworkPathEvent) -> Void)?
    private var starts = 0
    private var stops = 0

    func start(onEvent: @escaping @Sendable (NetworkPathEvent) -> Void) {
        lock.lock()
        handler = onEvent
        starts += 1
        lock.unlock()
    }

    func stop() {
        lock.lock()
        handler = nil
        stops += 1
        lock.unlock()
    }

    var isStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handler != nil
    }

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return starts
    }

    /// Delivers an OS network report, as the system monitor would.
    func report(_ event: NetworkPathEvent) {
        lock.lock()
        let current = handler
        lock.unlock()
        current?(event)
    }
}

// MARK: - Event recorder

/// One WebSocket connect, with the manual clock's time when it was made.
struct ConnectRecord: Equatable, CustomStringConvertible {
    /// nil for the application's connect, the attempt number for a recovery connect.
    let attempt: Int?
    /// Seconds on the manual clock.
    let at: TimeInterval

    var description: String {
        return "connect(\(attempt.map(String.init) ?? "nil"))@\(at)"
    }
}

/// Records everything the SDK tells the application, plus the mocks' calls, in one ordered
/// timeline. Thread-safe: callbacks arrive on the main queue, on the recovery task (a terminal
/// end) and on a background queue (a republish error).
final class RecoveryEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    private var availableStreams: [RtcStream] = []
    private var unavailableIds: [String] = []
    private var recoveredEvents: [StreamRecoveredEvent] = []
    private var containerTrackIdsAtRecovered: [[String]] = []
    private var readyCalls = 0
    private var reportedErrors: [BandwidthRTCError] = []
    private var reportedErrorTimes: [TimeInterval] = []
    private var remoteDisconnectedCalls = 0
    private var connectRecords: [ConnectRecord] = []

    func record(_ entry: String) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    func recordConnect(attempt: Int?, at time: TimeInterval) {
        lock.lock()
        connectRecords.append(ConnectRecord(attempt: attempt, at: time))
        lock.unlock()
    }

    func streamAvailable(_ stream: RtcStream) {
        lock.lock()
        availableStreams.append(stream)
        entries.append("SA:\(stream.streamId)")
        lock.unlock()
    }

    func streamUnavailable(_ streamId: String) {
        lock.lock()
        unavailableIds.append(streamId)
        entries.append("SU:\(streamId)")
        lock.unlock()
    }

    func streamRecovered(_ event: StreamRecoveredEvent) {
        // Read while the callback runs: shows which track the stream held when it fired
        let trackIds = event.stream.mediaStream.audioTracks.map { $0.trackId }
        lock.lock()
        recoveredEvents.append(event)
        containerTrackIdsAtRecovered.append(trackIds)
        entries.append("SR:\(event.streamId)")
        lock.unlock()
    }

    func ready() {
        lock.lock()
        readyCalls += 1
        entries.append("ready")
        lock.unlock()
    }

    func error(_ error: BandwidthRTCError) {
        lock.lock()
        reportedErrors.append(error)
        entries.append("error")
        lock.unlock()
    }

    /// Records an error with the manual clock's time when it was delivered.
    func error(_ error: BandwidthRTCError, at time: TimeInterval) {
        lock.lock()
        reportedErrors.append(error)
        reportedErrorTimes.append(time)
        entries.append("error")
        lock.unlock()
    }

    func remoteDisconnected() {
        lock.lock()
        remoteDisconnectedCalls += 1
        entries.append("remoteDisconnected")
        lock.unlock()
    }

    var timeline: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    var available: [RtcStream] {
        lock.lock()
        defer { lock.unlock() }
        return availableStreams
    }

    var unavailable: [String] {
        lock.lock()
        defer { lock.unlock() }
        return unavailableIds
    }

    var recovered: [StreamRecoveredEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recoveredEvents
    }

    /// For each `onStreamRecovered`, the audio track ids its stream held while the callback ran.
    var recoveredContainerTrackIds: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return containerTrackIdsAtRecovered
    }

    var readyCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return readyCalls
    }

    var errors: [BandwidthRTCError] {
        lock.lock()
        defer { lock.unlock() }
        return reportedErrors
    }

    /// The manual clock's time of each error the harness's own `onDisconnected` recorded. A test
    /// that replaces `onDisconnected` and records with `error(_:)` adds no time here.
    var errorTimes: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return reportedErrorTimes
    }

    var remoteDisconnectedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return remoteDisconnectedCalls
    }

    var connects: [ConnectRecord] {
        lock.lock()
        defer { lock.unlock() }
        return connectRecords
    }

    /// Index of the first timeline entry equal to `entry`.
    func firstIndex(of entry: String) -> Int? {
        return timeline.firstIndex(of: entry)
    }

    /// Index of the last timeline entry equal to `entry`.
    func lastIndex(of entry: String) -> Int? {
        return timeline.lastIndex(of: entry)
    }
}

// MARK: - Log capture

/// Records every SDK log line, at every level, for as long as it is alive. Logger observers see
/// every call whatever the configured level is.
final class RecoveryLogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var observerId: UUID?

    init() {
        observerId = Logger.shared.addObserver { [weak self] _, message in
            self?.append(message)
        }
    }

    deinit {
        if let observerId {
            Logger.shared.removeObserver(observerId)
        }
    }

    private func append(_ message: String) {
        lock.lock()
        lines.append(message)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

// MARK: - Connect policy

/// Decides each WebSocket connect the harness's mock signaling client sees. Thread-safe.
final class ConnectPolicy: @unchecked Sendable {
    private let lock = NSLock()
    private var decide: @Sendable (Int?) -> Error? = { _ in nil }

    /// `rule` gets the connect's `recoverAttempt` (nil for the application's connect) and returns
    /// the error to refuse it with, or nil to accept it.
    func set(_ rule: @escaping @Sendable (Int?) -> Error?) {
        lock.lock()
        decide = rule
        lock.unlock()
    }

    func decision(for attempt: Int?) -> Error? {
        lock.lock()
        let rule = decide
        lock.unlock()
        return rule(attempt)
    }
}

/// A connect the gateway refused, or whose socket dropped before anything was exchanged.
let refusedConnect = BandwidthRTCError.connectionFailed("refused")

// MARK: - Harness

/// One remote call stream as the gateway brings it back in a recovered subscribe offer.
struct RestoredStream {
    let streamId: String
    let trackId: String
    /// The subscribe mid the new track is negotiated on; nil leaves it unknown.
    var mid: String? = nil
    var metadata: TrackMetadata? = nil
}

/// A `BandwidthRTCClient` wired to the mocks, the manual clock and the fake network monitor, with
/// every application callback recorded in `events`.
final class RecoveryHarness: @unchecked Sendable {
    /// The endpoint token every connect uses. Only ever asserted to be absent from logs.
    static let token = "recovery-harness-endpoint-token-5f1c"

    let sig = MockSignalingClient()
    let pcm = MockPeerConnectionManager()
    let clock = ManualRecoveryClock()
    let network = FakeNetworkPathMonitor()
    let events = RecoveryEvents()
    let connectPolicy = ConnectPolicy()
    let sut: BandwidthRTCClient
    let authParams = RtcAuthParams(endpointToken: RecoveryHarness.token)

    /// The recovery window W when the application sets no option. Tests read it from the option
    /// rather than writing the number, so they follow the default if it moves.
    static var defaultRecoveryWindow: TimeInterval {
        return RtcOptions().recoveryWindow
    }

    /// The pause P between a failed attempt and the next one when the application sets no option.
    static var defaultAttemptInterval: TimeInterval {
        return RtcOptions().recoveryAttemptInterval
    }

    /// `audioDevice` is a mock unless a test needs the client to hold a real device: the client
    /// keeps only a `MixingAudioDevice`, so with the mock its `mixingDevice` stays nil.
    init(audioDevice: any RTCAudioDevice = MockMixingAudioDevice()) {
        sut = BandwidthRTCClient(signaling: sig, peerConnectionManager: pcm, audioDevice: audioDevice)
        sut.recoveryClock = clock
        sut.networkMonitor = network

        let events = self.events
        let clock = self.clock
        let policy = self.connectPolicy
        sig.onCall = { call in
            events.record("sig:\(call)")
        }
        pcm.onPeerEvent = { event in
            events.record("pc:\(event)")
        }
        sig.connectScript = { attempt in
            events.recordConnect(attempt: attempt, at: clock.elapsed)
            if let error = policy.decision(for: attempt) {
                throw error
            }
        }
        sut.onStreamAvailable = { stream in
            events.streamAvailable(stream)
        }
        sut.onStreamUnavailable = { streamId in
            events.streamUnavailable(streamId)
        }
        sut.onStreamRecovered = { event in
            events.streamRecovered(event)
        }
        sut.onReady = { _ in
            events.ready()
        }
        sut.onDisconnected = { error in
            events.error(error, at: clock.elapsed)
        }
        sut.onRemoteDisconnected = {
            events.remoteDisconnected()
        }
    }

    // MARK: Setup

    func connect(options: RtcOptions? = nil) async throws {
        try await sut.connect(authParams: authParams, options: options)
    }

    @discardableResult
    func publish() async throws -> RtcStream {
        return try await sut.publish(audio: true)
    }

    /// A call stream arrives on the established session, the way the subscribe peer delivers it.
    /// Returns the stream the application received.
    @discardableResult
    func startCall(streamId: String, trackId: String, mid: String?, metadata: TrackMetadata? = nil) -> RtcStream? {
        if let mid {
            pcm.subscribeMidsResult[trackId] = mid
        }
        let delivered = pcm.makeDeliveredStream(streamId: streamId, trackId: trackId)
        pcm.onStreamAvailable?(delivered, [.audio], metadata)
        return events.available.last(where: { $0.streamId == streamId })
    }

    /// What every later recovered subscribe offer carries: each stream is delivered with a new
    /// track while the offer is answered, on the main queue like the real manager does.
    func gatewayRestores(_ streams: [RestoredStream]) {
        let pcm = self.pcm
        pcm.onAnswerInitialOffer = { pcType in
            guard pcType == .subscribe else {
                return
            }
            for stream in streams {
                if let mid = stream.mid {
                    pcm.subscribeMidsResult[stream.trackId] = mid
                }
                pcm.deliverRemoteStream(streamId: stream.streamId, trackId: stream.trackId, metadata: stream.metadata)
            }
        }
    }

    /// The gateway answers every `recoverSession` with "cannot recover".
    func gatewayCannotRecover() {
        sig.recoverSessionScript = { _ in
            RecoveryHarness.cannotRecoverResult()
        }
    }

    /// The answer a gateway gives when it recovers the session (the mock's default answer).
    static func recoveredResult() -> RecoverSessionResult {
        return RecoverSessionResult(
            endpointId: "mock-endpoint",
            deviceId: "mock-device",
            publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "mock-recovered-publish-offer"),
            subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: "mock-recovered-subscribe-offer"),
            recovered: true,
            reason: nil
        )
    }

    static func cannotRecoverResult() -> RecoverSessionResult {
        return RecoverSessionResult(
            endpointId: nil,
            deviceId: nil,
            publishSdpOffer: nil,
            subscribeSdpOffer: nil,
            recovered: false,
            reason: "cannotRecover"
        )
    }

    // MARK: Losses

    /// The WebSocket closes. With no arguments: no close frame and no HTTP status (a 1006).
    func loseConnection(closeCode: Int? = nil, statusCode: Int? = nil) {
        sig.triggerEvent("close", data: closeData(closeCode: closeCode, statusCode: statusCode))
    }

    // MARK: Waiting

    /// Whether something sleeping on the clock wakes if it moves forward by `seconds`.
    func hasSleeperDue(within seconds: TimeInterval) -> Bool {
        guard let next = clock.nextDeadline else {
            return false
        }
        return next <= clock.elapsed + seconds
    }

    var state: ConnectionLifecycle.State {
        return sut.lifecycle.currentState
    }

    /// Recovery attempt numbers of every connect so far (nil for the application's connect).
    var connectAttempts: [Int?] {
        return sig.connectRecoverAttempts
    }

    /// Steps the clock through the pauses between failed attempts, one `step` at a time, until
    /// `done` holds. Each step first waits for a sleeper that this step will wake (the pause after
    /// a failed attempt), so the clock never moves while an attempt is still running. The window
    /// watch of an attempt in flight sleeps until the end of the window and does not count, except
    /// in the last step before the window ends. Returns whether `done` was reached.
    func advanceUntil(step: TimeInterval = 1, maxSteps: Int = 200, _ done: () -> Bool) async -> Bool {
        for _ in 0..<maxSteps {
            if done() {
                return true
            }
            let ready = await eventually { self.hasSleeperDue(within: step) || done() }
            if !ready {
                return done()
            }
            if done() {
                return true
            }
            clock.advance(by: step)
        }
        return done()
    }

    /// Recovery connects: every connect that carried `recover`.
    var recoveryConnects: [ConnectRecord] {
        return events.connects.filter { $0.attempt != nil }
    }

    /// Connects made with no `recover` after the application's first connect. A loss never leads
    /// to one: every connect after a loss is a recovery connect with the same device id.
    var connectsWithoutRecoverAfterTheFirst: Int {
        return connectAttempts.dropFirst().filter { $0 == nil }.count
    }

    /// The start times of the recovery attempts that fit in a window of `window` seconds that
    /// opened at `start`, one every `pause` when every attempt fails at once.
    static func attemptTimes(from start: TimeInterval = 0, window: TimeInterval, pause: TimeInterval) -> [TimeInterval] {
        return Array(stride(from: start, to: start + window, by: pause))
    }

    /// Application callbacks (stream events, ready, errors) recorded after the first timeline
    /// entry equal to `entry`; every callback when there is no such entry.
    func appCallbacks(afterFirst entry: String) -> [String] {
        let timeline = events.timeline
        let start = timeline.firstIndex(of: entry).map { $0 + 1 } ?? 0
        return timeline[start...].filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }
    }

    /// Application callbacks (stream events, ready, errors) recorded at or after timeline index
    /// `index`; take the index from `events.timeline.count` at the moment of interest.
    func appCallbacks(since index: Int) -> [String] {
        let timeline = events.timeline
        guard index < timeline.count else {
            return []
        }
        return timeline[index...].filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }
    }

    /// Signaling calls recorded after the first timeline entry equal to `entry`; none when there
    /// is no such entry.
    func signalingCalls(afterFirst entry: String) -> [String] {
        let timeline = events.timeline
        guard let start = timeline.firstIndex(of: entry) else {
            return []
        }
        return timeline[(start + 1)...].filter { $0.hasPrefix("sig:") }
    }

    /// The leaves sent: each close of the signaling client that was not just preceded by
    /// dropping its socket. A signaling client closed right after `abandon()` has no socket left
    /// to send the leave on (test_R67_signalingClientSendsNoLeaveOnAnAbandonedSocket).
    var leavesSent: Int {
        let calls = events.timeline.filter { $0.hasPrefix("sig:") }
        var count = 0
        for (index, call) in calls.enumerated() where call == "sig:disconnect" {
            if index == 0 || calls[index - 1] != "sig:abandon" {
                count += 1
            }
        }
        return count
    }

    /// Steps the clock through failed attempts until the session has ended (one error delivered),
    /// or until a connect without `recover` follows the loss, which no recovery may make; the
    /// caller's assertions then say which. Returns whether the session ended.
    func advanceUntilTheSessionEnds(step: TimeInterval = 1, maxSteps: Int = 400) async -> Bool {
        _ = await advanceUntil(step: step, maxSteps: maxSteps) {
            events.errors.count >= 1 || connectsWithoutRecoverAfterTheFirst > 0
        }
        return events.errors.count >= 1
    }

    /// Starts the application's connect() on a client whose session is gone, so it builds a real
    /// signaling client through the `webSocketFactory` seam, and returns the URL of the socket it
    /// asked for. The mock socket never answers; the connect is ended with disconnect().
    func urlOfTheNextConnect(file: StaticString = #filePath, line: UInt = #line) async throws -> URL {
        let urls = LockedBox<[URL]>([])
        sut.webSocketFactory = { url in
            urls.value.append(url)
            return (MockWebSocket(), nil)
        }
        // The teardown dropped the signaling client and the peer connection manager; without a
        // mock manager connect() would build a real WebRTC stack
        sut.signaling = nil
        sut.peerConnectionManager = MockPeerConnectionManager()
        let client = sut
        let authParams = self.authParams
        let connect = Task {
            _ = try? await client.connect(authParams: authParams)
        }
        let asked = await eventually { !urls.value.isEmpty }
        if !asked {
            XCTFail("connect() did not ask for a socket", file: file, line: line)
        }
        await client.disconnect()
        await connect.value
        return try XCTUnwrap(urls.value.first, file: file, line: line)
    }


}

// MARK: - The end of the session

extension RecoveryHarness {
    /// The session ended for good (END): each of `heldStreams` got exactly one
    /// `onStreamUnavailable`, all of them before the one terminal error; the error is terminal and
    /// means the connection was lost; nothing was recovered; the client is disconnected. `at` is
    /// the manual clock's time the error is expected at, when the test knows it.
    func assertEndedForGood(
        heldStreams: [String],
        at time: TimeInterval? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(events.errors.count, 1, "exactly one terminal error", file: file, line: line)
        if let error = events.errors.first {
            XCTAssertTrue(error.terminal, "the error ends the session: \(error)", file: file, line: line)
            XCTAssertEqual(error.code, .connectionLost, file: file, line: line)
        }
        if let time {
            XCTAssertEqual(events.errorTimes, [time], "the terminal error at t = \(time)", file: file, line: line)
        }
        XCTAssertEqual(events.unavailable.sorted(), heldStreams.sorted(), "one streamUnavailable per held stream", file: file, line: line)
        let errorIndex = events.firstIndex(of: "error") ?? -1
        for streamId in heldStreams {
            XCTAssertLessThan(events.firstIndex(of: "SU:\(streamId)") ?? Int.max, errorIndex, "\(streamId) reported ended before the terminal error", file: file, line: line)
        }
        XCTAssertEqual(events.recovered.count, 0, file: file, line: line)
        XCTAssertEqual(connectsWithoutRecoverAfterTheFirst, 0, "no connect without recover after the loss", file: file, line: line)
        XCTAssertEqual(sig.setMediaPreferencesCallCount, 1, "setMediaPreferences only on the application's connect", file: file, line: line)
        XCTAssertFalse(sut.isConnected, file: file, line: line)
    }

    /// Nothing follows the end of the session, however far the clock moves: no connect, no
    /// callback.
    func assertNothingFollowsTheEnd(file: StaticString = #filePath, line: UInt = #line) {
        let connects = connectAttempts.count
        let callbacks = events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }
        clock.advance(by: 1000)
        XCTAssertEqual(connectAttempts.count, connects, "no connect after the end", file: file, line: line)
        XCTAssertEqual(events.timeline.filter { !$0.hasPrefix("sig:") && !$0.hasPrefix("pc:") }, callbacks, "no callback after the end", file: file, line: line)
    }
}

// MARK: - Application actions during a recovery

extension RecoveryHarness {
    /// Runs `action` on its own task and checks that it fails at once with `.notConnected`.
    /// Nothing is queued during a recovery. An action still running after `timeout` (real time)
    /// waited for the recovery: that fails the test instead of hanging it, and the action is left
    /// to finish on its own.
    func assertFailsAtOnce(
        _ what: String,
        timeout: TimeInterval = 2,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ action: @escaping @Sendable () async throws -> Void
    ) async {
        let outcome = LockedBox<Result<Void, Error>?>(nil)
        Task {
            do {
                try await action()
                outcome.value = .success(())
            } catch {
                outcome.value = .failure(error)
            }
        }
        let settled = await eventually(timeout: timeout) { outcome.value != nil }
        guard settled, let result = outcome.value else {
            XCTFail("\(what): expected notConnected at once, but the action waited for the recovery", file: file, line: line)
            return
        }
        switch result {
        case .success:
            XCTFail("\(what): expected notConnected at once, but the action was sent and completed", file: file, line: line)
        case .failure(let error):
            XCTAssertEqual(error as? BandwidthRTCError, .notConnected, what, file: file, line: line)
        }
    }

    /// Makes every application action that reaches the gateway or the peers, now: hang-up,
    /// accept, decline, outbound request and publish each fail at once with `.notConnected`, and
    /// DTMF is dropped at once with a log line. Create `log` before the recovery starts.
    func assertEveryActionFailsAtOnce(log: RecoveryLogCapture, file: StaticString = #filePath, line: UInt = #line) async {
        let sut = self.sut
        await assertFailsAtOnce("hangupConnection", file: file, line: line) {
            _ = try await sut.hangupConnection(endpoint: "+15551230000", type: .phoneNumber)
        }
        await assertFailsAtOnce("acceptStream", file: file, line: line) {
            try await sut.acceptStream()
        }
        await assertFailsAtOnce("declineStream", file: file, line: line) {
            try await sut.declineStream()
        }
        await assertFailsAtOnce("requestOutboundConnection", file: file, line: line) {
            _ = try await sut.requestOutboundConnection(id: "+15551230000", type: .phoneNumber)
        }
        await assertFailsAtOnce("publish", file: file, line: line) {
            _ = try await sut.publish(audio: true)
        }
        sut.sendDtmf("1")
        XCTAssertTrue(log.all.contains { $0.contains("DTMF dropped") }, "sendDtmf: dropped at once and logged", file: file, line: line)
    }

    /// Nothing of the actions made during the recovery reached the gateway or the peers, on any
    /// socket, also not after the recovery: no hang-up, accept, decline or outbound request, no
    /// tone, no local capture started beyond `localTracksBefore`, and no publish offer beyond
    /// `offersBefore` (a republish of streams published before the loss is the caller's to count
    /// in). Waits a moment first, so an action released late shows up.
    func assertNoActionWasSent(localTracksBefore: Int = 0, offersBefore: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let sig = self.sig
        let pcm = self.pcm
        _ = await eventually(timeout: 0.3) {
            !sig.hangupCalls.isEmpty || sig.acceptStreamCallCount > 0 || sig.declineStreamCallCount > 0
                || !sig.requestOutboundCalls.isEmpty || pcm.sendDtmfCallCount > 0
        }
        XCTAssertEqual(sig.hangupCalls.count, 0, "no hangupConnection", file: file, line: line)
        XCTAssertEqual(sig.acceptStreamCallCount, 0, "no acceptStream", file: file, line: line)
        XCTAssertEqual(sig.declineStreamCallCount, 0, "no declineStream", file: file, line: line)
        XCTAssertEqual(sig.requestOutboundCalls.count, 0, "no requestOutboundConnection", file: file, line: line)
        XCTAssertEqual(pcm.sendDtmfCallCount, 0, "no tone", file: file, line: line)
        XCTAssertEqual(pcm.addLocalTracksCallCount, localTracksBefore, "the publish started no local capture", file: file, line: line)
        XCTAssertEqual(sig.offerSdpCallCount, offersBefore, "no offerSdp for the publish", file: file, line: line)
    }
}

// MARK: - Helpers

/// A value shared between a test and the callbacks or tasks it starts.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

/// The payload of the signaling client's "close" event.
func closeData(closeCode: Int? = nil, statusCode: Int? = nil) -> Data {
    return (try? JSONEncoder().encode(WebSocketCloseInfo(statusCode: statusCode, closeCode: closeCode))) ?? Data()
}

/// connect() on a client whose mock gateway sends no `ready` by itself: once the setup has
/// finished, the gateway's `ready` arrives carrying `ready`, and this returns once connect() has.
func connectThenReady(
    _ sut: BandwidthRTCClient,
    _ sig: MockSignalingClient,
    authParams: RtcAuthParams,
    ready: Data = Data("{}".utf8)
) async throws {
    sig.readyAfterSetup = nil
    let connect = Task {
        try await sut.connect(authParams: authParams)
    }
    _ = await eventually { sut.isConnected }
    sig.triggerEvent("ready", data: ready)
    try await connect.value
}

/// Polls `condition` until it holds. The real-time `timeout` only bounds how long a failing test
/// takes to report; a passing one returns as soon as the condition holds.
func eventually(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return condition()
}

extension XCTestCase {
    /// Waits for `condition`, failing the test with `description` if it never holds.
    func waitFor(
        _ description: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let reached = await eventually(timeout: timeout, condition)
        if !reached {
            XCTFail("Timed out waiting for: \(description)", file: file, line: line)
        }
    }
}
