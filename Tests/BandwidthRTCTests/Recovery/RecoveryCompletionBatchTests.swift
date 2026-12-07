import XCTest
@testable import BandwidthRTC

/// A recovery reports what happened to the call streams in one batch when it completes (ended,
/// recovered, then `onReconnected`, then new calls), and nothing about them before. These tests
/// cover the end of a recovery: the step where the published streams are offered again, and the
/// moment between the session being marked back and the batch running on the main queue.
final class RecoveryCompletionBatchTests: XCTestCase {

    private func harness() async throws -> RecoveryHarness {
        let h = RecoveryHarness()
        h.recordReconnectCallbacks()
        try await h.connect()
        return h
    }

    /// In a call (call-1) with a published stream; the gateway restores call-1 with a new track.
    /// The connection is lost, and the recovery is held where the published stream is offered
    /// again. Returns the timeline index at the loss and the release of the held republish.
    private func heldInTheRepublish(_ h: RecoveryHarness) async throws -> (lossIndex: Int, release: LockedBox<Bool>) {
        try await h.publish()
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let reached = LockedBox(false)
        let release = LockedBox(false)
        h.sig.offerSdpScript = {
            reached.value = true
            while !release.value {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        let lossIndex = h.events.timeline.count
        h.loseConnection()
        await waitFor("the published stream being offered again") { reached.value }
        await waitFor("onReconnecting") { h.reconnectingCount == 1 }
        return (lossIndex, release)
    }

    /// A stream the recovery brought back ends after the session is marked back and before the
    /// batch runs on the main queue: it is reported ended once, and the batch does not report it
    /// recovered afterwards.
    ///
    /// The main queue is blocked before the session is marked back, so the batch is queued behind
    /// the block by the time the test sees the session back, and the removal lands after the batch
    /// has taken its list. This test never fails on the fixed code. Without the fix it can pass only
    /// if the removal lands in the gap between the session being marked back and the list being
    /// taken: a few synchronous statements on the recovery task.
    func test_R124_aRecoveredStreamThatEndsBeforeTheBatchRunsIsNotReportedRecovered() async throws {
        let h = try await harness()
        let (lossIndex, releaseRepublish) = try await heldInTheRepublish(h)

        let blocked = LockedBox(false)
        let unblock = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            blocked.value = true
            unblock.wait()
        }
        await waitFor("main queue busy") { blocked.value }
        releaseRepublish.value = true
        await waitFor("the session marked back") { h.state == .connected }

        // The subscribing peer reports call-1 removed, while the batch waits on the main queue
        h.pcm.onStreamUnavailable?("call-1")
        unblock.signal()
        await waitFor("onReconnected") { h.reconnectedCount == 1 }

        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-1", "reconnected"],
                       "call-1 reported ended once, not recovered after it")
        XCTAssertTrue(h.events.recovered.isEmpty, "no onStreamRecovered: \(h.events.recovered.map { $0.streamId })")
    }

    /// A stream removed while the published streams are offered again is reported in the batch,
    /// before `onReconnected`, and nothing reaches the application before the batch.
    func test_R124_aRemovalDuringTheRepublishIsReportedInTheBatch() async throws {
        let h = try await harness()
        let (lossIndex, releaseRepublish) = try await heldInTheRepublish(h)

        h.pcm.onStreamUnavailable?("call-1")
        let early = await eventually(timeout: 0.3) { h.appCallbacks(since: lossIndex).contains("SU:call-1") }
        XCTAssertFalse(early, "nothing reaches the application before the batch: \(h.appCallbacks(since: lossIndex))")

        releaseRepublish.value = true
        await waitFor("onReconnected") { h.reconnectedCount == 1 }
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SU:call-1", "reconnected"])
    }

    /// A held stream given a different track while the published streams are offered again is
    /// reported recovered once, in the batch, with that track.
    func test_R124_aHeldStreamGivenANewTrackDuringTheRepublishIsReportedRecoveredOnceInTheBatch() async throws {
        let h = try await harness()
        let (lossIndex, releaseRepublish) = try await heldInTheRepublish(h)

        let rewired = h.pcm.makeDeliveredStream(streamId: "call-1", trackId: "track-1-again")
        h.pcm.onStreamAvailable?(rewired, [.audio], nil)
        let early = await eventually(timeout: 0.3) { h.appCallbacks(since: lossIndex).contains("SR:call-1") }
        XCTAssertFalse(early, "nothing reaches the application before the batch: \(h.appCallbacks(since: lossIndex))")

        releaseRepublish.value = true
        await waitFor("onReconnected") { h.reconnectedCount == 1 }
        XCTAssertEqual(h.appCallbacks(since: lossIndex), ["reconnecting", "SR:call-1", "reconnected"],
                       "recovered once, in the batch")
        XCTAssertEqual(h.events.recovered.count, 1)
        XCTAssertEqual(h.events.recovered.first?.trackIds["track-1"], "track-1-again")
    }
}
