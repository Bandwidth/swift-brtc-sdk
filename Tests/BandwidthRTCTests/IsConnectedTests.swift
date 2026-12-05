import XCTest
@testable import BandwidthRTC

/// `isConnected` follows the session: true while it is established, false while a lost
/// connection is being recovered, and false from the moment `disconnect()` is called.
final class IsConnectedTests: XCTestCase {

    /// disconnect() reads the final call stats before it tears the session down. With that read
    /// held, `isConnected` is already false: it does not wait for the teardown.
    func testIsConnectedIsFalseFromTheMomentDisconnectIsCalled() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        XCTAssertTrue(h.sut.isConnected)
        // The final read of disconnect() never completes and gives up after this timeout
        h.sut.callStatsReadTimeout = 5
        h.pcm.getCallStatsCompletes = false
        let readsBefore = h.pcm.getCallStatsCallCount
        let sut = h.sut
        let returned = LockedBox(false)
        Task {
            await sut.disconnect()
            returned.value = true
        }

        await waitFor("disconnect() reading the final call stats") { h.pcm.getCallStatsCallCount > readsBefore }
        XCTAssertFalse(returned.value, "disconnect() is still in its final read")
        XCTAssertFalse(sut.isConnected, "false from the moment disconnect() is called")

        await waitFor("disconnect() returned", timeout: 20) { returned.value }
        XCTAssertFalse(sut.isConnected)
    }

    /// While a lost connection is recovered `isConnected` is false, also once the peers are
    /// rebuilt and the published streams are being offered again; it is true again when the
    /// recovery has completed.
    func testIsConnectedIsFalseUntilTheRecoveryHasCompleted() async throws {
        let h = RecoveryHarness()
        try await h.connect()
        _ = try await h.sut.publish(audio: true)
        let reached = LockedBox(false)
        let release = LockedBox(false)
        h.sig.offerSdpScript = {
            reached.value = true
            while !release.value {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        h.sig.holdRecoverSession = true

        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }
        XCTAssertFalse(h.sut.isConnected, "recovering")

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("republish in flight") { reached.value }
        XCTAssertFalse(h.sut.isConnected, "republishing")

        release.value = true
        await waitFor("recovery completed") { h.sut.isConnected }
    }
}
