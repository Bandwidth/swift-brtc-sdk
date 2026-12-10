import Foundation
import WebRTC

/// Configuration options for the BRTC connection.
public struct RtcOptions: Sendable {
    /// Override the default WebSocket gateway URL.
    public var websocketUrl: String?

    /// Custom ICE servers (STUN/TURN).
    public var iceServers: [RTCIceServer]?

    /// ICE transport policy. Defaults to `.all`.
    public var iceTransportPolicy: RTCIceTransportPolicy?

    /// Audio processing and format options. Defaults to SDK defaults (48 kHz, mono, voiceChat mode).
    public var audioProcessing: AudioProcessingOptions

    /// Whether inbound calls should auto-accept (audio flows immediately) or be parked (awaiting explicit accept/decline).
    /// Defaults to `true` (auto-accept).
    public var autoAccept: Bool

    /// How long, in seconds, the SDK keeps trying to recover the session after the connection is
    /// lost, reconnecting with the same device id. Measured from when the loss is noticed; it
    /// bounds when a new attempt may start, and an attempt still waiting for its socket to open
    /// when it ends is abandoned. When it ends without a recovery, the session ends. Defaults to
    /// 60.
    public var recoveryWindow: TimeInterval

    /// Pause, in seconds, between a failed recovery attempt and the next one starting. Defaults to 1.
    public var recoveryAttemptInterval: TimeInterval

    /// Seconds without a gateway heartbeat on the data channel after which the connection is
    /// treated as lost. The watch starts at the first heartbeat, so a gateway that never sends one
    /// is never reported. Defaults to 10.
    public var heartbeatTimeout: TimeInterval

    public init(
        websocketUrl: String? = nil,
        iceServers: [RTCIceServer]? = nil,
        iceTransportPolicy: RTCIceTransportPolicy? = nil,
        audioProcessing: AudioProcessingOptions = AudioProcessingOptions(),
        autoAccept: Bool = true,
        recoveryWindow: TimeInterval = 60,
        recoveryAttemptInterval: TimeInterval = 1,
        heartbeatTimeout: TimeInterval = 10
    ) {
        self.websocketUrl = websocketUrl
        self.iceServers = iceServers
        self.iceTransportPolicy = iceTransportPolicy
        self.audioProcessing = audioProcessing
        self.autoAccept = autoAccept
        self.recoveryWindow = recoveryWindow
        self.recoveryAttemptInterval = recoveryAttemptInterval
        self.heartbeatTimeout = heartbeatTimeout
    }
}
