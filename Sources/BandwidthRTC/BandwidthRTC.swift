import AVFoundation
import Foundation
import WebRTC

/// Maximum number of reconnect attempts after an unexpected websocket close.
private let maxReconnectAttempts = 6

/// Upper bound on the exponential backoff between reconnect attempts, in seconds.
private let maxReconnectDelay: TimeInterval = 16

/// Fraction of the current backoff added as random jitter, to spread out clients that were all
/// disconnected by the same event.
private let jitterFraction: Double = 0.5

/// Classify a rejected-handshake HTTP status into the error it represents. 403 (invalid token)
/// and 409 (the gateway still has this endpoint marked connected) will recur on every retry, so
/// reconnecting into either is pointless - nil for any other status, including none at all.
private func classifyFatalHandshake(_ statusCode: Int?) -> BandwidthRTCError? {
    switch statusCode {
    case 403: return .invalidToken
    case 409: return .endpointOccupied
    default: return nil
    }
}

/// WebSocket close codes that mean "reconnect this same session" - mirrors the JS SDK's default
/// (only 1001, Going Away). Every other code - 1000 (endpoint gone), 4409 (superseded by a newer
/// connection from this device), 1011 (internal error), one this SDK doesn't recognize, or none
/// at all (e.g. a network drop that never delivered a close frame) - tears the session down
/// instead of retrying it.
private let retryableCloseCodes: Set<Int> = [1001]

/// Owns the reconnect loop's lifecycle: whether one is running, whether the application asked
/// to disconnect, and the last close's HTTP status. Guarded by a lock rather than left as plain
/// vars on `BandwidthRTCClient` because this is the one state that is genuinely touched from
/// two different, uncoordinated contexts - the WebSocket "close" event, which runs on whatever
/// executor `SignalingClient`'s receive loop happens to be suspended on, and the application's
/// `connect()`/`disconnect()` calls, which run on whatever the application calls them from.
/// `@unchecked Sendable` on the outer class means the compiler will not catch a race here on
/// its own.
private final class ReconnectState: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var intentional = false
    private var lastCloseStatusCode: Int?
    private var lastCloseCode: Int?
    /// Set when the socket drops again while an attempt is already in flight, so that attempt
    /// notices - right before it would otherwise report success - that the session it just
    /// re-established is already gone, instead of silently treating a dead session as healthy.
    private var againRequested = false
    /// Bumped on every `beginIfIdle` that actually starts a task, so a `finish()` from a task
    /// that raced its own spawning thread and completed before `stop()` + a fresh `beginIfIdle`
    /// reassigned `task` cannot nil out that newer task instead of its own, now-stale, slot.
    private var generation = 0

    func setIntentional(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        intentional = value
    }

    func isIntentional() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return intentional
    }

    func setLastCloseStatusCode(_ code: Int?) {
        lock.lock(); defer { lock.unlock() }
        lastCloseStatusCode = code
    }

    func getLastCloseStatusCode() -> Int? {
        lock.lock(); defer { lock.unlock() }
        return lastCloseStatusCode
    }

    func setLastCloseCode(_ code: Int?) {
        lock.lock(); defer { lock.unlock() }
        lastCloseCode = code
    }

    func getLastCloseCode() -> Int? {
        lock.lock(); defer { lock.unlock() }
        return lastCloseCode
    }

    /// Called from the close handler. Starts `work` as the reconnect loop unless one is
    /// already running, in which case this close is folded into it via `againRequested`
    /// instead of racing a second, competing attempt against the first.
    func beginIfIdle(_ work: @escaping () async -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !intentional else { return }
        guard task == nil else {
            againRequested = true
            return
        }
        // Task {} only schedules the closure onto the cooperative pool - it never runs
        // inline - so creating and assigning `task` while still holding the lock cannot
        // deadlock against `finish()`, which will simply block until this unlocks.
        generation &+= 1
        let gen = generation
        task = Task { [weak self] in
            await work()
            self?.finish(gen)
        }
    }

    /// Checked by the loop right before it would report success, and at the start of each
    /// attempt so a close from an earlier, already-retried attempt cannot masquerade as one
    /// that happened after the current attempt's success. Consumes the flag either way.
    func consumeAgainRequested() -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { againRequested = false }
        return againRequested
    }

    private func finish(_ gen: Int) {
        lock.lock(); defer { lock.unlock() }
        guard gen == generation else { return }
        task = nil
    }

    /// Cancel any running reconnect loop and wait for it to fully stop before returning. Task
    /// cancellation is cooperative - `establishSession()`'s awaits do not observe it on their
    /// own - so merely requesting cancellation is not enough; the caller needs the old loop
    /// provably gone before it can safely take over the session itself.
    func stop() async {
        lock.lock()
        let current = task
        task = nil
        lock.unlock()
        guard let current else { return }
        current.cancel()
        await current.value
    }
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
/// ```
public final class BandwidthRTCClient: @unchecked Sendable {

    // MARK: - Public Callbacks

    /// Called when a new remote stream becomes available.
    public var onStreamAvailable: (@Sendable (RtcStream) -> Void)?

    /// Called when a remote stream is removed.
    public var onStreamUnavailable: (@Sendable (String) -> Void)?

    /// Called when the BRTC platform signals readiness.
    public var onReady: (@Sendable (ReadyMetadata) -> Void)?

    /// Called when the remote side disconnects (subscribe ICE disconnected/failed).
    public var onRemoteDisconnected: (@Sendable () -> Void)?

    /// Called when the session needs the application's attention because the SDK could not
    /// repair it by itself. A WebSocket close from anything other than `disconnect()` is not
    /// reported here on its own - the SDK reconnects with backoff and restores published
    /// streams first. This fires only for the outcomes that reconnect cannot paper over:
    /// - `.invalidToken` (HTTP 403) or `.endpointOccupied` (HTTP 409): the gateway refused the
    ///   handshake for a reason that will keep recurring, so no attempt was retried.
    ///   `isConnected` is false.
    /// - `.reconnectFailed`: every retry attempt failed. `isConnected` is false.
    /// - `.publishFailed`: the socket came back but previously published streams could not be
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
    /// Generated once and sent on every connect(), including reconnects; each of those builds a
    /// new SignalingClient (the previous one is dropped when its session is torn down), so the id
    /// lives here rather than in the signaling client. A new BandwidthRTCClient gets a new id.
    private let uniqueId = UUID().uuidString

    var signaling: (any SignalingClientProtocol)?
    /// Test seam: lets unit tests capture the gateway URL (and so the `uniqueId` query param) that
    /// the real `SignalingClient` builds, without opening a network connection. `nil` in production,
    /// which keeps `SignalingClient`'s own default URLSession-backed factory.
    var webSocketFactory: ((URL) -> (any WebSocketProtocol, URLSession?))?
    var peerConnectionManager: (any PeerConnectionManagerProtocol)?
    private var options: RtcOptions?
    private var authParams: RtcAuthParams?

    // Custom ADM — owns mic capture and remote audio playout
    public private(set) var mixingDevice: MixingAudioDevice?

    // MARK: - State

    private(set) public var isConnected = false
    /// True while an outbound or inbound call is active.
    /// Guards against processing stale SDP offers after hangup.
    private(set) var hasActiveCall = false

    /// Owns whether a reconnect is running, whether the application asked to disconnect, and
    /// the last close's HTTP status. See `ReconnectState` for why this needs real
    /// synchronization rather than plain vars.
    private let reconnectState = ReconnectState()

    /// Serializes everything that touches the publishing peer connection's transceivers and
    /// negotiation state: `publish()`'s attach+negotiate, `unpublish()`'s track removal and
    /// renegotiation, `republishRetainedStreams()`, and a gateway-initiated ICE-restart offer on
    /// the publish side. Without this, e.g. an unpublish racing a publish could renegotiate
    /// before the new track is attached, or remove a transceiver mid-offer.
    private let publishLock = AsyncMutex()

    /// First backoff delay, in seconds. Overridable so tests do not have to wait a real second.
    var reconnectBaseDelay: TimeInterval = 1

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
        if let audioDevice = audioDevice {
            self.mixingDevice = audioDevice as? MixingAudioDevice
        }
    }

    // MARK: - Connection

    /// Connect to the BRTC platform using a JWT endpoint token.
    public func connect(authParams: RtcAuthParams, options: RtcOptions? = nil) async throws {
        guard !isConnected else { throw BandwidthRTCError.alreadyConnected }
        // An application-driven connect() always wins over a stale internal retry - wait for
        // any in-flight reconnect to fully stop before this one starts building its own
        // session, so the two can never run establishSession() concurrently against the same
        // peer connection manager.
        await reconnectState.stop()

        self.options = options
        self.authParams = authParams
        reconnectState.setIntentional(false)
        reconnectState.setLastCloseStatusCode(nil)
        reconnectState.setLastCloseCode(nil)

        try await establishSession()
    }

    /// Open the websocket, (re)build the peer connections, and complete the initial SDP handshake.
    /// Used by both `connect()` and the reconnect loop.
    private func establishSession() async throws {
        guard let authParams else { throw BandwidthRTCError.notConnected }

        // Use injected signaling or create new
        let sig: any SignalingClientProtocol
        if let injected = self.signaling {
            sig = injected
        } else {
            let newSig: SignalingClient
            if let webSocketFactory = self.webSocketFactory {
                newSig = SignalingClient(webSocketFactory: webSocketFactory, uniqueId: uniqueId)
            } else {
                newSig = SignalingClient(uniqueId: uniqueId)
            }
            self.signaling = newSig
            sig = newSig
        }

        do {
            try await negotiateSession(sig: sig, authParams: authParams)
        } catch {
            // sig.connect() flips SignalingClient's own isConnected before any RPC exchange
            // happens, so a failure anywhere after that point would otherwise leave it
            // internally marked connected - poisoning every later attempt, whether a fresh
            // connect() or the next iteration of the reconnect loop, with an instant
            // alreadyConnected instead of a real retry. Disconnect it so the same instance
            // (real, or the injected mock in tests) is clean for whatever tries next.
            await sig.disconnect()
            throw error
        }
    }

    private func negotiateSession(sig: any SignalingClientProtocol, authParams: RtcAuthParams) async throws {
        // Register event handlers before connecting
        await registerEventHandlers(on: sig)

        // Connect WebSocket
        try await sig.connect(authParams: authParams, options: options)

        // A reconnect is about to close the previous session's peer connections
        await endCallStatsTrace(reason: "reconnect")
        // The old call streams never fire onStreamUnavailable once their peer connections close
        await endInCallStatsTrace(reason: "reconnect")
        let pcMgr = try preparePeerConnectionManager()

        // Wire up peer connection callbacks
        pcMgr.onStreamAvailable = { [weak self] stream, mediaTypes, trackMetadata in
            let rtcStream = RtcStream(
                mediaStream: stream,
                mediaTypes: mediaTypes,
                from: trackMetadata?.from,
                fromType: trackMetadata?.fromType,
                autoAccepted: trackMetadata?.autoAccepted,
                tags: trackMetadata?.tags
            )
            self?.callStreamAvailable(stream.streamId)
            // Always fire raw callback for backward compatibility
            self?.onStreamAvailable?(rtcStream)
        }
        pcMgr.onStreamUnavailable = { [weak self] streamId in
            self?.callStreamUnavailable(streamId)
            self?.onStreamUnavailable?(streamId)
        }
        pcMgr.onDtmfSent = { [weak self] event in
            self?.onDtmfSent?(event)
        }
        pcMgr.onSubscribingIceConnectionStateChange = { [weak self] state in
            Logger.shared.info("Subscribe ICE state changed: \(state.rawValue)")
            if state == .disconnected || state == .failed {
                Logger.shared.info("Subscribe ICE disconnected/failed — remote side likely hung up, clearing active call")
                self?.hasActiveCall = false
                self?.onRemoteDisconnected?()
            }
        }

        // Send setMediaPreferences to initiate the signaling flow.
        // The server responds with endpointId, deviceId, publishSdpOffer, and subscribeSdpOffer.
        let autoAccept = options?.autoAccept ?? true
        let mediaResult = try await sig.setMediaPreferences(autoAccept: autoAccept)
        Logger.shared.debug("setMediaPreferences result: endpoint=\(mediaResult.endpointId ?? "nil"), hasPublishOffer=\(mediaResult.publishSdpOffer != nil), hasSubscribeOffer=\(mediaResult.subscribeSdpOffer != nil), autoAccept=\(autoAccept)")

        // Answer BOTH initial SDP offers immediately (no tracks).
        // This establishes both peer connections, ICE, DTLS, and data channels right away.
        if let publishOffer = mediaResult.publishSdpOffer?.sdpOffer {
            Logger.shared.debug("Answering initial publish SDP offer (no tracks)...")
            let publishAnswer = try await pcMgr.answerInitialOffer(sdpOffer: publishOffer, pcType: .publish)
            try await sig.answerSdp(sdpAnswer: publishAnswer, peerType: "publish")
            Logger.shared.debug("Initial publish SDP answer sent")
        }

        if let subscribeOffer = mediaResult.subscribeSdpOffer?.sdpOffer {
            Logger.shared.debug("Answering initial subscribe SDP offer...")
            let subscribeAnswer = try await pcMgr.answerInitialOffer(sdpOffer: subscribeOffer, pcType: .subscribe)
            try await sig.answerSdp(sdpAnswer: subscribeAnswer, peerType: "subscribe")
            Logger.shared.debug("Initial subscribe SDP answer sent")
        }

        isConnected = true
        hasActiveCall = true
        Logger.shared.info("Connected to BRTC (endpoint=\(mediaResult.endpointId ?? "unknown"))")
        startCallStatsTrace()

        let readyMetadata = ReadyMetadata(
            endpointId: mediaResult.endpointId,
            deviceId: mediaResult.deviceId
        )
        onReady?(readyMetadata)
    }

    /// Reuse the existing peer connection manager (rebuilding its peer connections) or create one.
    /// Reusing keeps the factory, the audio device, and the retained published streams alive, and
    /// closing the dead peer connections before opening new ones is what stops repeated reconnects
    /// from leaking them.
    private func preparePeerConnectionManager() throws -> any PeerConnectionManagerProtocol {
        if let existing = peerConnectionManager {
            try existing.resetPeerConnections()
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

    /// Disconnect from the BRTC platform.
    public func disconnect() async {
        reconnectState.setIntentional(true)
        // Wait for a running reconnect to fully stop before tearing the session down -
        // cancellation alone does not stop it, since its awaits inside establishSession() do
        // not observe cancellation on their own. Without this a reconnect that was already
        // mid-attempt can finish after cleanupSession() runs and resurrect the connection this
        // call was meant to end, firing a spurious onReady on a session the application was
        // just told is gone.
        await reconnectState.stop()
        await self.cleanupSession()
        Logger.shared.info("Disconnected from BRTC")
    }

    // MARK: - Private: Session Cleanup

    private func cleanupSession() async {
        // Before the peer connections close: the final read has to see them alive
        await endCallStatsTrace(reason: "session cleanup")
        await endInCallStatsTrace(reason: "session cleanup")
        isConnected = false
        hasActiveCall = false
        peerConnectionManager?.cleanup()
        peerConnectionManager = nil
        _ = mixingDevice?.terminateDevice()
        mixingDevice = nil
        await signaling?.disconnect()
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

    // MARK: - Private: Reconnect

    /// Decide what to do about a websocket that closed without the application asking.
    private func handleSocketClosed() {
        guard !reconnectState.isIntentional() else {
            Logger.shared.debug("WebSocket closed after disconnect() - not reconnecting")
            return
        }
        if let fatal = classifyFatalHandshake(reconnectState.getLastCloseStatusCode()) {
            Logger.shared.error("Gateway refused the connection (\(fatal)) - not reconnecting")
            failSession(fatal)
            return
        }
        let closeCode = reconnectState.getLastCloseCode()
        guard let closeCode, retryableCloseCodes.contains(closeCode) else {
            // Only 1001 means "come back on this session". Everything else - including no close
            // frame at all - means retrying would just recreate the same failure, so tear down
            // and let the application (or a fresh connect()) decide what to do next.
            Logger.shared.error("WebSocket closed with non-retryable close code \(closeCode.map(String.init) ?? "none") - not reconnecting")
            failSession(.nonRetryableClose(closeCode))
            return
        }
        // If a reconnect is already running, this close is folded into it (it will notice and
        // loop again right before it would otherwise report success) rather than racing a
        // second, competing attempt against the first.
        reconnectState.beginIfIdle { [weak self] in
            await self?.reconnect()
        }
    }

    /// Re-establish the session with bounded exponential backoff, then restore published streams.
    private func reconnect() async {
        var delay = reconnectBaseDelay
        var lastError: Error = BandwidthRTCError.webSocketDisconnected

        for attempt in 1...maxReconnectAttempts {
            // Jitter matters here specifically: a gateway drain evicts every idle endpoint on an
            // instance within the same sweep, so without it they all wake and retry in lockstep.
            let jittered = delay + Double.random(in: 0...(delay * jitterFraction))
            try? await Task.sleep(nanoseconds: UInt64(jittered * 1_000_000_000))
            if reconnectState.isIntentional() || Task.isCancelled { return }

            // Discard any "again requested" left over from a close during backoff or a prior,
            // already-retried failed attempt - it does not describe this attempt yet, and
            // leaving it set would make the check below after a real success fire on a stale
            // signal instead of a fresh one.
            _ = reconnectState.consumeAgainRequested()

            Logger.shared.info("Reconnect attempt \(attempt)/\(maxReconnectAttempts)")
            reconnectState.setLastCloseStatusCode(nil)
            reconnectState.setLastCloseCode(nil)
            do {
                try await establishSession()
            } catch {
                lastError = error
                Logger.shared.warn("Reconnect attempt \(attempt) failed: \(error)")
                if let fatal = fatalHandshakeError(for: error) {
                    Logger.shared.error("Gateway refused the connection - not retrying")
                    await cleanupSession()
                    onDisconnected?(fatal)
                    return
                }
                delay = min(delay * 2, maxReconnectDelay)
                continue
            }

            // The socket is back. Restore published streams once; a failure here leaves the
            // session up but not publishing, so it has to reach the application rather than
            // being retried into a 409 from the gateway.
            do {
                try await republishRetainedStreams()
            } catch {
                // The most likely reason republish itself throws is the socket dying again
                // mid-republish - which is exactly when the close handler sets
                // againRequested rather than scheduling a competing attempt, since this loop
                // is still marked running. Check for that before telling the application the
                // session is up but not publishing; it may not be up at all.
                if reconnectState.consumeAgainRequested() {
                    Logger.shared.warn("Session dropped again during republish - retrying")
                    delay = reconnectBaseDelay
                    continue
                }
                Logger.shared.error("Failed to restore published streams after reconnect: \(error)")
                onDisconnected?(.publishFailed(error.localizedDescription))
                return
            }

            // A close can arrive between establishSession() succeeding and here - the "close"
            // event fires as soon as the socket drops, which can be before republish even
            // finishes - fast enough that handleSocketClosed()'s "already running" check would
            // otherwise fold it into this same attempt and never schedule anything to fix the
            // session it describes. Check the flag it left rather than assuming the session
            // that was healthy a moment ago still is.
            guard reconnectState.consumeAgainRequested() else {
                Logger.shared.info("Reconnected")
                return
            }
            Logger.shared.warn("Session dropped again before reconnect could finish - retrying")
            delay = reconnectBaseDelay
        }

        // Reached by exhausting every attempt; a refusal we will not retry returns from inside
        // the loop above instead of falling through to here.
        Logger.shared.error("Reconnect attempts exhausted: \(lastError)")
        await cleanupSession()
        onDisconnected?(.reconnectFailed(lastError.localizedDescription))
    }

    /// Tear the session down and tell the application, for failures we will not retry.
    private func failSession(_ error: BandwidthRTCError) {
        Task { [weak self] in
            await self?.cleanupSession()
            self?.onDisconnected?(error)
        }
    }

    /// Handshake rejections surfaced through the RPC layer rather than the upgrade response.
    /// The only source of a fatal classification today is `lastCloseStatusCode`, an HTTP status
    /// on the upgrade response - a JSON-RPC error code from a later call, if the gateway ever
    /// sends one for the same condition, is a different numbering scheme entirely and is not
    /// comparable against it, so this does not attempt to guess at one.
    private func fatalHandshakeError(for error: Error) -> BandwidthRTCError? {
        if let fatal = classifyFatalHandshake(reconnectState.getLastCloseStatusCode()) { return fatal }
        if case BandwidthRTCError.invalidToken = error { return .invalidToken }
        return nil
    }

    /// Re-attach every retained published stream to the new publishing peer connection and
    /// renegotiate once for all of them. A no-op when nothing was ever published.
    private func republishRetainedStreams() async throws {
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
            let result = try await signalingClient.offerSdp(sdpOffer: localOffer, peerType: "publish")
            try await pcManager.applyPublishAnswer(localOffer: localOffer, remoteAnswer: result.sdpAnswer)
        }
        Logger.shared.info("Republished retained streams")
    }

    // MARK: - Publishing

    /// Publish local audio.
    /// Adds local tracks, then creates a client-initiated offer sent via offerSdp.
    public func publish(audio: Bool = true, alias: String? = nil) async throws -> RtcStream {
        guard isConnected, let pcManager = peerConnectionManager, let signalingClient = signaling else {
            throw BandwidthRTCError.notConnected
        }

        // 1. Wait for the publish PC's initial ICE handshake to complete.
        //    The server rejects offerSdp with "peer not ready" if the initial
        //    handshake hasn't finished.
        Logger.shared.debug("Waiting for publish PC ICE to connect...")
        try await pcManager.waitForPublishIceConnected()
        Logger.shared.debug("Publish PC ICE connected — proceeding with publish")

        // Adding the track, creating the offer, and applying the answer all have to happen
        // atomically: an unpublish() (or a gateway ICE-restart offer) racing in between could
        // otherwise remove a transceiver mid-offer, or renegotiate before this track is attached.
        let mediaStream = try await publishLock.withLock { () -> RTCMediaStream in
            // 2. Add local audio track to the publishing peer connection
            let mediaStream = pcManager.addLocalTracks(audio: audio)

            // 3. Create a client-initiated offer with the newly added tracks
            let localOffer = try await pcManager.createPublishOffer()
            Logger.shared.debug("Created publish offer with local tracks")

            // 4. Send the offer to the server via offerSdp — server returns an SDP answer
            let result = try await signalingClient.offerSdp(sdpOffer: localOffer, peerType: "publish")
            Logger.shared.debug("Server answered publish offer")

            // 5. Apply the server's answer as remote description, and our offer as local description
            try await pcManager.applyPublishAnswer(localOffer: localOffer, remoteAnswer: result.sdpAnswer)
            Logger.shared.debug("Publish SDP exchange complete")
            return mediaStream
        }

        var mediaTypes: [MediaType] = []
        if audio { mediaTypes.append(.audio) }

        let stream = RtcStream(mediaStream: mediaStream, mediaTypes: mediaTypes, alias: alias)
        Logger.shared.info("Published stream \(stream.streamId)")
        return stream
    }

    /// Unpublish a previously published stream.
    /// Removes the stream's tracks from the publish peer connection and renegotiates with the server.
    public func unpublish(stream: RtcStream) async throws {
        guard let pcManager = peerConnectionManager else {
            // Never connected at all - there is nothing local to stop either.
            throw BandwidthRTCError.notConnected
        }

        guard isConnected, let signalingClient = signaling else {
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
                let localOffer = try await pcManager.createPublishOffer()
                let result = try await signalingClient.offerSdp(sdpOffer: localOffer, peerType: "publish")
                try await pcManager.applyPublishAnswer(localOffer: localOffer, remoteAnswer: result.sdpAnswer)
            }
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

    /// Send DTMF tones.
    /// - Parameters:
    ///   - tone: The DTMF tones to send — characters from `[0-9,*,#,A-D]`
    ///   - duration: Tone duration in milliseconds (default 100, range 70–6000)
    ///   - interToneGap: Gap between tones in milliseconds (default 70, minimum 50)
    public func sendDtmf(_ tone: String, duration: Int = 100, interToneGap: Int = 70) {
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

    /// Request an outbound connection to a phone number, endpoint, or call ID.
    public func requestOutboundConnection(id: String, type: EndpointType) async throws -> OutboundConnectionResult {
        guard let sig = signaling, isConnected else { throw BandwidthRTCError.notConnected }
        hasActiveCall = true
        return try await sig.requestOutboundConnection(id: id, type: type)
    }

    /// Hang up a connection.
    public func hangupConnection(endpoint: String, type: EndpointType) async throws -> HangupResult {
        guard let sig = signaling, isConnected else { throw BandwidthRTCError.notConnected }
        Logger.shared.info("hangupConnection called (endpoint=\(endpoint), type=\(type))")
        let result = try await sig.hangupConnection(endpoint: endpoint, type: type)
        Logger.shared.info("hangupConnection succeeded (result=\(result.result ?? "nil")) — clearing active call")
        hasActiveCall = false
        return result
    }

    /// Accept a parked inbound call, allowing audio to flow.
    /// Used when `autoAccept: false` is set in RtcOptions; the call remains ringing until accepted.
    public func acceptStream() async throws {
        guard let sig = signaling, isConnected else { throw BandwidthRTCError.notConnected }
        Logger.shared.info("acceptStream called")
        try await sig.acceptStream()
        Logger.shared.debug("acceptStream succeeded")
    }

    /// Decline (reject) a parked inbound call.
    /// Used when `autoAccept: false` is set in RtcOptions; ends the ringing call.
    public func declineStream() async throws {
        guard let sig = signaling, isConnected else { throw BandwidthRTCError.notConnected }
        Logger.shared.info("declineStream called")
        try await sig.declineStream()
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
            Task {
                await self.handleSdpOffer(data)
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
            self.onReady?(metadata)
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
            self.isConnected = false
            self.hasActiveCall = false
            self.reconnectState.setLastCloseStatusCode(status)
            self.reconnectState.setLastCloseCode(closeCode)
            // The peer connections are dead but are kept (along with the audio device and the
            // retained published streams) until the next attempt resets them. handleSocketClosed
            // decides whether that next attempt happens at all: an application-initiated
            // disconnect or a fatal handshake status (403/409) skips straight to onDisconnected
            // instead of reconnecting into a refusal that will only recur.
            self.handleSocketClosed()
        }
    }

    /// Routes a gateway "sdpOffer" notification by `peerType`: `"publish"` is a gateway-initiated
    /// ICE restart on the publishing connection (the gateway owns ICE restart end-to-end - the
    /// SDK never initiates one itself); anything else, including a missing `peerType` for older
    /// gateways, is the existing subscribe renegotiation.
    private func handleSdpOffer(_ data: Data) async {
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
            await handlePublishSdpOffer(notification, pcManager: pcManager, sig: sig)
        } else {
            await handleSubscribeSdpOffer(notification, pcManager: pcManager, sig: sig)
        }
    }

    private func handleSubscribeSdpOffer(
        _ notification: SDPOfferNotification,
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

            try await sig.answerSdp(sdpAnswer: answerSdp, peerType: "subscribe")

            Logger.shared.debug("<<< Subscribe SDP answer sent (revision=\(notification.sdpRevision.map(String.init) ?? "auto"))")
        } catch {
            Logger.shared.error("Failed to handle subscribe SDP offer: \(error)")
        }
    }

    /// A gateway-initiated ICE restart on the publishing connection (see `handleSdpOffer`). Runs
    /// under `publishLock` so it can't interleave with `publish()`/`unpublish()`'s own
    /// negotiations against the same peer connection.
    private func handlePublishSdpOffer(
        _ notification: SDPOfferNotification,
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

            try await sig.answerSdp(sdpAnswer: answerSdp, peerType: "publish")

            Logger.shared.debug("<<< Publish SDP answer sent (revision=\(notification.sdpRevision.map(String.init) ?? "auto"))")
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
