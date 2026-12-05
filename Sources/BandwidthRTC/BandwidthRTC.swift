import AVFoundation
import Foundation
import WebRTC

/// Classify a rejected-handshake HTTP status into the error it represents: 403 (invalid token)
/// and 409 (another device holds the endpoint). nil for any other status, including none at all.
private func classifyFatalHandshake(_ statusCode: Int?) -> BandwidthRTCError? {
    switch statusCode {
    case 403: return .invalidToken
    case 409: return .endpointOccupied
    default: return nil
    }
}

/// The HTTP status of the most recent refused WebSocket upgrade, read when a recovery that ran
/// out of time says why. Written from the WebSocket close event, read from the recovery loop.
private final class LastCloseStatus: @unchecked Sendable {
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
private final class RecoveryTaskSlot: @unchecked Sendable {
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
private final class AbandonFlag: @unchecked Sendable {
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
private enum RecoveryAttemptOutcome {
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

/// Main entry point for the Bandwidth BRTC SDK.
///
/// Usage:
/// ```swift
/// let brtc = BandwidthRTCClient()
/// brtc.onStreamAvailable = { stream in
///     // Handle remote audio streams
/// }
/// try await brtc.connect(authParams: .init(endpointToken: jwt))
/// let localStream = try await brtc.publish(audio: true)
/// ```
///
/// ## Where each callback is called
///
/// | Callback | Queue |
/// |---|---|
/// | `onStreamAvailable` | The main queue: for a new call, and for a call that became new during a recovery (announced after `onReconnected`). |
/// | `onStreamUnavailable` | The main queue: for a call that ends, and for a call that did not come back from a recovery. At a terminal end (just before the terminal `onDisconnected`): a background task of the SDK, the same one as that `onDisconnected`. |
/// | `onStreamRecovered` | The main queue. |
/// | `onReconnecting` | The main queue. |
/// | `onReconnected` | The main queue. |
/// | `onReady` | The signaling client's actor, a background thread; also when the session's first `ready` arrives on a recovery's connection. That one may come before `onReconnected`, which is on the main queue: their order is not fixed. |
/// | `onDisconnected` | At a terminal end (`.reconnectFailed`, `.nonRetryableClose`): a background task of the SDK, never the main queue. `.publishFailed`: a background queue, after the recovery's other callbacks have run. |
/// | `onRemoteDisconnected` | Never called (deprecated). |
/// | `onLocalAudioLevel`, `onRemoteAudioLevel` | The main queue. |
/// | `onDtmfSent` | The thread that called `sendDtmf`, before it returns. |
/// | `getCallStats` completion | The main queue; on the calling thread, before it returns, when there is no session. |
///
/// A completed recovery reports on the main queue, in this order: `onStreamUnavailable` for each
/// call that did not come back, `onStreamRecovered` for each that did, `onReconnected`, then
/// `onStreamAvailable` for each call that became new during the recovery. The session is back
/// before the first of them runs, so an action made inside any of them is sent. Once
/// `disconnect()` has started running none of them is delivered, also when it was already
/// waiting on the main queue. The batch is one block on the main queue, so a
/// `Task { await disconnect() }` started from inside one of them on the main actor starts running
/// after the rest of the batch has been delivered; from another Task, some of the rest may come
/// first.
///
/// An `onReconnecting` still waiting on the main queue when the session ends for good is not
/// delivered. Known limit: while the application keeps the main queue busy, the callbacks of a
/// completed recovery still waiting there are not ordered against the terminal end of a later
/// loss (its `onStreamUnavailable` calls and `onDisconnected`, which are not on the main queue),
/// and can arrive after it.
public final class BandwidthRTCClient: @unchecked Sendable {

    // MARK: - Public Callbacks

    /// Called once per remote call stream, with a stream the SDK owns for the life of that call.
    /// The same stream (equal value, same `mediaStream` object) stays valid across a recovered
    /// connection; a stream that survives a recovery gets `onStreamRecovered`, never a second
    /// `onStreamAvailable`. A stream that becomes new while the session is recovering is
    /// announced once the recovery has completed, after `onReconnected`, and not at all if it
    /// ends first or the recovery fails. It can fire at any time, including just after
    /// `hangupConnection()`: present or hang up every stream.
    public var onStreamAvailable: (@Sendable (RtcStream) -> Void)?

    /// Called when a remote call stream has ended, with its stream id. Exactly once per stream.
    public var onStreamUnavailable: (@Sendable (String) -> Void)?

    /// Called once per surviving call stream after a lost connection was recovered, once the new
    /// remote audio is attached to the stream the application already holds. Nothing for the
    /// application to do; audio resumes through the same stream.
    public var onStreamRecovered: (@Sendable (StreamRecoveredEvent) -> Void)?

    /// Called once per session, at the first `ready` notification the server sends for it, with
    /// what that notification carries. That one may arrive on a recovery's connection, when the
    /// session's first connection was lost before its `ready`. Not called again for a later
    /// `ready` on the same session, also not after a recovery, which continues the same session.
    public var onReady: (@Sendable (ReadyMetadata) -> Void)?

    /// Called once when a lost connection starts a recovery: the SDK is reconnecting the session
    /// with the same device id, for up to `RtcOptions.recoveryWindow`. Not called again for the
    /// later attempts of that recovery, nor for a loss before the recovery has completed; exactly
    /// one `onReconnected` (the session is back) or one terminal `onDisconnected` follows. While
    /// recovering, an action such as `hangupConnection()` or `publish()` fails at once with
    /// `notConnected`. Never called after `disconnect()`.
    /// Called on the main queue. It may run just after the first attempt has started; the session
    /// is still recovering then, and the state it reads is the same.
    public var onReconnecting: (@Sendable () -> Void)?

    /// Called once when a recovery has completed and the session is back: after the
    /// `onStreamUnavailable` / `onStreamRecovered` calls for the call streams held at the loss,
    /// and before the `onStreamAvailable` of any call offered while the session was recovering.
    /// Also called when no stream survived the outage, and when the gateway did not know recovery
    /// and the session was set up again on the same connection. Not called for a recovery that
    /// fails (that ends with `onDisconnected`), nor after `disconnect()`.
    /// Called on the main queue, like the `onStreamRecovered` calls before it.
    public var onReconnected: (@Sendable () -> Void)?

    /// Never called. It used to fire on a subscribe ICE disconnect, which is usually transient
    /// and is not a hang-up. A lost connection is recovered by the SDK and reported through
    /// `onReconnecting` / `onReconnected`; a call that ended is reported through
    /// `onStreamUnavailable`.
    @available(*, deprecated, message: "Never called. Use onReconnecting and onReconnected for a lost connection, and onStreamUnavailable for a call that ended.")
    public var onRemoteDisconnected: (@Sendable () -> Void)?

    /// Called when the session needs the application's attention because the SDK could not
    /// repair it by itself. A lost connection is not reported here on its own: the SDK recovers
    /// the session, reconnecting with the same device id for `RtcOptions.recoveryWindow` (60 s by
    /// default). This fires for:
    /// - `.reconnectFailed(cause)`: the recovery window ended without a recovery (the cause names
    ///   an HTTP 403 or 409 refusal when there was one). The session has ended; `isConnected` is
    ///   false. Every call stream got `onStreamUnavailable` first.
    /// - `.nonRetryableClose(code)`: the gateway closed with a code reserved for "do not retry"
    ///   (4401, 4409). The session has ended; every call stream got `onStreamUnavailable` first.
    /// - `.publishFailed`: the session came back but previously published streams could not be
    ///   restored. `isConnected` is still true; call `publish()` again.
    public var onDisconnected: (@Sendable (BandwidthRTCError) -> Void)?

    /// Called with Float32 audio samples for visualization after each mic capture or file chunk.
    /// Array contains 480+ samples (10ms+ at 48kHz).
    public var onLocalAudioLevel: (@Sendable ([Float32]) -> Void)?

    /// Called with Float32 audio samples for visualization after each remote audio playout chunk.
    /// Array contains 480+ samples (10ms+ at 48kHz).
    public var onRemoteAudioLevel: (@Sendable ([Float32]) -> Void)?

    /// Called once per DTMF tone queued for local playback on a published stream (see `sendDtmf`).
    public var onDtmfSent: (@Sendable (DtmfSentEvent) -> Void)?

    // MARK: - Internal Components

    /// Identifies this SDK instance to the gateway, which derives the device identity from it.
    /// Generated with the instance and never changed: the application's own connects and every
    /// recovery connect use the same id. Each session builds a new SignalingClient (the previous
    /// one is dropped when its session is torn down), so the id lives here rather than in the
    /// signaling client.
    /// Internal (not public) so unit tests can read it.
    let uniqueId = UUID().uuidString

    var signaling: (any SignalingClientProtocol)?
    /// Test seam: lets unit tests capture the gateway URL (and so the `uniqueId` query param) that
    /// the real `SignalingClient` builds, without opening a network connection. `nil` in production,
    /// which keeps `SignalingClient`'s own default URLSession-backed factory.
    var webSocketFactory: ((URL) -> (any WebSocketProtocol, URLSession?))?
    /// Test seam: runs on the recovery task in completeRecovery just before the one step that
    /// decides whether the application has left or the session is marked back. nil in production.
    var beforeSessionMarkedBack: (() -> Void)?
    var peerConnectionManager: (any PeerConnectionManagerProtocol)?
    private var options: RtcOptions?
    private var authParams: RtcAuthParams?

    // Custom ADM — owns mic capture and remote audio playout
    public private(set) var mixingDevice: MixingAudioDevice?

    // MARK: - State

    /// True while the session is established. False from the moment `disconnect()` is called, and
    /// from a lost connection until the recovery completes: it reads true again just before that
    /// recovery's `onStreamUnavailable` / `onStreamRecovered` calls and `onReconnected`, so an
    /// action made inside them is sent. A read of the connection lifecycle's state.
    public var isConnected: Bool {
        return lifecycle.isConnected
    }
    /// True while an outbound or inbound call is active.
    /// Guards against processing stale SDP offers after hangup.
    private(set) var hasActiveCall = false
    /// Set when disconnect() during a recovery released the audio device while the peer
    /// connection manager built on it stays for the background attempts. A connect() before those
    /// attempts finish then builds a new manager (and device) instead of reusing that one.
    private var audioDeviceReleasedForLeave = false

    /// The connection lifecycle: connected, recovering, or no session. Every lost connection goes through `connectionLost(_:)`, which asks
    /// it what to do.
    let lifecycle = ConnectionLifecycle()

    /// Sole owner of the remote call streams handed to the application; see `CallStreamRegistry`.
    let callStreams = CallStreamRegistry()

    /// Reports a lost connection when the gateway's data-channel heartbeat stops.
    private let heartbeatWatchdog = HeartbeatWatchdog()

    private let lastCloseStatus = LastCloseStatus()
    private let recoveryTask = RecoveryTaskSlot()

    /// Gateway offers waiting or being applied; a recovery completes only once there are none.
    private let gatewayOffers = GatewayOfferTracker()

    /// Wall clock for the recovery window, pause and heartbeat timeout. A seam for tests.
    var recoveryClock: RecoveryClock = SystemRecoveryClock()

    /// Reports OS network changes. A no-op for clients built by the internal test init.
    var networkMonitor: NetworkPathMonitoring = SystemNetworkPathMonitor()

    /// Remote track id to subscribe mid, collected from the peers before each reset, so a
    /// recovery can present `{streamId, mid}` for every call stream it holds.
    private let knownMidsLock = NSLock()
    private var knownMids: [String: String] = [:]

    /// Serializes everything that touches the publishing peer connection's transceivers and
    /// negotiation state: `publish()`'s attach+negotiate, `unpublish()`'s track removal and
    /// renegotiation, `republishRetainedStreams()`, and a gateway-initiated ICE-restart offer on
    /// the publish side. Without this, e.g. an unpublish racing a publish could renegotiate
    /// before the new track is attached, or remove a transceiver mid-offer.
    private let publishLock = AsyncMutex()

    /// How often the call stats snapshot is written to the debug log while connected. Overridable
    /// so tests do not have to wait five minutes.
    var callStatsTraceInterval: TimeInterval = 5 * 60

    /// How often the call stats snapshot is written to the debug log while a call stream is
    /// active. Runs independently of the 5-minute trace, so both may log at the same moment.
    /// Overridable so tests do not have to wait ten seconds.
    var inCallStatsTraceInterval: TimeInterval = 10

    /// A stats read that has not completed by now is reported and dropped. A peer connection can
    /// be closed with a read in flight, in which case its callback may never fire. Overridable so
    /// tests do not have to wait for it.
    var callStatsReadTimeout: TimeInterval = 1

    /// Periodic call stats trace; running exactly while a session is established.
    private var callStatsTraceTask: Task<Void, Never>?

    /// Previous traced snapshot; lets each trace carry bitrates computed over the trace interval.
    private let callStatsLock = NSLock()
    private var tracedCallStats: CallStatsSnapshot?
    private var lastTracedCallStats: CallStatsSnapshot? {
        get {
            callStatsLock.lock()
            defer { callStatsLock.unlock() }
            return tracedCallStats
        }
        set {
            callStatsLock.lock()
            defer { callStatsLock.unlock() }
            tracedCallStats = newValue
        }
    }

    /// Guards the in-call trace state below: the stream callbacks arrive on the main queue while
    /// teardown runs wherever the application or the reconnect loop happens to be, and "first
    /// stream starts the trace, last stream ends it" has to be decided atomically.
    private let inCallLock = NSLock()

    /// Ids of the subscribe call streams currently available. The in-call trace runs exactly
    /// while this is non-empty.
    private var activeCallStreamIds: Set<String> = []
    private var inCallStatsTraceTask: Task<Void, Never>?

    /// Own baseline, separate from the 5-minute trace's, so each trace's bitrates span its own interval.
    private var tracedInCallStats: CallStatsSnapshot?

    /// Snapshot read just before the latest subscribe re-offer was applied. The gateway ends a
    /// call with a re-offer that removes its track, so this is the last one that still has the
    /// call's inbound stats. Guarded by `inCallLock`.
    private var preOfferInCallStats: CallStatsSnapshot?
    private var lastTracedInCallStats: CallStatsSnapshot? {
        get {
            inCallLock.lock()
            defer { inCallLock.unlock() }
            return tracedInCallStats
        }
        set {
            inCallLock.lock()
            defer { inCallLock.unlock() }
            tracedInCallStats = newValue
        }
    }

    /// Whether the CallKit-managed `AVAudioSession` is currently active.
    /// Stored on the client rather than `MixingAudioDevice` because CallKit's `didActivate`
    /// can arrive before `connect()` creates a device — e.g. an incoming call answered from
    /// the lock screen. Only meaningful when `AudioProcessingOptions.manualAudioSessionActivation`
    /// is enabled; otherwise unused.
    private(set) var isAudioSessionActive = false

    // No pending SDP offers — both are answered during connect() init.

    // MARK: - Init

    public init(logLevel: LogLevel = .warn) {
        Logger.shared.level = logLevel
    }

    /// Internal init for testing — injects mock signaling, peer connection manager, and audio device.
    init(
        logLevel: LogLevel = .warn,
        signaling: (any SignalingClientProtocol)?,
        peerConnectionManager: (any PeerConnectionManagerProtocol)?,
        audioDevice: (any RTCAudioDevice)? = nil
    ) {
        Logger.shared.level = logLevel
        self.signaling = signaling
        self.peerConnectionManager = peerConnectionManager
        // Tests must not react to the build machine's real network changes
        self.networkMonitor = NoopNetworkPathMonitor()
        if let audioDevice = audioDevice {
            self.mixingDevice = audioDevice as? MixingAudioDevice
        }
    }

    // MARK: - Connection

    /// Connect to the BRTC platform using a JWT endpoint token. Called while the SDK is
    /// recovering a lost connection, it starts nothing new and returns (or throws) with the
    /// outcome of that recovery.
    ///
    /// Returns once the session is set up and the server's first `ready` for it has arrived
    /// (after `onReady`), with no time limit on that wait. Actions can be made as soon as the setup
    /// has finished, also while this call still waits for `ready`. A loss after the setup reply and
    /// before `ready` is recovered inside this call, which returns once the session is back.
    /// `disconnect()` while this call waits makes it throw `notConnected`.
    ///
    /// When the connection closes while this call is setting the session up: before the server's
    /// reply to the setup has reached the SDK, the call throws and nothing else happens; after
    /// that reply, the session exists, so the SDK recovers it like any lost connection
    /// (`onReconnecting`), and the call returns once the session is back or throws the terminal
    /// error (the one `onDisconnected` gets) if it cannot be recovered. A close with a code reserved for "do not come back" (4401, 4409) after that reply
    /// ends the session as it does for an established one (`onDisconnected` with
    /// `.nonRetryableClose`), and the call throws.
    public func connect(authParams: RtcAuthParams, options: RtcOptions? = nil) async throws {
        // Refused while a session is up, and while disconnect() is still tearing one down
        guard !isConnected, !lifecycle.isTearingDown else {
            throw BandwidthRTCError.alreadyConnected
        }
        // While a recovery is running, connect() starts nothing new: it settles with that outcome, returning once the session is back and
        // throwing if the session ends. The recovery, its window and its attempt count are left
        // as they are.
        // After the application's disconnect() it starts a new session instead: the background
        // attempts that only owed a leave stop at once, and nothing of the old session is sent
        // or reported
        let leaveOwed = lifecycle.isRecovering && lifecycle.isLeaveRequested
        if lifecycle.isRecoveryUnderWay && !leaveOwed {
            Logger.shared.info("connect() called during recovery - waiting for its outcome")
            try await lifecycle.waitForRecoveryOutcome()
            return
        }
        lifecycle.beginConnect()
        await stopRecoveryTask()
        if leaveOwed {
            Logger.shared.info("connect() after disconnect() during a recovery - a new session; no leave for the old one")
            endAllCallStreams(reportUnavailable: false)
            knownMidsLock.lock()
            knownMids.removeAll()
            knownMidsLock.unlock()
            if audioDeviceReleasedForLeave {
                // disconnect() released the audio device the previous peers were built on: the
                // new session builds a new peer connection manager with a new device
                peerConnectionManager?.cleanup()
                peerConnectionManager = nil
                audioDeviceReleasedForLeave = false
            }
        }

        self.options = options
        self.authParams = authParams
        lastCloseStatus.set(nil)

        let outcome: SetupOutcome
        do {
            outcome = try await establishSession()
        } catch {
            lifecycle.connectFailed()
            throw error
        }
        if outcome == .left {
            // disconnect() was called while this call set the session up; its teardown has run
            // or is running, and the session stays down
            Logger.shared.info("connect() set the session up after disconnect() was called - not connected")
            throw BandwidthRTCError.notConnected
        }
        if outcome == .handedOver {
            // The connection was lost after the setup reply, and the loss started a recovery (or,
            // for a reserved close, the end of the session). This call has stopped using the
            // session; the recovery makes its first attempt once this call is waiting for its
            // outcome, and the end tears the session down once this call has stopped.
            Logger.shared.warn("Connection lost during connect(), after the setup reply - connect() settles with what that loss started")
            try await lifecycle.waitForRecoveryOutcome(releasingConnect: true)
            networkMonitor.start { [weak self] event in
                self?.handleNetworkEvent(event)
            }
            return
        }
        // The session is set up; connect() returns at its first `ready`. Until then a loss is
        // recovered inside this call (the network path monitor runs from here, so a network
        // change is one), which settles with that recovery's outcome. Actions are sent meanwhile.
        networkMonitor.start { [weak self] event in
            self?.handleNetworkEvent(event)
        }
        try await lifecycle.waitForFirstReady()
    }

    /// How the application's connect() ended its setup, when it did not fail.
    private enum SetupOutcome {
        /// The session is set up and the client reads connected.
        case connected
        /// The connection was lost after the setup reply and a recovery has started: connect()
        /// settles with that recovery's outcome.
        case handedOver
        /// The application called disconnect() during the setup: connect() fails with
        /// `notConnected` and the session stays down.
        case left
    }

    /// Open the websocket, (re)build the peer connections, and complete the initial SDP handshake.
    /// Used by the application's `connect()`.
    private func establishSession() async throws -> SetupOutcome {
        guard let authParams else { throw BandwidthRTCError.notConnected }

        let sig = signalingClient()

        do {
            try await negotiateSession(sig: sig, authParams: authParams)
        } catch {
            if lifecycle.isSetupAnswered {
                // A close behind this failure has been decided before it is judged
                await sig.waitUntilCloseProcessed()
            }
            if lifecycle.claimConnectHandOver() {
                // A loss after the setup reply started a recovery: the session and its socket are
                // the recovery's now, and nothing is sent on it from here
                return .handedOver
            }
            // sig.connect() flips SignalingClient's own isConnected before any RPC exchange
            // happens, so a failure anywhere after that point would otherwise leave it
            // internally marked connected - poisoning every later attempt, whether another
            // connect() or a recovery, with an instant alreadyConnected instead of a real retry.
            // Disconnect it so the same instance (real, or the injected mock in tests) is clean
            // for whatever tries next.
            await sig.disconnect()
            throw error
        }
        switch lifecycle.connectSucceeded() {
        case .connected:
            return .connected
        case .handedOver:
            // Lost after the setup reply, once the setup had finished: the recovery settles it
            return .handedOver
        case .left:
            return .left
        }
    }

    /// The injected signaling client, or a new one carrying this instance's `uniqueId`.
    private func signalingClient() -> any SignalingClientProtocol {
        if let existing = self.signaling {
            return existing
        }
        let newSig: SignalingClient
        if let webSocketFactory = self.webSocketFactory {
            newSig = SignalingClient(webSocketFactory: webSocketFactory, uniqueId: uniqueId)
        } else {
            newSig = SignalingClient(uniqueId: uniqueId)
        }
        self.signaling = newSig
        return newSig
    }

    private func negotiateSession(sig: any SignalingClientProtocol, authParams: RtcAuthParams) async throws {
        // Register event handlers before connecting
        await registerEventHandlers(on: sig)

        // Connect WebSocket. The setup's requests are bound to this connection
        // (`SignalingRequestOrigin`).
        let connection = try await sig.connect(authParams: authParams, options: options, recoverAttempt: nil)

        // A reconnect is about to close the previous session's peer connections
        await endCallStatsTrace(reason: "reconnect")
        // The old call streams never fire onStreamUnavailable once their peer connections close
        await endInCallStatsTrace(reason: "reconnect")
        let pcMgr = try preparePeerConnectionManager()
        wirePeerCallbacks(pcMgr)

        // Send setMediaPreferences to initiate the signaling flow.
        // The server responds with endpointId, deviceId, publishSdpOffer, and subscribeSdpOffer.
        let autoAccept = options?.autoAccept ?? true
        let mediaResult = try await SignalingRequestOrigin.boundTo(connection) {
            try await sig.setMediaPreferences(autoAccept: autoAccept)
        }
        // The setup reply has reached the SDK: from here on a lost connection starts a recovery,
        // which connect() settles with. A close reported just before this point came after the
        // reply was read, and is reported again now.
        if let closeAfterTheReply = lifecycle.setupReplyReceived() {
            connectionLost(closeAfterTheReply)
        }
        Logger.shared.debug("setMediaPreferences result: endpoint=\(mediaResult.endpointId ?? "nil"), hasPublishOffer=\(mediaResult.publishSdpOffer != nil), hasSubscribeOffer=\(mediaResult.subscribeSdpOffer != nil), autoAccept=\(autoAccept)")

        // Answer BOTH initial SDP offers immediately (no tracks).
        // This establishes both peer connections, ICE, DTLS, and data channels right away.
        try await answerInitialOffers(
            publishOffer: mediaResult.publishSdpOffer,
            subscribeOffer: mediaResult.subscribeSdpOffer,
            pcMgr: pcMgr,
            sig: sig,
            connection: connection
        )

        // The client reads connected once connect() has finished (`establishSession`)
        hasActiveCall = true
        Logger.shared.info("Connected to BRTC (endpoint=\(mediaResult.endpointId ?? "unknown"))")
        startCallStatsTrace()
        // onReady is called for the gateway's `ready` notification, not here
    }

    /// Answers the offers of a setMediaPreferences or recoverSession answer. The subscribe offer's
    /// caller details (trackMetadata, streamMetadata) go to the subscribing peer with it, so a call
    /// it carries is reported with them.
    private func answerInitialOffers(
        publishOffer: SdpOffer?,
        subscribeOffer: SdpOffer?,
        pcMgr: any PeerConnectionManagerProtocol,
        sig: any SignalingClientProtocol,
        connection: Int
    ) async throws {
        if let publishOffer {
            Logger.shared.debug("Answering initial publish SDP offer (no tracks)...")
            let publishAnswer = try await pcMgr.answerInitialOffer(sdpOffer: publishOffer.sdpOffer, pcType: .publish, metadata: nil, streamMetadata: nil)
            try await SignalingRequestOrigin.boundTo(connection) {
                try await sig.answerSdp(sdpAnswer: publishAnswer, peerType: "publish")
            }
            Logger.shared.debug("Initial publish SDP answer sent")
        }

        if let subscribeOffer {
            Logger.shared.debug("Answering initial subscribe SDP offer...")
            let subscribeAnswer = try await pcMgr.answerInitialOffer(
                sdpOffer: subscribeOffer.sdpOffer,
                pcType: .subscribe,
                metadata: subscribeOffer.trackMetadata,
                streamMetadata: subscribeOffer.streamMetadata
            )
            try await SignalingRequestOrigin.boundTo(connection) {
                try await sig.answerSdp(sdpAnswer: subscribeAnswer, peerType: "subscribe")
            }
            Logger.shared.debug("Initial subscribe SDP answer sent")
        }
    }

    /// Wires the peer connection manager's callbacks to this client. Idempotent; called whenever
    /// the peers are (re)built.
    private func wirePeerCallbacks(_ pcMgr: any PeerConnectionManagerProtocol) {
        pcMgr.onStreamAvailable = { [weak self] stream, mediaTypes, trackMetadata in
            self?.remoteStreamAdded(stream, mediaTypes: mediaTypes, metadata: trackMetadata)
        }
        pcMgr.onStreamUnavailable = { [weak self] streamId in
            self?.remoteStreamRemoved(streamId)
        }
        pcMgr.onDtmfSent = { [weak self] event in
            self?.onDtmfSent?(event)
        }
        pcMgr.onSubscribingIceConnectionStateChange = { [weak self] state in
            self?.peerIceStateChanged(state, peer: "subscribe")
        }
        pcMgr.onPublishingIceConnectionStateChange = { [weak self] state in
            self?.peerIceStateChanged(state, peer: "publish")
        }
        pcMgr.onHeartbeat = { [weak self] in
            self?.gatewayHeartbeat()
        }
    }

    /// Reuse the existing peer connection manager (rebuilding its peer connections) or create one.
    /// Reusing keeps the factory, the audio device, and the retained published streams alive, and
    /// closing the dead peer connections before opening new ones is what stops repeated reconnects
    /// from leaking them.
    private func preparePeerConnectionManager() throws -> any PeerConnectionManagerProtocol {
        if let existing = peerConnectionManager {
            try resetPeerConnections(of: existing)
            return existing
        }

        // Create the custom ADM - it owns audio session config, mic capture, and playout
        let mixing = MixingAudioDevice(
            audioOptions: options?.audioProcessing ?? AudioProcessingOptions(),
            isSessionActive: isAudioSessionActive
        )
        mixing.onLocalAudioLevel = { [weak self] samples in self?.onLocalAudioLevel?(samples) }
        mixing.onRemoteAudioLevel = { [weak self] samples in self?.onRemoteAudioLevel?(samples) }
        self.mixingDevice = mixing

        // Set up peer connections with the custom ADM
        let newPCMgr = PeerConnectionManager(options: options, audioDevice: mixing)
        self.peerConnectionManager = newPCMgr
        try newPCMgr.setupPublishingPeerConnection()
        try newPCMgr.setupSubscribingPeerConnection()
        return newPCMgr
    }

    /// Disconnect from the BRTC platform. Returns at once in every state. While the SDK is
    /// recovering a lost connection, local media stops and the audio device is released at once;
    /// the `leave` is sent as soon as the session is back, and if the recovery fails nothing more
    /// is sent (no connection is made just to leave).
    ///
    /// Do not block the main thread waiting for `disconnect()`: on a connected session it reads
    /// the final call stats, whose result is delivered on the main queue. If the main thread is
    /// blocked, that read gives up after its own timeout and `disconnect()` completes after a
    /// short delay.
    public func disconnect() async {
        let was = lifecycle.requestLeave()
        // The generation of the teardown below, for the reset at its end
        let teardown = lifecycle.currentGeneration
        // A recovery waiting for gateway offers to be applied stops waiting (after requestLeave,
        // so a wait that starts from here on sees the leave and does not begin)
        gatewayOffers.releaseWaiters()
        heartbeatWatchdog.disarm()
        networkMonitor.stop()
        if was == .recovering {
            await stopLocalMedia()
            // The attempts that go on only to deliver the leave need signaling alone: the audio
            // device is released now, not when they finish
            if let device = mixingDevice {
                _ = device.terminateDevice()
                mixingDevice = nil
                audioDeviceReleasedForLeave = true
            }
            if lifecycle.claimLeaveDuringRebuild() {
                // recoverSession already answered recovered: true on the recovery socket: the leave goes now,
                // and the rebuild in progress ends without sending anything more
                await signaling?.disconnect()
                Logger.shared.info("Disconnect requested during a recovery's rebuild - leave sent")
                return
            }
            Logger.shared.info("Disconnect requested during recovery - the attempts go on quietly until a leave can be sent")
            return
        }
        await self.cleanupSession()
        // The teardown has finished: a connect() from here on starts a new session. A connect()
        // already moved on to a newer session is left as it is.
        lifecycle.ended(generation: teardown)
        Logger.shared.info("Disconnected from BRTC")
    }

    /// Stops and forgets every published stream's local tracks, without renegotiating.
    private func stopLocalMedia() async {
        guard let pcManager = peerConnectionManager else {
            return
        }
        await publishLock.withLock {
            for streamId in pcManager.publishedStreamIds() {
                pcManager.removeLocalTracks(streamId: streamId)
            }
        }
    }

    // MARK: - Private: Session Cleanup

    /// Tears the session down. `sendLeave` false drops the socket without `leave` (it was already
    /// sent, or there is no session to leave).
    private func cleanupSession(sendLeave: Bool = true) async {
        // Before the peer connections close: the final read has to see them alive
        await endCallStatsTrace(reason: "session cleanup")
        await endInCallStatsTrace(reason: "session cleanup")
        hasActiveCall = false
        heartbeatWatchdog.disarm()
        networkMonitor.stop()
        endAllCallStreams(reportUnavailable: false)
        knownMidsLock.lock()
        knownMids.removeAll()
        knownMidsLock.unlock()
        peerConnectionManager?.cleanup()
        peerConnectionManager = nil
        // Already nil when disconnect() during a recovery released the device
        _ = mixingDevice?.terminateDevice()
        mixingDevice = nil
        audioDeviceReleasedForLeave = false
        if sendLeave {
            await signaling?.disconnect()
        } else {
            await signaling?.abandon()
        }
        signaling = nil
    }

    // MARK: - Private: Call Stats Trace

    private func startCallStatsTrace() {
        // Each session starts a fresh trace: no task or baseline carries over from an earlier one
        stopCallStatsTrace()
        let intervalNanoseconds = UInt64(callStatsTraceInterval * 1_000_000_000)
        callStatsTraceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
                guard !Task.isCancelled, let self else { return }
                let snapshot = await self.traceCallStats(
                    label: "Call stats",
                    pcManager: self.peerConnectionManager,
                    baseline: self.lastTracedCallStats
                )
                // The trace ended while the read was in flight: the result belongs to an earlier session
                guard !Task.isCancelled else { return }
                if let snapshot {
                    self.lastTracedCallStats = snapshot
                }
            }
        }
    }

    private func stopCallStatsTrace() {
        callStatsTraceTask?.cancel()
        callStatsTraceTask = nil
        lastTracedCallStats = nil
    }

    /// Logs one last snapshot and stops the trace. No-op when no trace is running, so every path
    /// that ends a session can call it. Call it before the peer connections close.
    private func endCallStatsTrace(reason: String) async {
        guard callStatsTraceTask != nil else { return }
        let baseline = lastTracedCallStats
        let pcManager = peerConnectionManager
        stopCallStatsTrace()
        _ = await traceCallStats(label: "Final call stats (\(reason))", pcManager: pcManager, baseline: baseline)
    }

    // MARK: - Private: In-Call Stats Trace

    /// A subscribe call stream appeared. The first one starts the trace.
    private func callStreamAvailable(_ streamId: String) {
        inCallLock.lock()
        defer { inCallLock.unlock() }
        let wasIdle = activeCallStreamIds.isEmpty
        activeCallStreamIds.insert(streamId)
        if wasIdle {
            startInCallStatsTraceLocked()
        }
    }

    /// A subscribe call stream went away. The last one ends the trace.
    private func callStreamUnavailable(_ streamId: String) {
        inCallLock.lock()
        let isLastStream = activeCallStreamIds.remove(streamId) != nil && activeCallStreamIds.isEmpty
        let ended = isLastStream ? stopInCallStatsTraceLocked() : (wasRunning: false, baseline: nil, preOffer: nil)
        let pcManager = peerConnectionManager
        inCallLock.unlock()
        guard ended.wasRunning else { return }
        // A fresh read would run after the re-offer removed the call's track and report zeros
        if let preOffer = ended.preOffer {
            Logger.shared.debug("Final in-call stats (call ended): \(preOffer)")
            return
        }
        // The callback is synchronous, so the final read runs detached
        Task { [weak self] in
            _ = await self?.traceCallStats(
                label: "Final in-call stats (call ended)",
                pcManager: pcManager,
                baseline: ended.baseline
            )
        }
    }

    /// Only called on the idle to in-call transition, so no task or baseline is left to reset.
    /// Caller holds `inCallLock`.
    private func startInCallStatsTraceLocked() {
        let intervalNanoseconds = UInt64(inCallStatsTraceInterval * 1_000_000_000)
        inCallStatsTraceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
                guard !Task.isCancelled, let self else { return }
                let snapshot = await self.traceCallStats(
                    label: "In-call stats",
                    pcManager: self.peerConnectionManager,
                    baseline: self.lastTracedInCallStats
                )
                // The trace ended while the read was in flight: the result belongs to an earlier call
                guard !Task.isCancelled else { return }
                if let snapshot {
                    self.lastTracedInCallStats = snapshot
                }
            }
        }
    }

    /// Stops the trace and forgets the active streams. Reports whether a trace was running, the
    /// baseline its final read should use, and the pre-offer snapshot if one was stashed.
    /// Caller holds `inCallLock`.
    private func stopInCallStatsTraceLocked() -> (wasRunning: Bool, baseline: CallStatsSnapshot?, preOffer: CallStatsSnapshot?) {
        let wasRunning = inCallStatsTraceTask != nil
        let baseline = tracedInCallStats
        let preOffer = preOfferInCallStats
        inCallStatsTraceTask?.cancel()
        inCallStatsTraceTask = nil
        tracedInCallStats = nil
        preOfferInCallStats = nil
        activeCallStreamIds.removeAll()
        return (wasRunning, baseline, preOffer)
    }

    /// Reads and stashes a snapshot before a subscribe re-offer is applied, for the final
    /// in-call log if this re-offer ends the call. No-op when the in-call trace is not running.
    private func stashInCallStatsBeforeOffer(pcManager: any PeerConnectionManagerProtocol) async {
        guard let running = runningInCallTrace() else { return }
        let snapshot = await readCallStats(
            label: "In-call stats before subscribe offer",
            pcManager: pcManager,
            baseline: running.baseline
        )
        guard let snapshot else { return }
        storePreOfferInCallStats(snapshot, forTrace: running.task)
    }

    private func runningInCallTrace() -> (task: Task<Void, Never>, baseline: CallStatsSnapshot?)? {
        inCallLock.lock()
        defer { inCallLock.unlock() }
        guard let task = inCallStatsTraceTask else { return nil }
        return (task, tracedInCallStats)
    }

    private func storePreOfferInCallStats(_ snapshot: CallStatsSnapshot, forTrace task: Task<Void, Never>) {
        inCallLock.lock()
        defer { inCallLock.unlock() }
        // The trace ended or restarted while the read was in flight: the result belongs to an earlier call
        if inCallStatsTraceTask == task {
            preOfferInCallStats = snapshot
        }
    }

    /// Same contract as `endCallStatsTrace`, for the in-call trace: logs one last snapshot and
    /// stops it, no-op when it is not running. Also forgets the active call streams. Call it
    /// before the peer connections close.
    private func endInCallStatsTrace(reason: String) async {
        inCallLock.lock()
        let ended = stopInCallStatsTraceLocked()
        let pcManager = peerConnectionManager
        inCallLock.unlock()
        guard ended.wasRunning else { return }
        _ = await traceCallStats(label: "Final in-call stats (\(reason))", pcManager: pcManager, baseline: ended.baseline)
    }

    /// Reads and logs one snapshot. Returns it only when the read completed, so a timed-out read is
    /// reported rather than logged as zeros and never becomes a bitrate baseline.
    private func traceCallStats(
        label: String,
        pcManager: (any PeerConnectionManagerProtocol)?,
        baseline: CallStatsSnapshot?
    ) async -> CallStatsSnapshot? {
        guard let snapshot = await readCallStats(label: label, pcManager: pcManager, baseline: baseline) else {
            return nil
        }
        Logger.shared.debug("\(label): \(snapshot)")
        return snapshot
    }

    /// Reads one snapshot without logging it. Nil when the read timed out or there is no manager.
    private func readCallStats(
        label: String,
        pcManager: (any PeerConnectionManagerProtocol)?,
        baseline: CallStatsSnapshot?
    ) async -> CallStatsSnapshot? {
        // Reads the manager directly, so the trace does not depend on the public API.
        guard let pcManager else {
            Logger.shared.debug("\(label) skipped: no peer connection manager")
            return nil
        }
        let timeout = callStatsReadTimeout
        let snapshot: CallStatsSnapshot? = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            pcManager.getCallStats(
                previousInboundBytes: baseline?.bytesReceived ?? 0,
                previousOutboundBytes: baseline?.bytesSent ?? 0,
                previousTimestamp: baseline?.timestamp ?? 0,
                completion: { once.resume(returning: $0) }
            )
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.resume(returning: nil) }
        }
        guard let snapshot else {
            Logger.shared.warn("\(label) timed out after \(timeout)s")
            return nil
        }
        return snapshot
    }

    // MARK: - Private: Connection Lifecycle

    /// The single entry point for a connection the application did not ask to lose: a socket
    /// close or error, a ping with no reply (which closes the socket), a missed data-channel
    /// heartbeat, a failed peer connection, or the OS reporting the network lost or changed.
    func connectionLost(_ loss: ConnectionLoss) {
        switch lifecycle.decide(loss) {
        case .ignore:
            Logger.shared.debug("Connection loss ignored (\(loss)): no established session")
        case .noteDuringRecovery:
            Logger.shared.debug("Connection loss during recovery (\(loss))")
        case .endSession:
            Logger.shared.error("Session ended by the gateway (\(loss))")
            heartbeatWatchdog.disarm()
            let closeCode: Int?
            if case let .socketClosed(code, _) = loss {
                closeCode = code
            } else {
                closeCode = nil
            }
            let gen = lifecycle.currentGeneration
            let session = lifecycle.currentSession
            // Kept in the recovery task slot so a connect() made before the teardown has finished
            // waits for it (stopRecoveryTask) instead of building a session the teardown would
            // then take apart
            let task = Task { [weak self] in
                guard let self else {
                    return
                }
                await self.endSessionForGood(.nonRetryableClose(closeCode), generation: gen, session: session)
            }
            recoveryTask.set(task, generation: gen)
        case .startRecovery:
            Logger.shared.warn("Connection lost (\(loss)) - recovering the session")
            heartbeatWatchdog.disarm()
            let gen = lifecycle.currentGeneration
            let task = Task { [weak self] in
                guard let self else {
                    return
                }
                await self.runRecovery(generation: gen)
            }
            recoveryTask.set(task, generation: gen)
        }
    }

    /// Recovers the session: attempts one at a time, with the same device id and a rising attempt
    /// number, inside the recovery window. If none succeeded the session ends.
    private func runRecovery(generation gen: Int) async {
        // Started by a loss during the application's connect(), after the setup reply: that
        // connect() may still be using the session. Dropping the socket fails any request it is
        // waiting on; the recovery then waits until connect() has stopped and is waiting for this
        // recovery's outcome. connect() waits for nothing this task holds (only for replies on the
        // dropped socket and for its own local steps), so the two cannot wait on each other.
        if lifecycle.isConnectHandOverPending {
            await signaling?.abandon()
            await lifecycle.waitForConnectHandOver()
            guard lifecycle.isCurrent(gen) else {
                return
            }
        }
        let session = lifecycle.currentSession
        let recovery = lifecycle.currentRecovery
        let clock = recoveryClock
        let window = options?.recoveryWindow ?? RtcOptions().recoveryWindow
        let pause = options?.recoveryAttemptInterval ?? 1

        guard let sig = signaling, let pcm = peerConnectionManager else {
            await endSessionForGood(.reconnectFailed("no session to recover"), generation: gen, session: session)
            return
        }

        // While the old peers still exist: their mids, and the stats traces' final reads
        rememberSubscribeMids(from: pcm)
        // What the recovery reports against: the streams held at the loss, the track each had
        // then (for the old-to-new track id map), and the window. A loss before the previous
        // recovery completed (during its republish) continues it: its baseline and its window
        // carry over.
        let baseline = lifecycle.recoveryBaseline(ifNone: RecoveryBaseline(
            streams: Set(callStreams.heldStreamIds()),
            trackIds: callStreams.heldTrackIds(),
            deadline: clock.now().addingTimeInterval(window)
        ))
        let streamsAtLoss = baseline.streams
        let trackIdsAtLoss = baseline.trackIds
        let deadline = baseline.deadline
        await endCallStatsTrace(reason: "connection lost")
        await endInCallStatsTrace(reason: "connection lost")

        // Queued before the first attempt, once per recovery the application hears of
        reportReconnecting(session: session)

        // The old socket is dropped without `leave`, so a later recoverSession can resume the session
        await sig.abandon()

        // The most recent refusal that names a cause (HTTP 403 or 409), for the terminal error
        var lastRefusal: BandwidthRTCError?
        // A recovery continued after a loss during the previous one's republish may find its
        // window already over: no attempt starts at or after the window's end
        if clock.now() >= deadline {
            await endSessionAfterRecoveryWindow(lastRefusal: lastRefusal, generation: gen, session: session)
            return
        }
        // After the application's disconnect() the attempts go on quietly inside what is left of
        // the window: the session is still held by the gateway, and only a leave is owed
        while lifecycle.isCurrent(gen) {
            let attempt = lifecycle.nextAttempt()
            var attemptConnection: Int?
            var outcome = await runRecoveryAttempt(attempt, sig: sig, deadline: deadline, clock: clock, connection: &attemptConnection)
            if outcome != .recovered {
                lifecycle.endRebuild()
            }
            guard lifecycle.isCurrent(gen) else {
                return
            }
            if lifecycle.isLeaveSentDuringRebuild {
                // disconnect() sent the leave while this attempt rebuilt the peers: whatever the
                // rebuild's outcome, nothing more is sent and nothing reported
                await finishWithoutSession()
                return
            }
            if let code = lifecycle.terminalCloseCode {
                await endSessionForGood(.nonRetryableClose(code), generation: gen, session: session)
                return
            }
            if outcome == .recovered {
                let settled = await completeRecovery(
                    generation: gen,
                    session: session,
                    recovery: recovery,
                    streamsAtLoss: streamsAtLoss,
                    trackIdsAtLoss: trackIdsAtLoss,
                    connection: attemptConnection
                )
                if settled {
                    return
                }
                // The connection was lost again after the attempt's last check, before the
                // session was marked back: a failed attempt of this recovery. Nothing was
                // reported and the streams are as they were; the next attempt presents them again
                await sig.abandon()
                if let code = lifecycle.terminalCloseCode {
                    await endSessionForGood(.nonRetryableClose(code), generation: gen, session: session)
                    return
                }
                outcome = .failed
            }
            if outcome == .closedWithoutSession {
                await finishWithoutSession()
                return
            }
            if outcome == .leaveOwed {
                // The application has left and the gateway has the session again: the leave is
                // sent on this socket and it is closed; nothing is rebuilt and nothing reported
                await cleanupSession()
                lifecycle.ended(generation: gen)
                Logger.shared.info("Disconnected from BRTC (leave sent on a recovery connect)")
                return
            }
            Logger.shared.warn("Recovery attempt \(attempt) ended: \(outcome)")
            if let refusal = classifyFatalHandshake(lastCloseStatus.get()) {
                lastRefusal = refusal
            }
            if !Self.retriesAfter(outcome) {
                // Not followed by another attempt (see retriesAfter): the window ended on an
                // attempt whose socket never opened
                await endSessionAfterRecoveryWindow(lastRefusal: lastRefusal, generation: gen, session: session)
                return
            }
            // No attempt starts at or after the window's end, so an attempt that fails then ends
            // the session at once, and a pause running into the window's end is cut there
            if clock.now() >= deadline {
                await endSessionAfterRecoveryWindow(lastRefusal: lastRefusal, generation: gen, session: session)
                return
            }
            await lifecycle.pause(until: min(clock.now().addingTimeInterval(pause), deadline), clock: clock)
            if clock.now() >= deadline {
                await endSessionAfterRecoveryWindow(lastRefusal: lastRefusal, generation: gen, session: session)
                return
            }
        }
    }

    /// Whether a failed attempt is followed by another inside the window. A gateway that refuses
    /// `recoverSession` (`recovered: false`, or an error reply other than method-not-found) counts
    /// as a failed attempt like any other: the same device id tries again after the pause. This is the one place that decides it.
    private static func retriesAfter(_ outcome: RecoveryAttemptOutcome) -> Bool {
        switch outcome {
        case .failed, .cannotRecover:
            return true
        case .recovered, .abandoned, .leaveOwed, .closedWithoutSession:
            return false
        }
    }

    /// The recovery window ended without a recovery: every held call stream is reported ended,
    /// then the one terminal error.
    private func endSessionAfterRecoveryWindow(lastRefusal: BandwidthRTCError?, generation gen: Int, session: Int) async {
        if lifecycle.isLeaveRequested {
            // The application has left: nothing is sent and nothing reported
            await finishWithoutSession()
            return
        }
        let cause = lastRefusal.map { "\($0.localizedDescription)" } ?? "no recovery within the recovery window"
        Logger.shared.error("Session not recovered: \(cause)")
        await endSessionForGood(.reconnectFailed(cause), generation: gen, session: session)
    }

    /// One recovery connect: the WebSocket with `recover=<attempt>`, `recoverSession` as its first
    /// RPC, then new peers. Succeeds only once both new peers are connected; a loss before that
    /// fails the attempt.
    private func runRecoveryAttempt(
        _ attempt: Int,
        sig: any SignalingClientProtocol,
        deadline: Date,
        clock: RecoveryClock,
        connection attemptConnection: inout Int?
    ) async -> RecoveryAttemptOutcome {
        guard let authParams else {
            return .failed
        }
        // A stream that became new during an earlier attempt of this recovery (or while the
        // previous completion was interrupted) and was never announced goes with that attempt:
        // it is not presented, and if this attempt's answer offers it again it is a stream new to
        // the SDK, with the details of this answer. What is presented is exactly the call streams
        // held, captured at the loss.
        for streamId in callStreams.unannouncedStreamIds() {
            callStreams.release(streamId)
        }
        // The mids of the peers a failed earlier attempt built: a held stream it brought back
        // holds a track negotiated there, and is presented with that track's mid
        if let pcm = peerConnectionManager {
            rememberSubscribeMids(from: pcm)
        }
        let params = recoverSessionParams(attempt: attempt)
        Logger.shared.info("Recovery attempt \(attempt): presenting \(params.publishStreamIds.count) published and \(params.subscribeStreams.count) subscribed stream(s)")

        lastCloseStatus.set(nil)
        // Whatever the previous attempt left behind (a socket whose send failed can still be
        // marked connected) is dropped first, so this connect cannot fail with alreadyConnected
        await sig.abandon()
        // Every request of this attempt (its republish included) is bound to its connection
        // (`SignalingRequestOrigin`): one still pending when this connection is lost is never
        // written on the next attempt's
        let connection: Int
        do {
            connection = try await sig.connect(authParams: authParams, options: options, recoverAttempt: attempt)
        } catch {
            return .failed
        }
        attemptConnection = connection

        // An attempt whose socket has not opened when the window ends is abandoned; one that is
        // open and waiting for the recoverSession reply is left to finish
        let abandoned = AbandonFlag()
        let windowWatch = Task {
            await clock.sleep(until: deadline)
            guard !Task.isCancelled else {
                return
            }
            if await !sig.isSocketOpen() {
                abandoned.set()
                await sig.abandon()
            }
        }
        defer {
            windowWatch.cancel()
        }

        // The offers the new peers are built from: the recovered ones, or, from a gateway that does
        // not know recoverSession, those of the ordinary setup on this same connection
        let publishOffer: SdpOffer?
        let subscribeOffer: SdpOffer?
        do {
            let result = try await SignalingRequestOrigin.boundTo(connection) {
                try await sig.recoverSession(params: params)
            }
            windowWatch.cancel()
            guard result.recovered == true else {
                Logger.shared.warn("Gateway cannot recover the session (\(result.reason ?? "no reason"))")
                await sig.abandon()
                return .cannotRecover
            }
            if lifecycle.isLeaveRequested {
                return .leaveOwed
            }
            publishOffer = result.publishSdpOffer
            subscribeOffer = result.subscribeSdpOffer
            lifecycle.beginRebuild()
        } catch BandwidthRTCError.rpcError(let code, _) where code == Self.jsonRpcMethodNotFound {
            windowWatch.cancel()
            if lifecycle.isLeaveRequested {
                // Only a leave is owed, and this connection holds no session to leave: it is
                // closed with no setup and no leave, and the attempts stop
                await sig.abandon()
                return .closedWithoutSession
            }
            // A server without session recovery: the ordinary setup on
            // this same connection with the same id. For the application it is a recovery that
            // brought no stream back; its `ready` is not passed on (a recovered socket).
            Logger.shared.warn("recoverSession is not known to this gateway - setting the session up on the same connection")
            do {
                let media = try await SignalingRequestOrigin.boundTo(connection) {
                    try await sig.setMediaPreferences(autoAccept: self.options?.autoAccept ?? true)
                }
                publishOffer = media.publishSdpOffer
                subscribeOffer = media.subscribeSdpOffer
            } catch {
                Logger.shared.warn("Setup after method-not-found failed: \(error)")
                await sig.abandon()
                return .failed
            }
        } catch BandwidthRTCError.rpcError(let code, let message) {
            // Any other error reply is a refusal
            Logger.shared.warn("recoverSession answered with an error (\(code): \(message)) - a refused attempt")
            await sig.abandon()
            return .cannotRecover
        } catch {
            return abandoned.isSet ? .abandoned : .failed
        }

        do {
            try await rebuildPeers(publishOffer: publishOffer, subscribeOffer: subscribeOffer, sig: sig, connection: connection)
        } catch {
            Logger.shared.warn("Rebuilding the peers after recoverSession failed: \(error)")
            await sig.abandon()
            return .failed
        }
        // The gateway sends its next offer as soon as it has the answers to the recovered offers,
        // so one can still be waiting or being applied when both new peers have connected. The
        // recovery is complete only once none is: each one ends when it has been answered, or
        // dropped because the application left, or failed. disconnect() ends the wait at once
        // (the recovery then finishes with a leave, and those answers are not sent).
        if gatewayOffers.count > 0 {
            Logger.shared.info("Recovery waiting for \(gatewayOffers.count) gateway offer(s) to be applied")
        }
        let lifecycle = self.lifecycle
        await gatewayOffers.waitUntilNoneInProgress(unless: { lifecycle.isLeaveRequested })
        // The completion sees every call the offers of this recovery added or removed
        await awaitQueuedStreamEvents()
        if lifecycle.consumeLossDuringStep() {
            await sig.abandon()
            return .failed
        }
        // Every surviving stream now holds its new track; the previous pair can go
        peerConnectionManager?.closeRetiredPeerConnections()
        return .recovered
    }

    /// The streams a recovery presents: every published stream, and every held call stream whose
    /// mid is known (a stream with no known mid is not presented).
    private func recoverSessionParams(attempt: Int) -> RecoverSessionParams {
        let publishIds = peerConnectionManager?.publishedStreamIds() ?? []
        knownMidsLock.lock()
        let mids = knownMids
        knownMidsLock.unlock()
        let subscribe = callStreams.heldTrackIds()
            .compactMap { streamId, trackId -> RecoverSessionSubscribeStream? in
                guard let mid = mids[trackId] else {
                    Logger.shared.warn("Call stream \(streamId) has no known mid - not presented")
                    return nil
                }
                return RecoverSessionSubscribeStream(streamId: streamId, mid: mid)
            }
            .sorted { $0.streamId < $1.streamId }
        return RecoverSessionParams(
            attempt: attempt,
            publishStreamIds: publishIds,
            subscribeStreams: subscribe,
            autoAccept: options?.autoAccept ?? true
        )
    }

    /// JSON-RPC 2.0 "method not found", what a gateway from before recovery answers to
    /// recoverSession.
    private static let jsonRpcMethodNotFound = -32601

    /// New peers from the gateway's offers: answer both, let the stream callbacks the new
    /// subscribe peer queued on the main queue run, and wait for both peers to connect. The
    /// previous pair is left open.
    private func rebuildPeers(publishOffer: SdpOffer?, subscribeOffer: SdpOffer?, sig: any SignalingClientProtocol, connection: Int) async throws {
        guard let pcMgr = peerConnectionManager else {
            throw BandwidthRTCError.notConnected
        }
        // The new pair is built while the previous one stays open: its remote tracks stay in the
        // application's streams until the new tracks have been attached
        try beginPeerReplacement(of: pcMgr)
        wirePeerCallbacks(pcMgr)
        callStreams.beginRecovery()
        try await answerInitialOffers(
            publishOffer: publishOffer,
            subscribeOffer: subscribeOffer,
            pcMgr: pcMgr,
            sig: sig,
            connection: connection
        )
        // Every new remote stream the offers delivered has been attached to its stream
        await awaitQueuedStreamEvents()
        try await pcMgr.waitForPublishIceConnected()
        try await pcMgr.waitForSubscribeIceConnected()
        // The previous pair is closed by the caller, and only once the attempt counts as
        // recovered: a loss during this rebuild fails the attempt and the previous pair stays
    }

    /// The peers are rebuilt: restore publishing, then complete the recovery and report it. The
    /// recovery is complete before any application callback runs, so a handler that calls back
    /// into the SDK (and waits for it) is not waiting on the recovery that is calling it.
    ///
    /// Returns false when the connection was lost again before the session was marked back: the
    /// caller counts the attempt as failed, and nothing is reported or changed for the streams.
    /// Returns true otherwise: the recovery completed and was reported, or the application left,
    /// or a loss during the republish started the attempts again on a new task, which reports the
    /// recovery when one completes (nothing is reported here then).
    ///
    /// Reported in this order, once per recovery, on the main queue (`deliverCompletion`):
    /// `onStreamUnavailable` for each stream held at the loss that the gateway did not bring back,
    /// `onStreamRecovered` for each that it did, `onReconnected`, then `onStreamAvailable` for each
    /// stream that became new during the recovery, then a republish error. This task does not
    /// wait for that delivery.
    private func completeRecovery(
        generation gen: Int,
        session: Int,
        recovery: Int,
        streamsAtLoss: Set<String>,
        trackIdsAtLoss: [String: String],
        connection: Int?
    ) async -> Bool {
        beforeSessionMarkedBack?()
        // One step decides whether the application has left, the connection was lost again, or
        // the session is back. A disconnect() racing with it then either finds the session still
        // recovering with the rebuild over (its claim of the leave fails, and the leave is sent
        // here, once), or finds it back (its own cleanup sends the leave, and the completion
        // below reports nothing for a session the application left).
        switch lifecycle.settleRebuild() {
        case .left(let leaveSent):
            // The application has left: nothing is reported. The cleanup releases the streams
            // quietly and sends the leave, unless disconnect() already sent it during the rebuild.
            if leaveSent {
                await finishWithoutSession()
                return true
            }
            await cleanupSession()
            lifecycle.ended()
            Logger.shared.info("Disconnected from BRTC (leave sent after recovery)")
            return true
        case .lost(let missed):
            // Lost again after the attempt's last check, while the session was still marked as
            // recovering: the session never came back
            Logger.shared.warn("Connection lost again (\(missed)) as the session came back - a failed attempt")
            return false
        case .back:
            break
        }
        // The SDK's own republish below does not depend on isConnected: until the completion
        // point every application action fails at once, the republish included
        hasActiveCall = true
        startCallStatsTrace()

        var republishError: Error?
        do {
            try await republishRetainedStreams(connection: connection)
        } catch {
            if lifecycle.isConnectedState {
                // The session is up; only publishing was not restored
                Logger.shared.error("Failed to restore published streams after recovery: \(error)")
                republishError = error
            } else {
                Logger.shared.warn("Republish after recovery interrupted by another lost connection")
            }
        }
        // disconnect() during the republish has already torn the session down and released every
        // stream: nothing is reported for a session the application has left
        guard lifecycle.isCurrent(gen) else {
            Logger.shared.info("Disconnected during the republish after recovery - nothing reported")
            return true
        }
        // The completion point. The client reads connected from here, so an action made inside
        // any callback below is sent. A connect() made during the recovery returns before the
        // callbacks run; nothing else was waiting, every other action made during the recovery
        // failed at once.
        // A publish() whose answer was lost with the connection waits for this completion and
        // reads how the republish of its stream went
        lifecycle.recordRepublishOutcome(republishError)
        let completed = lifecycle.recoveryComplete(recovery: recovery)
        guard completed else {
            // Lost again during the republish: the attempts have started again on a new task,
            // with the same baseline and window. The streams stay as they are and nothing is
            // reported until a recovery completes.
            Logger.shared.warn("Connection lost again before the recovery completed - the next attempt reports it")
            return true
        }
        Logger.shared.info("Session recovered")

        // Streams held at the loss that the gateway did not bring back ended during the outage.
        // They stop being held now (so a later recovery does not present them) and are reported
        // below. A stream that became new during the recovery and was not brought back by the
        // attempt that completed it was never announced: it is dropped silently.
        var ended: [(streamId: String, emptyContainer: () -> Void)] = []
        for streamId in callStreams.notRecovered() {
            if streamsAtLoss.contains(streamId), callStreams.isAnnounced(streamId), let emptyContainer = callStreams.detach(streamId) {
                ended.append((streamId: streamId, emptyContainer: emptyContainer))
            } else {
                callStreams.release(streamId)
            }
        }
        var recovered: [StreamRecoveredEvent] = []
        let currentTrackIds = callStreams.heldTrackIds()
        for streamId in callStreams.heldStreamIds() {
            // A stream the application has not been told about yet is announced as new below
            // (announceWaitingCallStreams), never as recovered
            guard streamsAtLoss.contains(streamId), callStreams.isAnnounced(streamId), let stream = callStreams.stream(for: streamId) else {
                continue
            }
            var trackIds: [String: String] = [:]
            if let oldTrackId = trackIdsAtLoss[streamId], let newTrackId = currentTrackIds[streamId] {
                trackIds[oldTrackId] = newTrackId
            }
            recovered.append(StreamRecoveredEvent(streamId: streamId, stream: stream, trackIds: trackIds))
        }

        // Delivered on the main queue, like the ordinary stream callbacks, in one block so that
        // the order holds. A stream new to the SDK that arrives (on the main queue) before that
        // block runs is held, since onReconnected is in flight, and announced by the block.
        // The capture list copies the values as they are now.
        DispatchQueue.main.async { [weak self, ended, recovered, republishError] in
            self?.deliverCompletion(session: session, ended: ended, recovered: recovered, republishError: republishError)
        }
        return true
    }

    /// The completion batch of a recovery, on the main queue. Whether the application has left is
    /// checked as each callback is about to run: a disconnect() made after the completion point,
    /// before this block ran or from inside one of its callbacks, suppresses everything still to
    /// come, and the streams are released quietly.
    private func deliverCompletion(
        session: Int,
        ended: [(streamId: String, emptyContainer: () -> Void)],
        recovered: [StreamRecoveredEvent],
        republishError: Error?
    ) {
        for (streamId, emptyContainer) in ended {
            if !lifecycle.hasLeft(session: session) {
                callStreamUnavailable(streamId)
                onStreamUnavailable?(streamId)
            }
            emptyContainer()
        }
        for event in recovered where !lifecycle.hasLeft(session: session) {
            callStreamAvailable(event.streamId)
            onStreamRecovered?(event)
        }
        reportReconnected(session: session)
        announceWaitingCallStreams(session: session)
        guard let republishError, !lifecycle.hasLeft(session: session) else {
            return
        }
        // onDisconnected is never called on the main queue (an application may wait on the main
        // queue inside it), so the republish error goes to a background queue. It is queued only
        // now, so it comes after the callbacks above.
        let detail = republishError.localizedDescription
        DispatchQueue.global().async { [weak self] in
            guard let self, !self.lifecycle.hasLeft(session: session) else {
                return
            }
            self.onDisconnected?(.publishFailed(detail))
        }
    }

    /// `onReconnecting`, once per recovery the application hears of, on the main queue. Not for a
    /// loss before the previous recovery completed, which continues that recovery; and not yet for
    /// a loss while the previous `onReconnected` is in flight (from its recovery's completion
    /// point until it has returned): `reportReconnected` delivers that one right after it. The
    /// recovery does not wait for the delivery, so it may run once the first attempt has started.
    /// Whether the application has left, or the session has ended for good (its terminal
    /// `onDisconnected` may already have run while the main queue was busy), is checked as it is
    /// about to run.
    private func reportReconnecting(session: Int) {
        guard lifecycle.claimReconnecting() else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.lifecycle.hasLeft(session: session), !self.lifecycle.hasEndedForGood(session: session) else {
                return
            }
            self.onReconnecting?()
        }
    }

    /// `onReconnected` for the recovery that just completed, then the `onReconnecting` of a
    /// recovery that started while the completion was being reported. Called on the main queue,
    /// from the completion batch.
    private func reportReconnected(session: Int) {
        if !lifecycle.hasLeft(session: session) {
            onReconnected?()
        }
        if lifecycle.reconnectedDelivered(), !lifecycle.hasLeft(session: session) {
            onReconnecting?()
        }
    }

    /// The application asked to leave and the session never came back: tear down without sending
    /// anything, and without a terminal event (the application asked for this).
    private func finishWithoutSession() async {
        await signaling?.abandon()
        endAllCallStreams(reportUnavailable: false)
        await cleanupSession(sendLeave: false)
        lifecycle.ended()
        Logger.shared.info("Disconnected from BRTC (no session to leave)")
    }

    /// Ends the session for good: every call stream is reported ended, then one terminal error.
    ///
    /// The teardown is finished before any application callback runs, so a handler that calls
    /// connect() (or any other SDK method) acts on a client with no session left to tear down.
    /// Everything here belongs to the session of generation `gen`: a connect() made meanwhile
    /// waits for this task before building its session (stopRecoveryTask), and the lifecycle of
    /// that newer session is never reset by this one.
    private func endSessionForGood(_ error: BandwidthRTCError, generation gen: Int, session: Int) async {
        // A reserved close during the application's connect(), after the setup reply: that
        // connect() may still be using the session. As in runRecovery, the socket is dropped (any
        // request connect() waits on fails) and the end waits until connect() has stopped.
        if lifecycle.isConnectHandOverPending {
            await signaling?.abandon()
            await lifecycle.waitForConnectHandOver()
        }
        // A connect() waiting for the recovery fails first, and one made during the teardown
        // fails at once: nothing will bring this session back to release it
        lifecycle.beginEnding(generation: gen, error: error)
        // The streams stop being held now; each keeps its track until its onStreamUnavailable
        // has been delivered below. One the application was never told about is dropped silently.
        var ended: [(streamId: String, emptyContainer: () -> Void)] = []
        for streamId in callStreams.heldStreamIds() {
            guard callStreams.isAnnounced(streamId) else {
                callStreams.release(streamId)
                continue
            }
            if let emptyContainer = callStreams.detach(streamId) {
                ended.append((streamId: streamId, emptyContainer: emptyContainer))
            }
        }
        await signaling?.abandon()
        await cleanupSession()
        lifecycle.ended(generation: gen)
        // The teardown is finished: a connect() made from here on (from one of the callbacks
        // below, even one that waits for it) has nothing to wait for
        recoveryTask.clear(ifGeneration: gen)

        // Once the application calls disconnect() (before this, or from one of these callbacks)
        // nothing more is reported for the session: the streams are released quietly and there
        // is no terminal error
        for (streamId, emptyContainer) in ended {
            if !lifecycle.hasLeft(session: session) {
                callStreamUnavailable(streamId)
                onStreamUnavailable?(streamId)
            }
            emptyContainer()
        }
        guard !lifecycle.hasLeft(session: session) else {
            Logger.shared.info("Session ended after disconnect() - no terminal error reported")
            return
        }
        onDisconnected?(error)
    }

    /// Stops a running recovery and waits for its task to finish. The caller has already moved
    /// the lifecycle to a new generation, so the loop exits at its next check; abandoning the
    /// socket fails any RPC it is waiting on.
    private func stopRecoveryTask() async {
        guard let task = recoveryTask.take() else {
            return
        }
        await signaling?.abandon()
        task.cancel()
        await task.value
    }

    /// Returns once the stream added and removed events the peer connection manager queued so far
    /// have run. The manager delivers them with DispatchQueue.main.async while an offer is applied
    /// (see the note in PeerConnectionManager), so a hop to the main queue runs after every event
    /// queued before it.
    private func awaitQueuedStreamEvents() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    /// Rebuilds the manager's peer connections in place. Every reset of the peers goes through
    /// here or `beginPeerReplacement(of:)`, which remember the subscribe mids first: a held stream
    /// is presented in `recoverSession` with the mid its track was negotiated on, and those peers
    /// will not be there to ask.
    private func resetPeerConnections(of pcm: any PeerConnectionManagerProtocol) throws {
        rememberSubscribeMids(from: pcm)
        try pcm.resetPeerConnections()
    }

    /// Starts replacing the manager's peer pair (the previous pair stays open until it is
    /// retired). Remembers the subscribe mids first; see `resetPeerConnections(of:)`.
    private func beginPeerReplacement(of pcm: any PeerConnectionManagerProtocol) throws {
        rememberSubscribeMids(from: pcm)
        try pcm.beginPeerReplacement()
    }

    /// Adds the manager's current subscribe mids to `knownMids`. Called before every reset of the
    /// peers (through the two functions above), at a loss while the old peers still exist, and
    /// before each attempt presents the held streams.
    private func rememberSubscribeMids(from pcm: any PeerConnectionManagerProtocol) {
        let mids = pcm.subscribeMids()
        knownMidsLock.lock()
        knownMids.merge(mids) { _, new in new }
        knownMidsLock.unlock()
    }

    // MARK: - Private: Call Streams

    /// A remote stream arrived on the subscribe peer. It is attached to the SDK-owned stream for
    /// its id: a new call stream is delivered once; a known one gets the new track. During a
    /// recovery nothing is delivered here; `completeRecovery` reports every stream once the
    /// recovery is complete. A new call stream that arrives after the peers were rebuilt but
    /// before the recovery's `onReconnected` has returned (during the republish) is held too.
    private func remoteStreamAdded(_ stream: RTCMediaStream, mediaTypes: [MediaType], metadata: TrackMetadata?) {
        guard let pcm = peerConnectionManager else {
            return
        }
        let outcome = callStreams.attach(
            streamId: stream.streamId,
            track: stream.audioTracks.first,
            mediaTypes: mediaTypes,
            metadata: metadata,
            makeContainer: { pcm.makeRemoteStreamContainer(streamId: $0) }
        )
        if lifecycle.isRecovering {
            return
        }
        switch outcome {
        case .added(let rtcStream):
            // Held until the recovery has completed and its onReconnected has returned; then
            // announceWaitingCallStreams announces it. The check comes after the attach, so a
            // stream the completion does not see yet is announced here once the hold is over.
            guard !lifecycle.holdsNewCallAnnouncements else {
                Logger.shared.debug("Call stream \(rtcStream.streamId) held until the recovery completes")
                return
            }
            announceCallStream(rtcStream.streamId)
        case .recovered(let event):
            onStreamRecovered?(event)
        case .duplicate:
            Logger.shared.debug("Remote stream \(stream.streamId) delivered again - ignored")
        }
    }

    /// Delivers `onStreamAvailable` for a held stream, once: whichever path claims it first.
    private func announceCallStream(_ streamId: String) {
        guard let stream = callStreams.stream(for: streamId), callStreams.claimAnnouncement(streamId) else {
            return
        }
        callStreamAvailable(streamId)
        onStreamAvailable?(stream)
    }

    /// Every held stream that became new during a recovery and has not been announced yet. Called
    /// once the recovery has completed, after its onReconnected.
    private func announceWaitingCallStreams(session: Int) {
        // A recovery that started meanwhile announces them when it completes
        guard !lifecycle.holdsNewCallAnnouncements else {
            return
        }
        for streamId in callStreams.unannouncedStreamIds() {
            guard !lifecycle.hasLeft(session: session) else {
                return
            }
            announceCallStream(streamId)
        }
    }

    /// The subscribe peer removed a remote stream: its call ended. While recovering, the old peers
    /// are being replaced and the outcome for each stream is decided when the recovery completes.
    private func remoteStreamRemoved(_ streamId: String) {
        if lifecycle.isRecovering {
            if callStreams.contains(streamId), !callStreams.isAnnounced(streamId) {
                // A stream that became new during the recovery and ended before it completed: the
                // application was never told about it, so it is dropped with no callback
                Logger.shared.debug("Remote stream \(streamId) became new and ended during recovery - dropped")
                callStreams.release(streamId)
                return
            }
            // A stream held at the loss, removed by an offer of this recovery: it ended during
            // the outage, also when an earlier offer of the recovery had brought it back. The
            // completion reports it with onStreamUnavailable.
            callStreams.markNotRecovered(streamId)
            Logger.shared.debug("Remote stream \(streamId) removed during recovery - reported ended when it completes")
            return
        }
        guard callStreams.contains(streamId) else {
            return
        }
        reportCallStreamEnded(streamId)
    }

    /// `onStreamUnavailable` once for a held stream, then the SDK stops holding it.
    private func reportCallStreamEnded(_ streamId: String) {
        // A stream the application was never told about is dropped silently
        guard callStreams.isAnnounced(streamId) else {
            callStreams.release(streamId)
            return
        }
        callStreamUnavailable(streamId)
        onStreamUnavailable?(streamId)
        callStreams.release(streamId)
    }

    /// Every held call stream ended: reported one by one, or released silently when the
    /// application asked to leave.
    private func endAllCallStreams(reportUnavailable: Bool) {
        for streamId in callStreams.heldStreamIds() {
            if reportUnavailable {
                reportCallStreamEnded(streamId)
            } else {
                callStreams.release(streamId)
            }
        }
    }

    // MARK: - Private: Loss Detectors

    /// ICE state of either peer. A failed peer means the connection is lost. A disconnect is
    /// usually transient and libwebrtc reconnects by itself, so it changes nothing.
    private func peerIceStateChanged(_ state: RTCIceConnectionState, peer: String) {
        Logger.shared.info("\(peer) ICE state changed: \(state.rawValue)")
        if state == .failed {
            connectionLost(.peerFailed)
        }
    }

    /// A gateway heartbeat arrived; a gap of `heartbeatTimeout` after this one is a lost connection.
    private func gatewayHeartbeat() {
        guard lifecycle.isConnectedState else {
            return
        }
        heartbeatWatchdog.heartbeat(
            timeout: options?.heartbeatTimeout ?? 10,
            clock: recoveryClock
        ) { [weak self] in
            self?.connectionLost(.heartbeatTimeout)
        }
    }

    /// The OS network changed. Losing or switching the network starts a recovery without waiting
    /// for another detector; a network becoming available ends the pause between attempts early.
    private func handleNetworkEvent(_ event: NetworkPathEvent) {
        switch event {
        case .lostOrChanged:
            connectionLost(.networkChanged)
        case .available:
            lifecycle.cutPauseShort()
        }
    }

    /// Re-attach every retained published stream to the new publishing peer connection and
    /// renegotiate once for all of them. A no-op when nothing was ever published.
    /// `connection` is the recovery attempt's: the offer is never written on another connection
    /// (a loss during the republish starts the next attempt on a new connection).
    private func republishRetainedStreams(connection: Int?) async throws {
        guard let pcManager = peerConnectionManager, let signalingClient = signaling else {
            throw BandwidthRTCError.notConnected
        }

        // reattachPublishedStreams() only calls the peer connection's own local add(track:) -
        // no network call, no precondition on ICE state - so it is safe to run before waiting
        // for anything and cheap enough to use as the no-op check itself. Only the renegotiation
        // below needs the gateway's side of the peer connection to be connected first. Runs
        // under publishLock so it can't interleave with a concurrent publish()/unpublish().
        let attachedCount = await publishLock.withLock { pcManager.reattachPublishedStreams() }
        guard attachedCount > 0 else {
            Logger.shared.debug("Nothing published - skipping republish")
            return
        }

        // Release the lock while waiting: this can take up to 10s and would otherwise block
        // publish(), unpublish(), and a gateway ICE-restart offer for that long.
        try await pcManager.waitForPublishIceConnected()

        try await publishLock.withLock {
            let localOffer = try await pcManager.createPublishOffer()
            let result = try await SignalingRequestOrigin.boundTo(connection) {
                try await signalingClient.offerSdp(sdpOffer: localOffer, peerType: "publish")
            }
            try await pcManager.applyPublishAnswer(localOffer: localOffer, remoteAnswer: result.sdpAnswer)
        }
        Logger.shared.info("Republished retained streams")
    }

    // MARK: - Publishing

    /// Publish local audio.
    /// Adds local tracks, then creates a client-initiated offer sent via offerSdp.
    /// While the SDK is recovering a lost connection this fails at once with `notConnected` and
    /// is never sent, also not after the recovery: call it again once the session is back.
    /// When the connection is lost after the offer was sent and before the server's answer came,
    /// the call does not fail: the recovery offers the stream again, and the call returns that
    /// stream once the session is back. It throws the terminal error if the session does not come
    /// back, `notConnected` if `disconnect()` is called meanwhile, and `publishFailed` if offering
    /// it again fails.
    /// A call that meets the media released by the application's `disconnect()` (with no lost
    /// connection first), before its offer was sent or after the answer came, throws
    /// `publishFailed("disconnect() was called while publishing")`; one whose offer was sent and
    /// whose answer had not come throws `notConnected`.
    public func publish(audio: Bool = true, alias: String? = nil) async throws -> RtcStream {
        // Nothing is queued during a recovery: not connected, so this fails at once and no local
        // capture starts. The application publishes again once the session is back.
        guard let pcManager = peerConnectionManager else {
            throw BandwidthRTCError.notConnected
        }
        let (signalingClient, connection) = try await signalingForApplicationAction()
        // The session this publish runs in: a disconnect() in it while the publish is in progress
        // makes the publish fail with publishFailed saying so (`publishFailure`)
        let session = lifecycle.currentSession

        let step: PublishStep
        do {
            step = try await exchangePublishOffer(
                audio: audio,
                pcManager: pcManager,
                signalingClient: signalingClient,
                connection: connection
            )
        } catch {
            throw await publishFailure(error, session: session, signalingClient: signalingClient, connection: connection)
        }

        let mediaStream: RTCMediaStream
        switch step {
        case .answered(let answered):
            guard !lifecycle.hasLeft(session: session) else {
                // disconnect() was called while the answer was being applied
                await publishLock.withLock {
                    pcManager.removeLocalTracks(streamId: answered.streamId)
                }
                throw BandwidthRTCError.publishFailed(Self.disconnectedWhilePublishing)
            }
            mediaStream = answered
        case .answerLost(let kept):
            mediaStream = try await waitForTheRepublish(of: kept, signalingClient: signalingClient)
        }

        var mediaTypes: [MediaType] = []
        if audio { mediaTypes.append(.audio) }

        let stream = RtcStream(mediaStream: mediaStream, mediaTypes: mediaTypes, alias: alias)
        Logger.shared.info("Published stream \(stream.streamId)")
        return stream
    }

    /// The text of the `publishFailed` a publish() gets when the application calls disconnect()
    /// while it is in progress.
    static let disconnectedWhilePublishing = "disconnect() was called while publishing"

    /// How a failure of publish() before its offer is written, or once its answer has arrived,
    /// reaches the application. When the application called disconnect() in the publish's session
    /// meanwhile, and no lost connection came first, it is `publishFailed` saying so; otherwise the
    /// error as it is (a lost connection gives `notConnected`, the signal to publish again once the
    /// session is back). A publish whose offer was written and whose answer did not come is not
    /// judged here (`waitForTheRepublish`).
    private func publishFailure(
        _ error: Error,
        session: Int,
        signalingClient: any SignalingClientProtocol,
        connection: Int
    ) async -> Error {
        guard lifecycle.hasLeft(session: session), lifecycle.currentState != .recovering else {
            return error
        }
        // A recovery connection since the publish started: a loss came first
        guard await signalingClient.currentConnectionNumber() == connection else {
            return error
        }
        Logger.shared.info("publish: disconnect() was called while publishing - \(error)")
        return BandwidthRTCError.publishFailed(Self.disconnectedWhilePublishing)
    }

    /// publish()'s steps up to the server's answer: wait for the publishing peer, then, under the
    /// publish lock, add the track, create the offer, send it and apply the answer.
    private func exchangePublishOffer(
        audio: Bool,
        pcManager: any PeerConnectionManagerProtocol,
        signalingClient: any SignalingClientProtocol,
        connection: Int
    ) async throws -> PublishStep {
        // 1. Wait for the publish PC's initial ICE handshake to complete.
        //    The server rejects offerSdp with "peer not ready" if the initial
        //    handshake hasn't finished.
        Logger.shared.debug("Waiting for publish PC ICE to connect...")
        try await pcManager.waitForPublishIceConnected()
        Logger.shared.debug("Publish PC ICE connected — proceeding with publish")

        // Adding the track, creating the offer, and applying the answer all have to happen
        // atomically: an unpublish() (or a gateway ICE-restart offer) racing in between could
        // otherwise remove a transceiver mid-offer, or renegotiate before this track is attached.
        return try await publishLock.withLock { () -> PublishStep in
            // The wait above can outlast a loss and a whole recovery, and then ends on the
            // publishing peer the recovery built. Nothing is added to a peer unless the publish
            // is still on the connection it started on.
            guard await isStillOnItsConnection(signalingClient, connection) else {
                Logger.shared.info("publish: the connection was lost while waiting for the publishing peer - nothing added")
                throw BandwidthRTCError.notConnected
            }

            // 2. Add local audio track to the publishing peer connection
            let mediaStream = pcManager.addLocalTracks(audio: audio)

            // 3. Create a client-initiated offer with the newly added tracks
            let localOffer = try await pcManager.createPublishOffer()
            Logger.shared.debug("Created publish offer with local tracks")

            // 4. Send the offer to the server via offerSdp — server returns an SDP answer. Marked
            //    as the application's request: if the connection was lost after the check above
            //    and a recovery has connected again, it is refused (notConnected) and never sent,
            //    and the track added for it is taken back.
            let result: OfferSdpResult
            do {
                result = try await SignalingRequestOrigin.boundTo(connection) {
                    try await signalingClient.offerSdp(sdpOffer: localOffer, peerType: "publish")
                }
            } catch BandwidthRTCError.notConnected {
                pcManager.removeLocalTracks(streamId: mediaStream.streamId)
                Logger.shared.info("publish: the connection was lost before the offer went out - not sent")
                throw BandwidthRTCError.notConnected
            } catch BandwidthRTCError.webSocketDisconnected {
                // The offer was written and its connection closed before the answer came. The
                // stream is kept: the recovery presents and republishes it like any published
                // stream, and this call completes with it then (below, outside the lock, which the
                // republish needs).
                Logger.shared.info("publish: the connection was lost before the answer came - waiting for the recovery to offer the stream again")
                return .answerLost(mediaStream)
            }
            Logger.shared.debug("Server answered publish offer")

            // 5. Apply the server's answer as remote description, and our offer as local description
            try await pcManager.applyPublishAnswer(localOffer: localOffer, remoteAnswer: result.sdpAnswer)
            Logger.shared.debug("Publish SDP exchange complete")
            return .answered(mediaStream)
        }
    }

    /// How publish()'s offer exchange ended under the publish lock.
    private enum PublishStep {
        /// The server answered; the stream is published.
        case answered(RTCMediaStream)
        /// The offer was written and its answer was lost with the connection; the stream is kept
        /// for the recovery to offer again.
        case answerLost(RTCMediaStream)
    }

    /// publish()'s offer was written and its answer was lost with the connection: waits for the
    /// recovery and returns the stream once that recovery has completed, having offered it again.
    /// Throws, taking the stream back: the terminal error when the session ends for good,
    /// `notConnected` when the application disconnects (or the session is otherwise not back),
    /// `publishFailed` when the recovery's republish failed.
    private func waitForTheRepublish(
        of stream: RTCMediaStream,
        signalingClient: any SignalingClientProtocol
    ) async throws -> RTCMediaStream {
        // The loss behind the failed request has been decided
        await signalingClient.waitUntilCloseProcessed()
        var outcome: Error?
        do {
            try await lifecycle.waitForRecoveryOutcome()
            if let republishError = lifecycle.republishErrorOfLastCompletion {
                outcome = BandwidthRTCError.publishFailed(republishError.localizedDescription)
            } else if !isConnected || !(peerConnectionManager?.publishedStreamIds().contains(stream.streamId) ?? false) {
                outcome = BandwidthRTCError.notConnected
            }
        } catch let ended as BandwidthRTCError where ended.terminal {
            // The session ended for good: the terminal error, as onDisconnected gets it
            outcome = ended
        } catch {
            outcome = BandwidthRTCError.notConnected
        }
        guard let outcome else {
            Logger.shared.info("publish: the recovery offered the stream again")
            return stream
        }
        // Nothing stays captured without a handle
        if let pcManager = peerConnectionManager {
            await publishLock.withLock {
                pcManager.removeLocalTracks(streamId: stream.streamId)
            }
        }
        Logger.shared.info("publish: the stream kept across the loss was not offered again - \(outcome)")
        throw outcome
    }

    /// Unpublish a previously published stream.
    /// Removes the stream's tracks from the publish peer connection and renegotiates with the server.
    public func unpublish(stream: RtcStream) async throws {
        guard let pcManager = peerConnectionManager else {
            // Never connected at all - there is nothing local to stop either.
            throw BandwidthRTCError.notConnected
        }

        guard case let (signalingClient, connection)? = try? await signalingForApplicationAction() else {
            // Disconnected (e.g. a reconnect attempt is in flight): the publish peer connection
            // is dead and there is no signaling channel to renegotiate over, but the stream's
            // tracks are still a local resource and should stop like any other unpublish.
            // Removing it here also keeps a later republish from re-attaching it.
            await publishLock.withLock {
                pcManager.removeLocalTracks(streamId: stream.streamId)
            }
            Logger.shared.info("Unpublished stream \(stream.streamId) locally (not connected - skipping renegotiation)")
            return
        }

        // Stop local media first, under the lock, so unpublish takes effect even if
        // renegotiation below fails. An id that matches nothing published is a no-op - skip
        // renegotiating for a stream that was never there.
        let removed = await publishLock.withLock {
            pcManager.removeLocalTracks(streamId: stream.streamId)
        }
        guard removed else {
            Logger.shared.warn("unpublish: stream \(stream.streamId) is not currently published")
            return
        }

        do {
            // The gateway rejects offers until the publish peer is connected again. Wait
            // outside the lock so a gateway-initiated ICE restart or a concurrent publish() is
            // not blocked - this wait can take up to 10s.
            try await pcManager.waitForPublishIceConnected()
            try await publishLock.withLock {
                // The wait can outlast a loss and a whole recovery: no offer is made on the
                // publishing peer the recovery built
                guard await isStillOnItsConnection(signalingClient, connection) else {
                    throw BandwidthRTCError.notConnected
                }
                let localOffer = try await pcManager.createPublishOffer()
                let result = try await SignalingRequestOrigin.boundTo(connection) {
                    try await signalingClient.offerSdp(sdpOffer: localOffer, peerType: "publish")
                }
                try await pcManager.applyPublishAnswer(localOffer: localOffer, remoteAnswer: result.sdpAnswer)
            }
        } catch BandwidthRTCError.notConnected {
            // The connection was lost after the check above: no offer is made or sent after it.
            // The tracks are already stopped and removed, so the recovery does not offer the
            // stream again: the same outcome as an unpublish made while not connected.
            Logger.shared.info("Unpublished stream \(stream.streamId) locally (the connection was lost before the offer went out)")
            return
        } catch {
            throw BandwidthRTCError.unpublishRenegotiationFailed("\(error)")
        }

        Logger.shared.info("Unpublished stream \(stream.streamId)")
    }

    // MARK: - Media Control

    /// Enable or disable the microphone for all published streams.
    public func setMicEnabled(_ enabled: Bool) {
        peerConnectionManager?.setAudioEnabled(enabled)
    }

    /// Send DTMF tones. While the SDK is recovering a lost connection the tones are dropped (and
    /// logged as a warning), never played later.
    /// - Parameters:
    ///   - tone: The DTMF tones to send — characters from `[0-9,*,#,A-D]`
    ///   - duration: Tone duration in milliseconds (default 100, range 70–6000)
    ///   - interToneGap: Gap between tones in milliseconds (default 70, minimum 50)
    public func sendDtmf(_ tone: String, duration: Int = 100, interToneGap: Int = 70) {
        // Nothing is queued during a recovery: the tone is dropped now and never played later.
        // The call returns nothing, so the log is the only trace of it.
        if lifecycle.isRecoveryUnderWay && !isConnected {
            Logger.shared.warn("DTMF dropped: not connected while the session is recovering")
            return
        }
        peerConnectionManager?.sendDtmf(tone, duration: duration, interToneGap: interToneGap)
    }

    /// Get a snapshot of current call statistics.
    /// - Parameters:
    ///   - previousSnapshot: The previous snapshot for bitrate calculation (nil for first call)
    ///   - completion: Called with the stats snapshot on the main thread
    public func getCallStats(
        previousSnapshot: CallStatsSnapshot?,
        completion: @escaping (CallStatsSnapshot) -> Void
    ) {
        guard let pcManager = peerConnectionManager else {
            completion(CallStatsSnapshot())
            return
        }

        pcManager.getCallStats(
            previousInboundBytes: previousSnapshot?.bytesReceived ?? 0,
            previousOutboundBytes: previousSnapshot?.bytesSent ?? 0,
            previousTimestamp: previousSnapshot?.timestamp ?? 0,
            completion: completion
        )
    }

    // MARK: - Call Control (Low-Level)

    /// The signaling client and the number of its current connection, for an application action
    /// that is starting. The number is read before the connected check: if a loss comes first,
    /// the check fails (the session is recovering); if it comes later, the number is the lost
    /// connection's, and the action's request is refused on any other (`SignalingRequestOrigin`).
    private func signalingForApplicationAction() async throws -> (any SignalingClientProtocol, Int) {
        guard let sig = signaling else {
            throw BandwidthRTCError.notConnected
        }
        let connection = await sig.currentConnectionNumber()
        guard isConnected, signaling === sig else {
            throw BandwidthRTCError.notConnected
        }
        return (sig, connection)
    }

    /// Whether an application action that started on `connection` of `signalingClient` is still
    /// on it: the session is connected, on the same signaling client and connection. publish()
    /// and unpublish() check it after their wait for the publishing peer, before any step on a
    /// peer: an action that waited across a loss would otherwise act on the peers a recovery
    /// built.
    private func isStillOnItsConnection(_ signalingClient: any SignalingClientProtocol, _ connection: Int) async -> Bool {
        let current = await signalingClient.currentConnectionNumber()
        return isConnected && signaling === signalingClient && current == connection
    }

    /// Request an outbound connection to a phone number, endpoint, or call ID.
    /// While the SDK is recovering a lost connection this fails at once with `notConnected` and
    /// is never sent, also not after the recovery: call it again once the session is back.
    public func requestOutboundConnection(id: String, type: EndpointType) async throws -> OutboundConnectionResult {
        // During a recovery: not connected, so this fails at once and is never sent
        let (sig, connection) = try await signalingForApplicationAction()
        hasActiveCall = true
        return try await SignalingRequestOrigin.boundTo(connection) {
            try await sig.requestOutboundConnection(id: id, type: type)
        }
    }

    /// Hang up a connection.
    /// While the SDK is recovering a lost connection this fails at once with `notConnected` and
    /// is never sent, also not after the recovery: call it again once the session is back.
    public func hangupConnection(endpoint: String, type: EndpointType) async throws -> HangupResult {
        // During a recovery: not connected, so this fails at once and is never sent
        let (sig, connection) = try await signalingForApplicationAction()
        Logger.shared.info("hangupConnection called (endpoint=\(endpoint), type=\(type))")
        let result = try await SignalingRequestOrigin.boundTo(connection) {
            try await sig.hangupConnection(endpoint: endpoint, type: type)
        }
        Logger.shared.info("hangupConnection succeeded (result=\(result.result ?? "nil")) — clearing active call")
        hasActiveCall = false
        return result
    }

    /// Accept a parked inbound call, allowing audio to flow.
    /// Used when `autoAccept: false` is set in RtcOptions; the call remains ringing until accepted.
    /// While the SDK is recovering a lost connection this fails at once with `notConnected` and
    /// is never sent, also not after the recovery: call it again once the session is back.
    public func acceptStream() async throws {
        // During a recovery: not connected, so this fails at once and is never sent
        let (sig, connection) = try await signalingForApplicationAction()
        Logger.shared.info("acceptStream called")
        try await SignalingRequestOrigin.boundTo(connection) {
            try await sig.acceptStream()
        }
        Logger.shared.debug("acceptStream succeeded")
    }

    /// Decline (reject) a parked inbound call.
    /// Used when `autoAccept: false` is set in RtcOptions; ends the ringing call.
    /// While the SDK is recovering a lost connection this fails at once with `notConnected` and
    /// is never sent, also not after the recovery: call it again once the session is back.
    public func declineStream() async throws {
        // During a recovery: not connected, so this fails at once and is never sent
        let (sig, connection) = try await signalingForApplicationAction()
        Logger.shared.info("declineStream called")
        try await SignalingRequestOrigin.boundTo(connection) {
            try await sig.declineStream()
        }
        Logger.shared.debug("declineStream succeeded")
    }

    // MARK: - Configuration

    /// Set the SDK log level.
    public func setLogLevel(_ level: LogLevel) {
        Logger.shared.level = level
    }

    // MARK: - CallKit Integration

    /// Forward from `CXProviderDelegate.provider(_:didActivate:)` when using
    /// `AudioProcessingOptions.manualAudioSessionActivation`. Starts the audio engine and
    /// resumes whichever taps are pending on the current `MixingAudioDevice`, if one exists.
    public func audioSessionDidActivate(_ session: AVAudioSession) {
        isAudioSessionActive = true
        mixingDevice?.sessionDidActivate()
    }

    /// Forward from `CXProviderDelegate.provider(_:didDeactivate:)` when using
    /// `AudioProcessingOptions.manualAudioSessionActivation`. Stops the audio engine on the
    /// current `MixingAudioDevice`, if one exists, without releasing the session itself —
    /// CallKit owns that.
    public func audioSessionDidDeactivate(_ session: AVAudioSession) {
        isAudioSessionActive = false
        mixingDevice?.sessionDidDeactivate()
    }

    // MARK: - Private: Event Handlers

    private func registerEventHandlers(on signaling: any SignalingClientProtocol) async {
        // Handle incoming SDP offers, routed by peerType (see handleSdpOffer).
        await signaling.onEvent("sdpOffer") { [weak self] data in
            guard let self else { return }
            // Counted from arrival, before the hop, until it has been answered or dropped (see
            // GatewayOfferTracker); the session it arrived in decides whether it is answered
            self.gatewayOffers.begin()
            let session = self.lifecycle.currentSession
            // The connection the offer arrived on: its answer is written only there
            let connection = SignalingRequestOrigin.deliveringConnection
            Task {
                await self.handleSdpOffer(data, session: session, connection: connection)
                self.gatewayOffers.end()
            }
        }

        // Handle ready event (may arrive after connect, e.g. for reconnection)
        await signaling.onEvent("ready") { [weak self] data in
            guard let self else { return }

            let metadata: ReadyMetadata
            if data.isEmpty {
                metadata = ReadyMetadata()
            } else {
                metadata = (try? JSONDecoder().decode(ReadyMetadata.self, from: data)) ?? ReadyMetadata()
            }

            Logger.shared.debug("Ready event: endpoint=\(metadata.endpointId ?? "nil")")
            // Nothing is reported for a session the application has left
            guard !self.lifecycle.hasLeft(session: self.lifecycle.currentSession) else {
                Logger.shared.debug("Ready after disconnect() - not passed to the application")
                return
            }
            // Once per session, at the first `ready` the server sends for it, on whichever
            // connection it arrives (a recovery's included, when the session's first connection
            // was lost before its `ready`). A later one changes nothing.
            guard self.lifecycle.claimReady() else {
                Logger.shared.debug("Repeated ready on the same session - not passed to the application")
                return
            }
            self.onReady?(metadata)
            // connect() returns at the session's first ready, after onReady
            self.lifecycle.releaseConnectAtReady()
        }

        // Handle established event
        await signaling.onEvent("established") { _ in
            Logger.shared.debug("Connection established")
        }

        // Handle disconnect
        await signaling.onEvent("close") { [weak self] data in
            guard let self else { return }
            let info = try? JSONDecoder().decode(WebSocketCloseInfo.self, from: data)
            let status = info?.statusCode
            let closeCode = info?.closeCode
            Logger.shared.warn("WebSocket closed (status=\(status.map(String.init) ?? "none"), closeCode=\(closeCode.map(String.init) ?? "none"))")
            self.lastCloseStatus.set(status)
            // The peer connections, the audio device and the published streams are kept; the
            // lifecycle decides whether this starts a recovery, is part of one already running,
            // or ends the session (a "do not retry" close code)
            self.connectionLost(.socketClosed(closeCode: closeCode, statusCode: status))
        }
    }

    /// Routes a gateway "sdpOffer" notification by `peerType`: `"publish"` is a gateway-initiated
    /// ICE restart on the publishing connection (the gateway owns ICE restart end-to-end - the
    /// SDK never initiates one itself); anything else, including a missing `peerType` for older
    /// gateways, is the existing subscribe renegotiation.
    private func handleSdpOffer(_ data: Data, session: Int, connection: Int?) async {
        Logger.shared.debug(">>> SDP offer received (\(data.count) bytes)")

        guard hasActiveCall else {
            Logger.shared.info("Ignoring SDP offer — no active call (post-hangup)")
            return
        }

        guard let pcManager = peerConnectionManager, let sig = signaling else {
            Logger.shared.error("SDP offer received but pcManager or signaling is nil")
            return
        }

        let notification: SDPOfferNotification
        do {
            notification = try JSONDecoder().decode(SDPOfferNotification.self, from: data)
        } catch {
            let rawPreview = String(data: data, encoding: .utf8).map { String($0.prefix(500)) } ?? "binary"
            Logger.shared.error("Failed to decode SDPOfferNotification: \(error)")
            Logger.shared.error("Raw data preview: \(rawPreview)")
            return
        }

        if notification.peerType == "publish" {
            await handlePublishSdpOffer(notification, session: session, connection: connection, pcManager: pcManager, sig: sig)
        } else {
            await handleSubscribeSdpOffer(notification, session: session, connection: connection, pcManager: pcManager, sig: sig)
        }
    }

    private func handleSubscribeSdpOffer(
        _ notification: SDPOfferNotification,
        session: Int,
        connection: Int?,
        pcManager: any PeerConnectionManagerProtocol,
        sig: any SignalingClientProtocol
    ) async {
        do {
            Logger.shared.debug("Subscribe SDP offer: revision=\(notification.sdpRevision.map(String.init) ?? "nil"), endpointId=\(notification.endpointId ?? "nil"), metadata keys=\(notification.trackMetadata?.keys.joined(separator: ",") ?? "none")")

            // Before the remote description is applied: a re-offer that ends the call removes its inbound stats
            await stashInCallStatsBeforeOffer(pcManager: pcManager)

            let answerSdp = try await pcManager.handleSubscribeSdpOffer(
                sdpOffer: notification.sdpOffer,
                sdpRevision: notification.sdpRevision,
                metadata: notification.trackMetadata
            )

            // An offer still being applied when the application called disconnect() is dropped:
            // no answer is sent for a session the application has left
            guard !lifecycle.hasLeft(session: session) else {
                Logger.shared.debug("Subscribe SDP offer applied after disconnect() - not answered")
                return
            }
            try await SignalingRequestOrigin.boundTo(connection) {
                try await sig.answerSdp(sdpAnswer: answerSdp, peerType: "subscribe")
            }

            Logger.shared.debug("<<< Subscribe SDP answer sent (revision=\(notification.sdpRevision.map(String.init) ?? "auto"))")
        } catch BandwidthRTCError.notConnected {
            // The connection the offer arrived on was lost while it was applied: no answer is
            // written on another connection
            Logger.shared.debug("Subscribe SDP offer's connection was lost before its answer - not answered")
        } catch {
            Logger.shared.error("Failed to handle subscribe SDP offer: \(error)")
        }
    }

    /// A gateway-initiated ICE restart on the publishing connection (see `handleSdpOffer`). Runs
    /// under `publishLock` so it can't interleave with `publish()`/`unpublish()`'s own
    /// negotiations against the same peer connection.
    private func handlePublishSdpOffer(
        _ notification: SDPOfferNotification,
        session: Int,
        connection: Int?,
        pcManager: any PeerConnectionManagerProtocol,
        sig: any SignalingClientProtocol
    ) async {
        do {
            Logger.shared.debug("Publish SDP offer: revision=\(notification.sdpRevision.map(String.init) ?? "nil"), endpointId=\(notification.endpointId ?? "nil")")

            let answerSdp = try await publishLock.withLock {
                try await pcManager.handlePublishSdpOffer(
                    sdpOffer: notification.sdpOffer,
                    sdpRevision: notification.sdpRevision
                )
            }

            // As for a subscribe offer: not answered for a session the application has left
            guard !lifecycle.hasLeft(session: session) else {
                Logger.shared.debug("Publish SDP offer applied after disconnect() - not answered")
                return
            }
            try await SignalingRequestOrigin.boundTo(connection) {
                try await sig.answerSdp(sdpAnswer: answerSdp, peerType: "publish")
            }

            Logger.shared.debug("<<< Publish SDP answer sent (revision=\(notification.sdpRevision.map(String.init) ?? "auto"))")
        } catch BandwidthRTCError.notConnected {
            // As for a subscribe offer: no answer on another connection
            Logger.shared.debug("Publish SDP offer's connection was lost before its answer - not answered")
        } catch {
            // A failed ICE-restart answer leaves publish media down, unlike a dropped subscribe
            // renegotiation, so this is logged as an error rather than debug.
            Logger.shared.error("Failed to handle publish SDP offer: \(error)")
        }
    }
}

/// Resumes a continuation at most once, whichever of two racing callers gets there first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CallStatsSnapshot?, Never>?

    init(_ continuation: CheckedContinuation<CallStatsSnapshot?, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: CallStatsSnapshot?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
