import XCTest
import WebRTC
@testable import BandwidthRTC

/// The queue each application callback of a recovery is delivered on.
///
/// A completed recovery reports on the main queue, like the ordinary stream callbacks: its
/// `onReconnecting`, and the completion batch (`onStreamUnavailable` for the streams that did not
/// come back, `onStreamRecovered`, `onReconnected`, then the held `onStreamAvailable`). The
/// completion point comes before that delivery, so an action made inside one of those callbacks is
/// sent; and a `disconnect()` that lands between the completion point and the delivery suppresses
/// whatever is still pending. The terminal end is not moved: its `onStreamUnavailable` calls and
/// its `onDisconnected` stay together on the recovery task, off the main queue.
final class RecoveryCallbackQueueTests: XCTestCase {

    /// One application callback and whether it ran on the main thread.
    struct Delivery: Equatable, CustomStringConvertible {
        let callback: String
        let onMain: Bool

        var description: String {
            return "\(callback)@\(onMain ? "main" : "background")"
        }
    }

    /// The deliveries in the order they ran. Appending takes the lock once, so two callbacks
    /// running on different threads at once are both kept.
    final class DeliveryLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Delivery] = []

        func append(_ callback: String) {
            let onMain = Thread.isMainThread
            lock.lock()
            entries.append(Delivery(callback: callback, onMain: onMain))
            lock.unlock()
        }

        var value: [Delivery] {
            lock.lock()
            defer {
                lock.unlock()
            }
            return entries
        }
    }

    /// Records every application callback in the harness timeline, as the harness does, and
    /// also whether it ran on the main thread. Set after the calls are up: the harness's
    /// `startCall` delivers its streams on the test's own task, not on the main queue.
    private func recordDeliveries(_ h: RecoveryHarness) -> DeliveryLog {
        let deliveries = DeliveryLog()
        let events = h.events
        let clock = h.clock
        let note: @Sendable (String) -> Void = { name in
            deliveries.append(name)
        }
        h.sut.onReconnecting = {
            note("reconnecting")
            events.record("reconnecting")
        }
        h.sut.onReconnected = {
            note("reconnected")
            events.record("reconnected")
        }
        h.sut.onStreamAvailable = { stream in
            note("SA:\(stream.streamId)")
            events.streamAvailable(stream)
        }
        h.sut.onStreamUnavailable = { streamId in
            note("SU:\(streamId)")
            events.streamUnavailable(streamId)
        }
        h.sut.onStreamRecovered = { event in
            note("SR:\(event.streamId)")
            events.streamRecovered(event)
        }
        h.sut.onDisconnected = { error in
            note("error")
            events.error(error, at: clock.elapsed)
        }
        return deliveries
    }

    /// Returns once every block queued on the main queue before this call has run.
    private func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    /// In two calls: call-1 survives the loss, call-3 ended during the outage, and the recovery's
    /// own answer presents a new call, call-9, whose announcement is held until the recovery
    /// completes.
    private func inTwoCallsWithANewCallInTheAnswer() async throws -> RecoveryHarness {
        let h = RecoveryHarness()
        try await h.connect(options: RtcOptions(autoAccept: false))
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-3", trackId: "track-3", mid: "1")
        h.gatewayRestores([
            RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0"),
            RestoredStream(streamId: "call-9", trackId: "track-9", mid: "2"),
        ])
        return h
    }

    // MARK: - R-124: a completed recovery reports on the main queue

    /// `onReconnecting`, then the completion batch (`onStreamUnavailable` for the stream that
    /// ended, `onStreamRecovered` for the survivor), `onReconnected` and the held
    /// `onStreamAvailable`: each on the main queue, in that order.
    func test_R124_recoveryCallbacksRunOnTheMainQueue() async throws {
        let h = try await inTwoCallsWithANewCallInTheAnswer()
        let deliveries = recordDeliveries(h)

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("call-9 announced") { h.events.available.contains(where: { $0.streamId == "call-9" }) }

        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-3", "SR:call-1", "reconnected", "SA:call-9"])
        XCTAssertEqual(
            deliveries.value,
            ["reconnecting", "SU:call-3", "SR:call-1", "reconnected", "SA:call-9"].map { Delivery(callback: $0, onMain: true) },
            "every callback of a completed recovery runs on the main queue"
        )
    }

    /// An action made inside a callback of the batch is sent: the completion point comes before
    /// the delivery on the main queue.
    func test_R124_anActionFromInsideAMainQueueCallbackIsSent() async throws {
        let h = try await inTwoCallsWithANewCallInTheAnswer()
        let sut = h.sut
        let events = h.events
        let connectedInside = LockedBox<Bool?>(nil)
        sut.onReconnected = {
            events.record("reconnected")
            connectedInside.value = sut.isConnected
            Task {
                _ = try? await sut.hangupConnection(endpoint: "+15551230000", type: .phoneNumber)
            }
        }

        h.loseConnection()
        await waitFor("onReconnected") { connectedInside.value != nil }
        await waitFor("the hang-up made inside onReconnected sent") { h.sig.hangupCalls.count == 1 }

        XCTAssertEqual(connectedInside.value, true, "connected from the completion point on")
    }

    // MARK: - R-123: disconnect() between the completion point and the delivery

    /// The recovery reaches its completion point while the main queue is busy, so its callbacks
    /// are still waiting there; the application then calls `disconnect()`. Nothing that was
    /// pending is delivered: no `onStreamUnavailable`, no `onStreamRecovered`, no `onReconnected`
    /// and no held `onStreamAvailable`.
    ///
    /// How the main queue is held: from the recovery task, just before the rebuilt session is
    /// marked back (the `beforeSessionMarkedBack` seam, which runs after the rebuild's own hop to
    /// the main queue), a block is queued on the main queue that waits on a semaphore. Everything
    /// the recovery queues on the main queue after that is behind it (the main queue is serial and
    /// first in, first out). The test releases the semaphore once `disconnect()` has returned, and
    /// in every case on the way out, so the main queue is never left blocked. No sleeps: the test
    /// waits on the client's state.
    func test_R123_disconnectAfterTheCompletionPointSuppressesTheCallbacksStillOnTheMainQueue() async throws {
        let h = try await inTwoCallsWithANewCallInTheAnswer()
        let deliveries = recordDeliveries(h)
        let gate = DispatchSemaphore(value: 0)
        let mainHeld = LockedBox(false)
        let released = LockedBox(false)
        let release: @Sendable () -> Void = {
            if !released.value {
                released.value = true
                gate.signal()
            }
        }
        defer {
            release()
        }
        let queuedTheHold = LockedBox(false)
        h.sut.beforeSessionMarkedBack = {
            guard !queuedTheHold.value else {
                return
            }
            queuedTheHold.value = true
            DispatchQueue.main.async {
                mainHeld.value = true
                gate.wait()
            }
        }

        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("the completion point reached while the main queue is held") {
            mainHeld.value && h.state == .connected && h.sut.isConnected
        }
        await h.sut.disconnect()
        await waitFor("the session closed") { h.state == .idle }
        release()
        await drainMainQueue()
        let more = await eventually(timeout: 0.3) { h.appCallbacks(since: lossIndex).count > 1 }

        XCTAssertFalse(more, "nothing pending is delivered after disconnect()")
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting"], "only the onReconnecting delivered before the hold")
        XCTAssertEqual(deliveries.value, [Delivery(callback: "reconnecting", onMain: true)])
        XCTAssertEqual(h.leavesSent, 1, "the leave sent once")
        XCTAssertEqual(h.events.errors, [])
        XCTAssertFalse(h.sut.callStreams.contains("call-9"), "the held stream is released quietly")
    }

    // MARK: - R-122: the terminal end stays off the main queue

    /// The recovery window ends with no attempt answered: each held stream's
    /// `onStreamUnavailable`, then the terminal `onDisconnected`, all on the recovery task and
    /// none on the main queue (an application written for an off-main `onDisconnected` may block
    /// on the main queue inside it). `onReconnecting` is on the main queue.
    func test_R122_terminalEndAfterTheWindowStaysOffTheMainQueue() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.startCall(streamId: "call-2", trackId: "track-2", mid: "1")
        let deliveries = recordDeliveries(h)
        h.connectPolicy.set { attempt in
            return attempt == nil ? nil : refusedConnect
        }

        h.loseConnection()
        // The window does not move until the test moves the clock: onReconnecting is delivered
        // first, so the order below does not depend on when the main queue runs it
        await waitFor("onReconnecting") { h.events.timeline.contains("reconnecting") }
        let ended = await h.advanceUntilTheSessionEnds()
        XCTAssertTrue(ended)

        h.assertEndedForGood(heldStreams: ["call-1", "call-2"])
        XCTAssertEqual(
            deliveries.value,
            [
                Delivery(callback: "reconnecting", onMain: true),
                Delivery(callback: "SU:call-1", onMain: false),
                Delivery(callback: "SU:call-2", onMain: false),
                Delivery(callback: "error", onMain: false),
            ]
        )
    }

    /// A reserved close while connected (R-05) ends the session with no recovery: each held
    /// stream's `onStreamUnavailable`, then the terminal `onDisconnected`, none on the main queue.
    func test_R122_R05_terminalEndOnAReservedCloseStaysOffTheMainQueue() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        let deliveries = recordDeliveries(h)

        h.loseConnection(closeCode: 4401)
        await waitFor("the session ended") { h.events.errors.count == 1 }

        XCTAssertEqual(
            deliveries.value,
            [
                Delivery(callback: "SU:call-1", onMain: false),
                Delivery(callback: "error", onMain: false),
            ]
        )
    }
}
