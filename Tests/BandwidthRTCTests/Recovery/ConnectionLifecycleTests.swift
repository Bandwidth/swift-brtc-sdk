import XCTest
@testable import BandwidthRTC

/// `ConnectionLifecycle` on its own: for each state and each event, the decision, the next state
/// and what happens to the calls waiting on it. No client, no signaling, no peers. The rest of
/// the recovery tests reach the lifecycle only through the whole client; these pin the
/// lifecycle's own rules so a change to how it stores its state is checked directly.
final class ConnectionLifecycleTests: XCTestCase {

    private static let allLosses: [ConnectionLoss] = [
        .socketClosed(closeCode: nil, statusCode: nil),
        .socketClosed(closeCode: 1006, statusCode: nil),
        .socketClosed(closeCode: 4401, statusCode: nil),
        .socketClosed(closeCode: 4409, statusCode: nil),
        .heartbeatTimeout,
        .peerFailed,
        .networkChanged
    ]

    private static let nonTerminalLoss = ConnectionLoss.networkChanged
    private static let terminalLoss = ConnectionLoss.socketClosed(closeCode: 4401, statusCode: nil)

    // MARK: - Helpers

    /// The state, compared in one place so a change to the shape of `State` changes only this.
    private func assertState(
        _ lifecycle: ConnectionLifecycle,
        _ expected: ConnectionLifecycle.State,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(lifecycle.currentState, expected, file: file, line: line)
    }

    /// A lifecycle whose connect() has set the session up.
    private func connectedLifecycle(file: StaticString = #filePath, line: UInt = #line) -> ConnectionLifecycle {
        let lifecycle = ConnectionLifecycle()
        lifecycle.beginConnect()
        XCTAssertNil(lifecycle.setupReplyReceived(), file: file, line: line)
        XCTAssertEqual(lifecycle.connectSucceeded(), .connected, file: file, line: line)
        return lifecycle
    }

    /// A connected lifecycle that has lost its connection: a recovery is running.
    private func recoveringLifecycle(file: StaticString = #filePath, line: UInt = #line) -> ConnectionLifecycle {
        let lifecycle = connectedLifecycle(file: file, line: line)
        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery, file: file, line: line)
        return lifecycle
    }

    /// A recovery whose attempt rebuilt the peers and settled `.back`: the session is established
    /// again and the published streams are being offered again, before the recovery completes.
    private func republishingLifecycle(file: StaticString = #filePath, line: UInt = #line) -> ConnectionLifecycle {
        let lifecycle = recoveringLifecycle(file: file, line: line)
        XCTAssertTrue(lifecycle.claimReconnecting(), file: file, line: line)
        _ = lifecycle.nextAttempt()
        lifecycle.beginRebuild()
        XCTAssertEqual(lifecycle.settleRebuild(), .back, file: file, line: line)
        return lifecycle
    }

    /// Runs `work` on a task and records how it settled.
    private func start(_ work: @escaping @Sendable () async throws -> Void) -> LockedBox<Result<Void, Error>?> {
        let outcome = LockedBox<Result<Void, Error>?>(nil)
        Task {
            do {
                try await work()
                outcome.value = .success(())
            } catch {
                outcome.value = .failure(error)
            }
        }
        return outcome
    }

    /// The call has not settled after a short real-time wait (long enough for its task to have
    /// registered with the lifecycle).
    private func assertStillWaiting(
        _ outcome: LockedBox<Result<Void, Error>?>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let settled = await eventually(timeout: 0.2) { outcome.value != nil }
        XCTAssertFalse(settled, "settled: \(String(describing: outcome.value))", file: file, line: line)
    }

    private func assertReturned(
        _ outcome: LockedBox<Result<Void, Error>?>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await waitFor("settled", file: file, line: line) { outcome.value != nil }
        if case .failure(let error)? = outcome.value {
            XCTFail("threw \(error)", file: file, line: line)
        }
    }

    private func assertThrew(
        _ outcome: LockedBox<Result<Void, Error>?>,
        _ expected: BandwidthRTCError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await waitFor("settled", file: file, line: line) { outcome.value != nil }
        guard case .failure(let error)? = outcome.value else {
            XCTFail("returned; expected \(expected)", file: file, line: line)
            return
        }
        XCTAssertEqual(error as? BandwidthRTCError, expected, file: file, line: line)
    }

    // MARK: - idle

    func test_aNewLifecycleIsIdleWithNoRecoveryAndNoSession() {
        let lifecycle = ConnectionLifecycle()
        assertState(lifecycle, .idle)
        XCTAssertFalse(lifecycle.isRecovering)
        XCTAssertFalse(lifecycle.isRecoveryUnderWay)
        XCTAssertFalse(lifecycle.isConnectedState)
        XCTAssertFalse(lifecycle.isLeaveRequested)
        XCTAssertFalse(lifecycle.holdsNewCallAnnouncements)
        XCTAssertNil(lifecycle.republishErrorOfLastCompletion)
    }

    func test_idle_everyLossIsIgnored() {
        let lifecycle = ConnectionLifecycle()
        for loss in Self.allLosses {
            XCTAssertEqual(lifecycle.decide(loss), .ignore, "\(loss)")
        }
        assertState(lifecycle, .idle)
    }

    // MARK: - connect()

    func test_beginConnect_startsANewSessionInConnectingWithANewGeneration() {
        let lifecycle = ConnectionLifecycle()
        let session = lifecycle.currentSession
        let generation = lifecycle.currentGeneration

        lifecycle.beginConnect()

        assertState(lifecycle, .connecting)
        XCTAssertEqual(lifecycle.currentSession, session &+ 1)
        XCTAssertNotEqual(lifecycle.currentGeneration, generation)
        XCTAssertFalse(lifecycle.isCurrent(generation))
        XCTAssertFalse(lifecycle.isSetupAnswered)
    }

    func test_connectingBeforeTheSetupReply_everyLossIsIgnoredAndOnlyACloseIsHandedBackAtTheReply() {
        for loss in Self.allLosses {
            let lifecycle = ConnectionLifecycle()
            lifecycle.beginConnect()

            XCTAssertEqual(lifecycle.decide(loss), .ignore, "\(loss)")
            assertState(lifecycle, .connecting)

            let handedBack = lifecycle.setupReplyReceived()
            if case .socketClosed = loss {
                XCTAssertEqual(handedBack, loss, "a close before the reply is reported again")
            } else {
                XCTAssertNil(handedBack, "\(loss) is not kept")
            }
            XCTAssertTrue(lifecycle.isSetupAnswered)
        }
    }

    func test_setupReplyReceived_outsideConnectingDoesNothing() {
        let lifecycle = connectedLifecycle()
        XCTAssertNil(lifecycle.setupReplyReceived())
        XCTAssertFalse(lifecycle.isSetupAnswered)
    }

    func test_connectingAfterTheSetupReply_aLossStartsARecoveryThatConnectHandsOverTo() {
        let lifecycle = ConnectionLifecycle()
        lifecycle.beginConnect()
        _ = lifecycle.setupReplyReceived()
        let recovery = lifecycle.currentRecovery

        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)

        assertState(lifecycle, .recovering)
        XCTAssertEqual(lifecycle.currentRecovery, recovery &+ 1)
        XCTAssertTrue(lifecycle.isConnectHandOverPending)
        XCTAssertTrue(lifecycle.claimConnectHandOver(), "connect() claims it once")
        XCTAssertFalse(lifecycle.claimConnectHandOver())
        XCTAssertTrue(lifecycle.isConnectHandOverPending, "claimed, not yet waiting")
    }

    func test_connectingAfterTheSetupReply_aReservedCloseEndsTheSessionAndConnectThrows() async {
        let lifecycle = ConnectionLifecycle()
        lifecycle.beginConnect()
        _ = lifecycle.setupReplyReceived()
        let generation = lifecycle.currentGeneration

        XCTAssertEqual(lifecycle.decide(Self.terminalLoss), .endSession)

        assertState(lifecycle, .idle)
        XCTAssertNotEqual(lifecycle.currentGeneration, generation)
        XCTAssertTrue(lifecycle.isConnectHandOverPending)
        XCTAssertTrue(lifecycle.claimConnectHandOver())
        let connect = start {
            try await lifecycle.waitForRecoveryOutcome(releasingConnect: true)
        }
        // connect() fails with the terminal error onDisconnected gets
        await assertThrew(connect, .nonRetryableClose(4401))
        XCTAssertEqual(lifecycle.terminalError(ofSession: lifecycle.currentSession), .nonRetryableClose(4401))
    }

    func test_connectSucceeded_withNoHandOver_isConnected() {
        let lifecycle = ConnectionLifecycle()
        lifecycle.beginConnect()
        _ = lifecycle.setupReplyReceived()

        XCTAssertEqual(lifecycle.connectSucceeded(), .connected)

        XCTAssertTrue(lifecycle.isConnected)
        assertState(lifecycle, .connected)
        XCTAssertTrue(lifecycle.isConnectedState)
        XCTAssertFalse(lifecycle.isSetupAnswered, "cleared once the session is up")
    }

    func test_connectSucceeded_afterALossStartedARecovery_claimsTheHandOverAndIsNotConnected() {
        let lifecycle = ConnectionLifecycle()
        lifecycle.beginConnect()
        _ = lifecycle.setupReplyReceived()
        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)

        XCTAssertEqual(lifecycle.connectSucceeded(), .handedOver)

        XCTAssertFalse(lifecycle.isConnected)
        assertState(lifecycle, .recovering)
        XCTAssertFalse(lifecycle.claimConnectHandOver(), "already claimed by connectSucceeded")
    }

    /// disconnect() during connect()'s setup, before or after its teardown has reset the
    /// lifecycle: the setup's end finds the session left, and nothing is connected.
    func test_connectSucceeded_afterDisconnectWasCalledDuringTheSetup_isLeft() {
        for teardownFinished in [false, true] {
            let lifecycle = ConnectionLifecycle()
            lifecycle.beginConnect()
            _ = lifecycle.setupReplyReceived()
            let generation = lifecycle.currentGeneration
            lifecycle.requestLeave()
            if teardownFinished {
                lifecycle.ended(generation: lifecycle.currentGeneration)
            }
            XCTAssertNotEqual(lifecycle.currentGeneration, generation)

            XCTAssertEqual(lifecycle.connectSucceeded(), .left, "teardown finished: \(teardownFinished)")

            assertState(lifecycle, .idle)
            XCTAssertFalse(lifecycle.isConnected)
            XCTAssertFalse(lifecycle.isSetupAnswered)
        }
    }

    func test_connectFailed_returnsToIdle() {
        let lifecycle = ConnectionLifecycle()
        lifecycle.beginConnect()
        _ = lifecycle.setupReplyReceived()

        lifecycle.connectFailed()

        assertState(lifecycle, .idle)
        XCTAssertFalse(lifecycle.isSetupAnswered)
    }

    func test_waitForConnectHandOver_returnsAtOnceWithNoHandOverAndOtherwiseWhenConnectWaits() async {
        let none = recoveringLifecycle()
        let immediate = start {
            await none.waitForConnectHandOver()
        }
        await assertReturned(immediate)

        let lifecycle = ConnectionLifecycle()
        lifecycle.beginConnect()
        _ = lifecycle.setupReplyReceived()
        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)
        let recovery = start {
            await lifecycle.waitForConnectHandOver()
        }
        await assertStillWaiting(recovery)

        XCTAssertTrue(lifecycle.claimConnectHandOver())
        let connect = start {
            try await lifecycle.waitForRecoveryOutcome(releasingConnect: true)
        }
        await assertReturned(recovery)
        XCTAssertFalse(lifecycle.isConnectHandOverPending)
        await assertStillWaiting(connect)

        lifecycle.ended()
        await assertThrew(connect, .notConnected)
    }

    func test_waitForConnectHandOver_aNewSessionReleasesTheWaitingRecovery() async {
        let lifecycle = ConnectionLifecycle()
        lifecycle.beginConnect()
        _ = lifecycle.setupReplyReceived()
        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)
        let generation = lifecycle.currentGeneration
        let recovery = start {
            await lifecycle.waitForConnectHandOver()
        }
        await assertStillWaiting(recovery)

        lifecycle.beginConnect()

        await assertReturned(recovery)
        XCTAssertFalse(lifecycle.isCurrent(generation))
    }

    // MARK: - connected

    func test_connected_aLossStartsOneRecoveryAndASecondIsNotedDuringIt() {
        let lifecycle = connectedLifecycle()
        let generation = lifecycle.currentGeneration
        let recovery = lifecycle.currentRecovery

        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)
        XCTAssertEqual(lifecycle.decide(.peerFailed), .noteDuringRecovery)

        assertState(lifecycle, .recovering)
        XCTAssertTrue(lifecycle.isRecovering)
        XCTAssertTrue(lifecycle.isRecoveryUnderWay)
        XCTAssertFalse(lifecycle.isConnectedState)
        XCTAssertFalse(lifecycle.isConnected)
        XCTAssertTrue(lifecycle.holdsNewCallAnnouncements)
        XCTAssertEqual(lifecycle.currentRecovery, recovery &+ 1, "one recovery for both")
        XCTAssertEqual(lifecycle.currentGeneration, generation, "a recovery keeps the generation")
        XCTAssertFalse(lifecycle.isConnectHandOverPending, "no connect() to hand over")
    }

    func test_connected_aReservedCloseEndsTheSession() {
        for code in [4401, 4409] {
            let lifecycle = connectedLifecycle()
            let generation = lifecycle.currentGeneration

            XCTAssertEqual(lifecycle.decide(.socketClosed(closeCode: code, statusCode: nil)), .endSession)

            assertState(lifecycle, .idle)
            XCTAssertNotEqual(lifecycle.currentGeneration, generation)
            XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .ignore, "a second loss before the teardown")
        }
    }

    // MARK: - recovering

    func test_recovering_aLossDuringAStepIsReadOnce() {
        let lifecycle = recoveringLifecycle()
        _ = lifecycle.nextAttempt()

        XCTAssertEqual(lifecycle.decide(.heartbeatTimeout), .noteDuringRecovery)

        XCTAssertTrue(lifecycle.consumeLossDuringStep())
        XCTAssertFalse(lifecycle.consumeLossDuringStep())
        assertState(lifecycle, .recovering)
    }

    func test_recovering_aReservedCloseIsNotedAndItsCodeKept() {
        let lifecycle = recoveringLifecycle()
        XCTAssertNil(lifecycle.terminalCloseCode)

        XCTAssertEqual(lifecycle.decide(.socketClosed(closeCode: 4409, statusCode: nil)), .noteDuringRecovery)

        XCTAssertEqual(lifecycle.terminalCloseCode, 4409)
        assertState(lifecycle, .recovering)
    }

    func test_nextAttempt_countsAcrossLossesInASessionAndStartsAgainWithANewOne() {
        let lifecycle = recoveringLifecycle()
        XCTAssertEqual(lifecycle.nextAttempt(), 1)
        XCTAssertEqual(lifecycle.nextAttempt(), 2)
        XCTAssertEqual(lifecycle.decide(.peerFailed), .noteDuringRecovery)
        XCTAssertEqual(lifecycle.nextAttempt(), 3)
        XCTAssertFalse(lifecycle.consumeLossDuringStep(), "a new attempt clears the step's loss")

        lifecycle.beginConnect()
        _ = lifecycle.setupReplyReceived()
        XCTAssertEqual(lifecycle.connectSucceeded(), .connected)
        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)
        XCTAssertEqual(lifecycle.nextAttempt(), 1)
    }

    func test_recoveryBaseline_theFirstIsKeptUntilTheRecoveryCompletes() {
        let lifecycle = recoveringLifecycle()
        let first = RecoveryBaseline(streams: ["a"], trackIds: ["a": "t1"], deadline: Date(timeIntervalSinceReferenceDate: 100))
        let second = RecoveryBaseline(streams: ["b"], trackIds: [:], deadline: Date(timeIntervalSinceReferenceDate: 200))

        XCTAssertEqual(lifecycle.recoveryBaseline(ifNone: first).streams, ["a"])
        XCTAssertEqual(lifecycle.recoveryBaseline(ifNone: second).streams, ["a"], "kept")
        XCTAssertEqual(lifecycle.recoveryBaseline(ifNone: second).deadline, first.deadline)
    }

    // MARK: - Rebuilding the peers of a recovered session

    func test_claimLeaveDuringRebuild_onlyDuringARebuildAndOnlyOnce() {
        let notRebuilding = recoveringLifecycle()
        XCTAssertFalse(notRebuilding.claimLeaveDuringRebuild(), "recovering, no rebuild")

        let connected = connectedLifecycle()
        connected.beginRebuild()
        XCTAssertFalse(connected.claimLeaveDuringRebuild(), "not recovering")

        let lifecycle = recoveringLifecycle()
        lifecycle.beginRebuild()
        XCTAssertFalse(lifecycle.isLeaveSentDuringRebuild)
        XCTAssertTrue(lifecycle.claimLeaveDuringRebuild())
        XCTAssertTrue(lifecycle.isLeaveSentDuringRebuild)
        XCTAssertFalse(lifecycle.claimLeaveDuringRebuild(), "once")

        let ended = recoveringLifecycle()
        ended.beginRebuild()
        ended.endRebuild()
        XCTAssertFalse(ended.claimLeaveDuringRebuild(), "the rebuild is over")
    }

    /// The recovery reads whether the leave was sent only after the rebuild has ended
    /// (`endRebuild()`, or `settleRebuild()`), and after a further attempt has started: the fact
    /// outlives the rebuild, so the recovery does not go on after the leave went out.
    func test_theLeaveSentDuringARebuildOutlivesTheRebuild() {
        let ended = recoveringLifecycle()
        _ = ended.nextAttempt()
        ended.beginRebuild()
        XCTAssertTrue(ended.claimLeaveDuringRebuild())
        ended.endRebuild()
        XCTAssertTrue(ended.isLeaveSentDuringRebuild, "after endRebuild()")
        _ = ended.nextAttempt()
        XCTAssertTrue(ended.isLeaveSentDuringRebuild, "after the next attempt starts")

        let settled = recoveringLifecycle()
        _ = settled.nextAttempt()
        settled.beginRebuild()
        XCTAssertTrue(settled.claimLeaveDuringRebuild())
        settled.requestLeave()
        XCTAssertEqual(settled.settleRebuild(), .left(leaveSent: true))
        XCTAssertTrue(settled.isLeaveSentDuringRebuild, "after settleRebuild()")
        XCTAssertFalse(settled.claimLeaveDuringRebuild(), "the rebuild is over")
    }

    func test_recoveryStep_attemptingThenRebuildingAndBackAtEachEndOfTheRebuild() {
        let lifecycle = recoveringLifecycle()
        XCTAssertEqual(lifecycle.currentRecoveryStep, .attempting)
        lifecycle.beginRebuild()
        XCTAssertEqual(lifecycle.currentRecoveryStep, .rebuilding)
        lifecycle.endRebuild()
        XCTAssertEqual(lifecycle.currentRecoveryStep, .attempting)
        lifecycle.beginRebuild()
        _ = lifecycle.nextAttempt()
        XCTAssertEqual(lifecycle.currentRecoveryStep, .attempting)
        lifecycle.beginRebuild()
        XCTAssertEqual(lifecycle.decide(.peerFailed), .noteDuringRecovery)
        XCTAssertEqual(lifecycle.settleRebuild(), .lost(.peerFailed))
        XCTAssertEqual(lifecycle.currentRecoveryStep, .attempting)
        lifecycle.beginRebuild()
        XCTAssertEqual(lifecycle.settleRebuild(), .back)
        XCTAssertNil(lifecycle.currentRecoveryStep, "republishing")
        XCTAssertNil(self.connectedLifecycle().currentRecoveryStep)
    }

    /// A rebuild begun when no recovery is under way (an attempt of a recovery that a new session
    /// has replaced) changes nothing: the next recovery starts attempting.
    func test_beginRebuild_outsideARecoveryChangesNothing() {
        let lifecycle = connectedLifecycle()
        lifecycle.beginRebuild()
        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)

        XCTAssertFalse(lifecycle.claimLeaveDuringRebuild(), "the new recovery is attempting, not rebuilding")
    }

    func test_nextAttempt_endsARebuild() {
        let lifecycle = recoveringLifecycle()
        lifecycle.beginRebuild()
        _ = lifecycle.nextAttempt()
        XCTAssertFalse(lifecycle.claimLeaveDuringRebuild())
    }

    func test_settleRebuild_leftWhenTheApplicationLeftWithoutTheLeaveSent() {
        let lifecycle = recoveringLifecycle()
        lifecycle.beginRebuild()
        lifecycle.requestLeave()

        XCTAssertEqual(lifecycle.settleRebuild(), .left(leaveSent: false))
        assertState(lifecycle, .recovering)
    }

    func test_settleRebuild_lostWhenALossArrivedDuringTheStep() {
        let lifecycle = recoveringLifecycle()
        _ = lifecycle.nextAttempt()
        lifecycle.beginRebuild()
        XCTAssertEqual(lifecycle.decide(.peerFailed), .noteDuringRecovery)

        XCTAssertEqual(lifecycle.settleRebuild(), .lost(.peerFailed))
        assertState(lifecycle, .recovering)
        XCTAssertFalse(lifecycle.consumeLossDuringStep(), "handed back once")
    }

    func test_settleRebuild_backMovesToRepublishingWithTheRecoveryStillUnderWay() {
        let lifecycle = recoveringLifecycle()
        XCTAssertTrue(lifecycle.claimReconnecting())
        _ = lifecycle.nextAttempt()
        lifecycle.beginRebuild()

        XCTAssertEqual(lifecycle.settleRebuild(), .back)

        assertState(lifecycle, .republishing)
        XCTAssertTrue(lifecycle.isConnectedState)
        XCTAssertFalse(lifecycle.isConnected, "not until the recovery completes")
        XCTAssertFalse(lifecycle.isRecovering)
        XCTAssertTrue(lifecycle.isRecoveryUnderWay, "republishing until the recovery completes")
        XCTAssertTrue(lifecycle.holdsNewCallAnnouncements)
        XCTAssertFalse(lifecycle.claimLeaveDuringRebuild())
    }

    func test_settleRebuild_backWhenNoLongerRecovering() {
        let lifecycle = connectedLifecycle()
        XCTAssertEqual(lifecycle.settleRebuild(), .back)
        assertState(lifecycle, .connected)
    }

    // MARK: - Republishing (peers back, recovery not complete)

    func test_republishing_aLossStartsTheAttemptsAgainAsPartOfTheSameRecovery() {
        let lifecycle = republishingLifecycle()
        let first = RecoveryBaseline(streams: ["a"], trackIds: [:], deadline: Date(timeIntervalSinceReferenceDate: 100))
        _ = lifecycle.recoveryBaseline(ifNone: first)
        let recovery = lifecycle.currentRecovery

        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)

        assertState(lifecycle, .recovering)
        XCTAssertEqual(lifecycle.currentRecovery, recovery &+ 1)
        XCTAssertFalse(lifecycle.claimReconnecting(), "onReconnecting is not delivered again")
        let later = RecoveryBaseline(streams: ["b"], trackIds: [:], deadline: Date(timeIntervalSinceReferenceDate: 900))
        XCTAssertEqual(lifecycle.recoveryBaseline(ifNone: later).deadline, first.deadline, "same baseline and window")
        XCTAssertFalse(lifecycle.recoveryComplete(recovery: recovery), "the older recovery no longer completes")
    }

    func test_republishing_aReservedCloseEndsTheSession() {
        let lifecycle = republishingLifecycle()
        XCTAssertEqual(lifecycle.decide(Self.terminalLoss), .endSession)
        assertState(lifecycle, .idle)
    }

    func test_republishing_disconnectTakesTheOrdinaryPath() {
        let lifecycle = republishingLifecycle()
        let generation = lifecycle.currentGeneration

        XCTAssertEqual(lifecycle.requestLeave(), .republishing)

        assertState(lifecycle, .idle)
        XCTAssertNotEqual(lifecycle.currentGeneration, generation)
    }

    // MARK: - Completion

    func test_recoveryComplete_isConnectedReleasesConnectAndHoldsAnnouncementsUntilOnReconnectedReturns() async {
        let lifecycle = republishingLifecycle()
        let recovery = lifecycle.currentRecovery
        let connect = start {
            try await lifecycle.waitForRecoveryOutcome()
        }
        await assertStillWaiting(connect)

        XCTAssertTrue(lifecycle.recoveryComplete(recovery: recovery))

        XCTAssertTrue(lifecycle.isConnected)
        await assertReturned(connect)
        assertState(lifecycle, .connected)
        XCTAssertFalse(lifecycle.isRecoveryUnderWay)
        XCTAssertTrue(lifecycle.holdsNewCallAnnouncements, "until onReconnected has returned")
        XCTAssertFalse(lifecycle.reconnectedDelivered(), "nothing owed")
        XCTAssertFalse(lifecycle.holdsNewCallAnnouncements)
        let fresh = RecoveryBaseline(streams: ["new"], trackIds: [:], deadline: Date(timeIntervalSinceReferenceDate: 5))
        XCTAssertEqual(lifecycle.recoveryBaseline(ifNone: fresh).streams, ["new"], "the baseline was dropped")
    }

    func test_recoveryComplete_refusedWhileRecoveringOrForAnOlderRecovery() {
        let recovering = recoveringLifecycle()
        XCTAssertFalse(recovering.recoveryComplete(recovery: recovering.currentRecovery))
        XCTAssertFalse(recovering.isConnected)

        let lifecycle = republishingLifecycle()
        XCTAssertFalse(lifecycle.recoveryComplete(recovery: lifecycle.currentRecovery &- 1))
        XCTAssertFalse(lifecycle.isConnected)
        XCTAssertTrue(lifecycle.isRecoveryUnderWay)
    }

    func test_republishOutcome_isReadBackUntilTheNextIsRecorded() {
        let lifecycle = ConnectionLifecycle()
        lifecycle.recordRepublishOutcome(BandwidthRTCError.publishFailed("x"))
        XCTAssertEqual(lifecycle.republishErrorOfLastCompletion as? BandwidthRTCError, .publishFailed("x"))
        lifecycle.recordRepublishOutcome(nil)
        XCTAssertNil(lifecycle.republishErrorOfLastCompletion)
    }

    // MARK: - onReconnecting / onReconnected

    func test_claimReconnecting_onceForARecoveryUnderWay() {
        let lifecycle = recoveringLifecycle()
        XCTAssertTrue(lifecycle.claimReconnecting())
        XCTAssertFalse(lifecycle.claimReconnecting())
    }

    func test_claimReconnecting_whileOnReconnectedIsInFlight_isOwedToTheTaskDeliveringIt() {
        let lifecycle = republishingLifecycle()
        XCTAssertTrue(lifecycle.recoveryComplete(recovery: lifecycle.currentRecovery))
        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)

        XCTAssertFalse(lifecycle.claimReconnecting(), "owed, not delivered now")
        XCTAssertFalse(lifecycle.claimReconnecting(), "already told")
        XCTAssertTrue(lifecycle.reconnectedDelivered(), "delivered right after onReconnected")
        XCTAssertFalse(lifecycle.reconnectedDelivered())
        XCTAssertTrue(lifecycle.holdsNewCallAnnouncements, "still recovering")
    }

    func test_claimReady_oncePerSession() {
        let lifecycle = connectedLifecycle()
        XCTAssertTrue(lifecycle.claimReady())
        XCTAssertFalse(lifecycle.claimReady())
        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)
        XCTAssertFalse(lifecycle.claimReady(), "a recovery continues the session")

        lifecycle.beginConnect()
        XCTAssertTrue(lifecycle.claimReady(), "a new session")
    }

    // MARK: - disconnect()

    func test_requestLeave_outsideARecovery_goesIdleAtOnceWithANewGeneration() {
        let makers: [() -> ConnectionLifecycle] = [{ ConnectionLifecycle() }, { self.connectedLifecycle() }]
        for make in makers {
            let lifecycle = make()
            let was = lifecycle.currentState
            let generation = lifecycle.currentGeneration
            let session = lifecycle.currentSession

            XCTAssertEqual(lifecycle.requestLeave(), was)

            assertState(lifecycle, .idle)
            XCTAssertFalse(lifecycle.isConnected, "from the moment disconnect() is called")
            XCTAssertNotEqual(lifecycle.currentGeneration, generation)
            XCTAssertTrue(lifecycle.isLeaveRequested)
            XCTAssertTrue(lifecycle.hasLeft(session: session))
        }
    }

    func test_requestLeave_duringARecovery_staysRecoveringOnTheSameGeneration() {
        let lifecycle = recoveringLifecycle()
        let generation = lifecycle.currentGeneration

        XCTAssertEqual(lifecycle.requestLeave(), .recovering)

        assertState(lifecycle, .recovering)
        XCTAssertEqual(lifecycle.currentGeneration, generation, "the recovery goes on quietly")
        XCTAssertTrue(lifecycle.isLeaveRequested)
        for loss in Self.allLosses {
            XCTAssertEqual(lifecycle.decide(loss), .ignore, "\(loss) after disconnect()")
        }
    }

    func test_requestLeave_failsTheWaitingConnectWithNotConnected() async {
        let lifecycle = recoveringLifecycle()
        let connect = start {
            try await lifecycle.waitForRecoveryOutcome()
        }
        await assertStillWaiting(connect)

        lifecycle.requestLeave()

        await assertThrew(connect, .notConnected)
    }

    func test_afterLeaving_aNewConnectClearsTheLeave() {
        let lifecycle = connectedLifecycle()
        let session = lifecycle.currentSession
        lifecycle.requestLeave()

        lifecycle.beginConnect()

        XCTAssertFalse(lifecycle.isLeaveRequested)
        XCTAssertTrue(lifecycle.hasLeft(session: session), "the old session stays left")
        XCTAssertFalse(lifecycle.hasLeft(session: lifecycle.currentSession))
    }

    // MARK: - The end of a session

    func test_beginEnding_failsTheWaitingCallsWithTheTerminalError() async {
        let lifecycle = recoveringLifecycle()
        let session = lifecycle.currentSession
        let connect = start {
            try await lifecycle.waitForRecoveryOutcome()
        }
        await assertStillWaiting(connect)
        let terminal = BandwidthRTCError.reconnectFailed("window ended")

        lifecycle.beginEnding(generation: lifecycle.currentGeneration, error: terminal)

        await assertThrew(connect, terminal)
        XCTAssertTrue(lifecycle.hasEndedForGood(session: session))
    }

    func test_beginEnding_aConnectFromThenOnFailsAtOnceWithNotConnected() async {
        let lifecycle = recoveringLifecycle()
        lifecycle.beginEnding(generation: lifecycle.currentGeneration, error: .reconnectFailed("x"))

        let connect = start {
            try await lifecycle.waitForRecoveryOutcome()
        }
        await assertThrew(connect, .notConnected)

        let firstReady = start {
            try await lifecycle.waitForFirstReady()
        }
        await assertThrew(firstReady, .notConnected)
    }

    func test_beginEnding_forAnOlderGenerationChangesNothing() async {
        let lifecycle = recoveringLifecycle()
        let session = lifecycle.currentSession
        let connect = start {
            try await lifecycle.waitForRecoveryOutcome()
        }
        await assertStillWaiting(connect)

        lifecycle.beginEnding(generation: lifecycle.currentGeneration &- 1, error: .reconnectFailed("x"))

        await assertStillWaiting(connect)
        XCTAssertFalse(lifecycle.hasEndedForGood(session: session))
        lifecycle.ended()
        await assertThrew(connect, .notConnected)
    }

    func test_ended_resetsToIdleAndFailsTheWaitingCalls() async {
        let lifecycle = recoveringLifecycle()
        let generation = lifecycle.currentGeneration
        let connect = start {
            try await lifecycle.waitForRecoveryOutcome()
        }
        await assertStillWaiting(connect)

        lifecycle.ended()

        await assertThrew(connect, .notConnected)
        assertState(lifecycle, .idle)
        XCTAssertNotEqual(lifecycle.currentGeneration, generation)
        XCTAssertFalse(lifecycle.isRecoveryUnderWay)
    }

    func test_endedForAGeneration_leavesANewerSessionAlone() {
        let lifecycle = recoveringLifecycle()
        let old = lifecycle.currentGeneration
        lifecycle.beginConnect()
        _ = lifecycle.setupReplyReceived()
        XCTAssertEqual(lifecycle.connectSucceeded(), .connected)

        lifecycle.ended(generation: old)
        assertState(lifecycle, .connected)

        lifecycle.ended(generation: lifecycle.currentGeneration)
        assertState(lifecycle, .idle)
    }

    /// The session ending for good sits over the state the end began in: `idle` (a reserved close
    /// of an established session), or `recovering`, attempting or rebuilding (the recovery could
    /// not bring the session back). In each, a call that would start waiting is refused at once,
    /// and isRecovering, decide and requestLeave answer exactly as without it.
    func test_endingForGood_refusesNewWaitersAndOtherwiseAnswersAsTheStateItSitsOver() async {
        let overIdle: () -> ConnectionLifecycle = {
            let lifecycle = self.connectedLifecycle()
            XCTAssertEqual(lifecycle.decide(Self.terminalLoss), .endSession)
            return lifecycle
        }
        let overAttempt: () -> ConnectionLifecycle = {
            let lifecycle = self.recoveringLifecycle()
            _ = lifecycle.nextAttempt()
            return lifecycle
        }
        let overRebuild: () -> ConnectionLifecycle = {
            let lifecycle = self.recoveringLifecycle()
            _ = lifecycle.nextAttempt()
            lifecycle.beginRebuild()
            return lifecycle
        }
        for (name, make) in [("idle", overIdle), ("attempting", overAttempt), ("rebuilding", overRebuild)] {
            let ending = make()
            let plain = make()
            let session = ending.currentSession
            ending.beginEnding(generation: ending.currentGeneration, error: .reconnectFailed("x"))
            XCTAssertTrue(ending.hasEndedForGood(session: session), name)
            // A reserved close of an established session ends it for good as it is decided
            XCTAssertEqual(plain.hasEndedForGood(session: session), name == "idle", name)

            let firstReady = start {
                try await ending.waitForFirstReady()
            }
            await assertThrew(firstReady, .notConnected)
            let outcome = start {
                try await ending.waitForRecoveryOutcome()
            }
            if ending.isRecoveryUnderWay {
                await assertThrew(outcome, .notConnected)
            } else {
                // Nothing under way to wait for: it returns at once, as without the end
                await assertReturned(outcome)
            }

            XCTAssertEqual(ending.isRecovering, plain.isRecovering, name)
            XCTAssertEqual(ending.isRecoveryUnderWay, plain.isRecoveryUnderWay, name)
            XCTAssertEqual(ending.claimLeaveDuringRebuild(), plain.claimLeaveDuringRebuild(), name)
            for loss in Self.allLosses {
                XCTAssertEqual(ending.decide(loss), plain.decide(loss), "\(name): \(loss)")
            }
            XCTAssertEqual(ending.requestLeave(), plain.requestLeave(), name)
            XCTAssertEqual(ending.currentState, plain.currentState, name)
        }
    }

    func test_endingForGood_isClearedByTheReset() async {
        let lifecycle = recoveringLifecycle()
        lifecycle.beginEnding(generation: lifecycle.currentGeneration, error: .reconnectFailed("x"))
        lifecycle.ended()

        lifecycle.beginConnect()
        _ = lifecycle.setupReplyReceived()
        XCTAssertEqual(lifecycle.connectSucceeded(), .connected)
        let firstReady = start {
            try await lifecycle.waitForFirstReady()
        }
        await assertStillWaiting(firstReady)
        lifecycle.releaseConnectAtReady()
        await assertReturned(firstReady)
    }

    // MARK: - connect() waiting for a recovery

    func test_waitForRecoveryOutcome_returnsAtOnceWithNoRecoveryUnderWay() async {
        let makers: [() -> ConnectionLifecycle] = [{ ConnectionLifecycle() }, { self.connectedLifecycle() }]
        for make in makers {
            let lifecycle = make()
            let connect = start {
                try await lifecycle.waitForRecoveryOutcome()
            }
            await assertReturned(connect)
        }
    }

    func test_waitForRecoveryOutcome_waitsDuringTheRepublish() async {
        let lifecycle = republishingLifecycle()
        let connect = start {
            try await lifecycle.waitForRecoveryOutcome()
        }
        await assertStillWaiting(connect)

        XCTAssertTrue(lifecycle.recoveryComplete(recovery: lifecycle.currentRecovery))

        await assertReturned(connect)
    }

    func test_beginConnect_failsTheCallsWaitingForTheOldSession() async {
        let lifecycle = recoveringLifecycle()
        let connect = start {
            try await lifecycle.waitForRecoveryOutcome()
        }
        await assertStillWaiting(connect)

        lifecycle.beginConnect()

        await assertThrew(connect, .notConnected)
        assertState(lifecycle, .connecting)
    }

    // MARK: - connect() waiting for the first ready

    func test_waitForFirstReady_returnsWhenTheFirstReadyIsDeliveredOrAtOnceIfItWas() async {
        let lifecycle = connectedLifecycle()
        let connect = start {
            try await lifecycle.waitForFirstReady()
        }
        await assertStillWaiting(connect)

        lifecycle.releaseConnectAtReady()

        await assertReturned(connect)
        let again = start {
            try await lifecycle.waitForFirstReady()
        }
        await assertReturned(again)
    }

    func test_waitForFirstReady_withNoSessionThrowsNotConnected() async {
        let idle = ConnectionLifecycle()
        let fromIdle = start {
            try await idle.waitForFirstReady()
        }
        await assertThrew(fromIdle, .notConnected)

        let connecting = ConnectionLifecycle()
        connecting.beginConnect()
        let fromConnecting = start {
            try await connecting.waitForFirstReady()
        }
        await assertThrew(fromConnecting, .notConnected)
    }

    func test_waitForFirstReady_aLossBeforeReadySettlesItWithTheRecovery() async {
        let lifecycle = connectedLifecycle()
        let connect = start {
            try await lifecycle.waitForFirstReady()
        }
        await assertStillWaiting(connect)

        XCTAssertEqual(lifecycle.decide(Self.nonTerminalLoss), .startRecovery)
        lifecycle.releaseConnectAtReady()
        await assertStillWaiting(connect)
        XCTAssertTrue(lifecycle.claimReconnecting())
        _ = lifecycle.nextAttempt()
        lifecycle.beginRebuild()
        XCTAssertEqual(lifecycle.settleRebuild(), .back)
        XCTAssertTrue(lifecycle.recoveryComplete(recovery: lifecycle.currentRecovery))

        await assertReturned(connect)
    }

    func test_waitForFirstReady_duringARecoveryOrTheRepublishWaitsForItsOutcome() async {
        let recovering = recoveringLifecycle()
        let duringRecovery = start {
            try await recovering.waitForFirstReady()
        }
        await assertStillWaiting(duringRecovery)
        recovering.ended()
        await assertThrew(duringRecovery, .notConnected)

        let republishing = republishingLifecycle()
        let duringRepublish = start {
            try await republishing.waitForFirstReady()
        }
        await assertStillWaiting(duringRepublish)
        XCTAssertTrue(republishing.recoveryComplete(recovery: republishing.currentRecovery))
        await assertReturned(duringRepublish)
    }

    func test_waitForFirstReady_aReservedCloseBeforeReadyFailsItWithTheTerminalErrorAsTheEndBegins() async {
        let lifecycle = connectedLifecycle()
        let connect = start {
            try await lifecycle.waitForFirstReady()
        }
        await assertStillWaiting(connect)
        let generation = lifecycle.currentGeneration

        XCTAssertEqual(lifecycle.decide(Self.terminalLoss), .endSession)
        await assertStillWaiting(connect)
        // The client begins the end with the generation it reads after the decision
        lifecycle.beginEnding(generation: lifecycle.currentGeneration, error: .nonRetryableClose(4401))

        await assertThrew(connect, .nonRetryableClose(4401))
        XCTAssertNotEqual(lifecycle.currentGeneration, generation)
    }

    func test_waitForFirstReady_disconnectFailsItWithNotConnected() async {
        let lifecycle = connectedLifecycle()
        let connect = start {
            try await lifecycle.waitForFirstReady()
        }
        await assertStillWaiting(connect)

        lifecycle.requestLeave()

        await assertThrew(connect, .notConnected)
        let afterLeave = start {
            try await lifecycle.waitForFirstReady()
        }
        await assertThrew(afterLeave, .notConnected)
    }

    // MARK: - The pause between attempts

    func test_pause_endsAtTheDeadlineOrEarlierWhenCutShortOrOnANewSession() async {
        let clock = ManualRecoveryClock()
        let lifecycle = recoveringLifecycle()

        let atDeadline = start {
            await lifecycle.pause(until: clock.now().addingTimeInterval(5), clock: clock)
        }
        await clock.waitForSleepers(1)
        clock.advance(by: 4)
        await assertStillWaiting(atDeadline)
        clock.advance(by: 1)
        await assertReturned(atDeadline)

        let cut = start {
            await lifecycle.pause(until: clock.now().addingTimeInterval(5), clock: clock)
        }
        await clock.waitForSleepers(1)
        lifecycle.cutPauseShort()
        await assertReturned(cut)

        let reset = start {
            await lifecycle.pause(until: clock.now().addingTimeInterval(5), clock: clock)
        }
        await clock.waitForSleepers(1)
        lifecycle.beginConnect()
        await assertReturned(reset)
    }

    func test_cutPauseShort_withNoPauseDoesNothing() {
        let lifecycle = recoveringLifecycle()
        lifecycle.cutPauseShort()
        assertState(lifecycle, .recovering)
    }
}
