import XCTest
@testable import BandwidthRTC

/// The periodic call stats trace that runs while a session is connected.
final class CallStatsTraceTests: XCTestCase {

    private let validAuthParams = RtcAuthParams(endpointToken: "test-token")

    private func makeSUT(pcManager: MockPeerConnectionManager) -> BandwidthRTCClient {
        let sut = BandwidthRTCClient(
            signaling: MockSignalingClient(),
            peerConnectionManager: pcManager,
            audioDevice: MockMixingAudioDevice()
        )
        sut.callStatsTraceInterval = 0.05
        return sut
    }

    private func wait(timeout: TimeInterval = 10, for condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testCollectsStatsPeriodicallyWhileConnected() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)

        try await sut.connect(authParams: validAuthParams)
        await wait { pcManager.getCallStatsCallCount >= 2 }

        XCTAssertGreaterThanOrEqual(pcManager.getCallStatsCallCount, 2)
        await sut.disconnect()
    }

    func testPassesPreviousTracedSnapshotToNextCollection() async throws {
        let pcManager = MockPeerConnectionManager()
        pcManager.getCallStatsResult.bytesReceived = 100
        let sut = makeSUT(pcManager: pcManager)

        try await sut.connect(authParams: validAuthParams)
        await wait { pcManager.getCallStatsCallCount >= 2 }

        XCTAssertEqual(pcManager.getCallStatsPreviousInboundBytesArgs.first, 0)
        XCTAssertEqual(pcManager.getCallStatsPreviousInboundBytesArgs[1], 100)
        await sut.disconnect()
    }

    func testDoesNotCollectStatsBeforeFirstInterval() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        sut.callStatsTraceInterval = 300

        try await sut.connect(authParams: validAuthParams)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(pcManager.getCallStatsCallCount, 0)
        await sut.disconnect()
    }

    func testStopsCollectingAfterDisconnect() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        await sut.disconnect()
        let countAtDisconnect = pcManager.getCallStatsCallCount

        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(pcManager.getCallStatsCallCount, countAtDisconnect)
    }

    func testReadsAFinalSnapshotOnDisconnectBeforeTheMediaIsReleased() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)
        sut.callStatsTraceInterval = 300
        try await sut.connect(authParams: validAuthParams)

        await sut.disconnect()

        XCTAssertEqual(pcManager.getCallStatsCallCount, 1)
        XCTAssertEqual(pcManager.getCallStatsCleanupCallCountArgs, [0])
        XCTAssertEqual(pcManager.cleanupCallCount, 1)
    }

    func testFinalSnapshotCarriesTheLastTracedSnapshotAsBaseline() async throws {
        let pcManager = MockPeerConnectionManager()
        pcManager.getCallStatsResult.bytesReceived = 100
        let sut = makeSUT(pcManager: pcManager)
        try await sut.connect(authParams: validAuthParams)
        await wait { pcManager.getCallStatsCallCount >= 1 }

        await sut.disconnect()

        XCTAssertEqual(pcManager.getCallStatsPreviousInboundBytesArgs.last, 100)
    }

    func testReadsAFinalSnapshotWhenTheSocketClosesWithoutDisconnect() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = BandwidthRTCClient(
            signaling: sig,
            peerConnectionManager: pcManager,
            audioDevice: MockMixingAudioDevice()
        )
        sut.callStatsTraceInterval = 300
        sut.recoveryClock = ManualRecoveryClock()
        // The recovery stays in its first attempt, so the only read is the lost session's final one
        sig.holdRecoverSession = true
        try await sut.connect(authParams: validAuthParams)

        sig.triggerEvent("close")
        await wait { pcManager.getCallStatsCallCount >= 1 && sig.isRecoverSessionPending }

        XCTAssertEqual(pcManager.getCallStatsCallCount, 1)
        XCTAssertEqual(pcManager.getCallStatsCleanupCallCountArgs, [0])
        await sut.disconnect()
        sig.releaseRecoverSession(with: .failure(BandwidthRTCError.webSocketDisconnected))
    }

    /// A recovery that never brings the session back leaves no trace running, so a disconnect()
    /// after the close reads nothing more (the attempts that go on after it read nothing either).
    func testReadsTheFinalSnapshotOnceWhenDisconnectFollowsASocketClose() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = BandwidthRTCClient(
            signaling: sig,
            peerConnectionManager: pcManager,
            audioDevice: MockMixingAudioDevice()
        )
        sut.callStatsTraceInterval = 300
        let clock = ManualRecoveryClock()
        sut.recoveryClock = clock
        try await sut.connect(authParams: validAuthParams)
        sig.connectScript = { attempt in
            if attempt != nil {
                throw BandwidthRTCError.connectionFailed("refused")
            }
        }

        sig.triggerEvent("close")
        await wait { pcManager.getCallStatsCallCount >= 1 && clock.sleeperCount == 1 }
        await sut.disconnect()

        // The attempts go on quietly after disconnect(), only to send the leave; none reads stats
        XCTAssertFalse(sut.isConnected)
        XCTAssertEqual(pcManager.getCallStatsCallCount, 1)
    }

    func testReadsNoFinalSnapshotWhenNoTraceStarted() async throws {
        let pcManager = MockPeerConnectionManager()
        let sut = makeSUT(pcManager: pcManager)

        await sut.disconnect()

        XCTAssertEqual(pcManager.getCallStatsCallCount, 0)
    }

    func testAReadThatNeverCompletesDoesNotStallDisconnectOrBecomeABaseline() async throws {
        let pcManager = MockPeerConnectionManager()
        pcManager.getCallStatsCompletes = false
        pcManager.getCallStatsResult.bytesReceived = 100
        let sut = makeSUT(pcManager: pcManager)
        sut.callStatsReadTimeout = 0.05
        try await sut.connect(authParams: validAuthParams)
        await wait { pcManager.getCallStatsCallCount >= 2 }

        await sut.disconnect()

        // No read completed, so none was passed on as a baseline
        XCTAssertTrue(pcManager.getCallStatsPreviousInboundBytesArgs.allSatisfy { $0 == 0 })
        XCTAssertEqual(pcManager.cleanupCallCount, 1)
    }

    func testReadsAFinalSnapshotOfTheLostSessionBeforeTheRecoveryReplacesThePeerConnections() async throws {
        let sig = MockSignalingClient()
        let pcManager = MockPeerConnectionManager()
        let sut = BandwidthRTCClient(
            signaling: sig,
            peerConnectionManager: pcManager,
            audioDevice: MockMixingAudioDevice()
        )
        sut.callStatsTraceInterval = 300
        sut.recoveryClock = ManualRecoveryClock()
        try await sut.connect(authParams: validAuthParams)

        sig.triggerEvent("close", data: closeData(closeCode: 1001))
        await wait { pcManager.closeRetiredPeerConnectionsCallCount >= 1 && sut.lifecycle.currentState == .connected }

        // One final read, made before the recovery built the replacement pair
        XCTAssertEqual(pcManager.getCallStatsBeginPeerReplacementCallCountArgs, [0])
        await sut.disconnect()
    }
}
