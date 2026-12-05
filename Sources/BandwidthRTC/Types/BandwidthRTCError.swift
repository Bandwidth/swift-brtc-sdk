import Foundation

/// Errors that can occur during BRTC operations.
public enum BandwidthRTCError: Error, LocalizedError, Equatable {
    case invalidToken
    /// The gateway rejected the connection because another device already holds this endpoint (HTTP 409).
    case endpointOccupied
    case connectionFailed(String)
    case signalingError(String)
    case webSocketDisconnected
    case sdpNegotiationFailed(String)
    case mediaAccessDenied
    case alreadyConnected
    case notConnected
    case publishFailed(String)
    case rpcError(code: Int, message: String)
    case notSupported(String)
    case noActiveCall
    case reconnectFailed(String)
    /// unpublish() removed the stream's local tracks, but renegotiating that removal with the
    /// gateway failed - the stream is no longer publishing locally even though the failure means
    /// this couldn't be confirmed.
    case unpublishRenegotiationFailed(String)
    /// The gateway closed the WebSocket with a close code reserved for "do not retry" (4401 or
    /// 4409), so the session ended instead of being recovered. Every other close is recovered.
    case nonRetryableClose(Int?)

    public var errorDescription: String? {
        switch self {
        case .invalidToken:
            return "Invalid or expired endpoint token"
        case .endpointOccupied:
            return "Endpoint already has an active connection from a different device"
        case .connectionFailed(let detail):
            return "Connection failed: \(detail)"
        case .signalingError(let detail):
            return "Signaling error: \(detail)"
        case .webSocketDisconnected:
            return "WebSocket disconnected unexpectedly"
        case .sdpNegotiationFailed(let detail):
            return "SDP negotiation failed: \(detail)"
        case .mediaAccessDenied:
            return "Camera or microphone access denied"
        case .alreadyConnected:
            return "Already connected to BRTC"
        case .notConnected:
            return "Not connected to BRTC"
        case .publishFailed(let detail):
            return "Publish failed: \(detail)"
        case .rpcError(let code, let message):
            return "RPC error (\(code)): \(message)"
        case .notSupported(let detail):
            return "Operation not supported: \(detail)"
        case .noActiveCall:
            return "No active call to answer or end"
        case .reconnectFailed(let detail):
            return "Reconnect failed: \(detail)"
        case .unpublishRenegotiationFailed(let detail):
            return "Stream was unpublished locally, but renegotiation with the gateway failed: \(detail)"
        case .nonRetryableClose(let code):
            return "WebSocket closed with a non-retryable close code\(code.map { " (\($0))" } ?? "")"
        }
    }
}

/// What an error delivered by `onDisconnected` means. The same strings are used by the
/// JavaScript and Android SDKs.
public enum BandwidthRTCErrorCode: String, Sendable {
    /// The connection was lost and the recovery window ended without a recovery. The session has
    /// ended.
    case connectionLost = "CONNECTION_LOST"
    /// The gateway closed with a "do not retry" close code (4401 or 4409). The session has ended.
    case connectionClosed = "CONNECTION_CLOSED"
    /// The session came back but previously published streams could not be restored. The
    /// session is still up.
    case republishFailed = "REPUBLISH_FAILED"
    /// `connect()` could not set the session up. The session was not established.
    case connectFailed = "CONNECT_FAILED"
}

extension BandwidthRTCError {
    /// True when the error means the session has ended (or, for `.connectionFailed`, was never
    /// set up): no further callbacks follow and the application must call `connect()` again to
    /// get a new session. False when the session is still up.
    public var terminal: Bool {
        switch self {
        case .reconnectFailed, .nonRetryableClose, .connectionFailed:
            return true
        default:
            return false
        }
    }

    /// The meaning of an error delivered by `onDisconnected`, where it is meant to be read: some
    /// errors a method throws read a code too (a `.publishFailed` from `publish()` reads
    /// `republishFailed`, a `.connectionFailed` from `connect()` reads `connectFailed`), and there
    /// it says nothing more than the error itself.
    public var code: BandwidthRTCErrorCode? {
        switch self {
        case .connectionFailed:
            return .connectFailed
        case .reconnectFailed:
            return .connectionLost
        case .nonRetryableClose:
            return .connectionClosed
        case .publishFailed:
            return .republishFailed
        default:
            return nil
        }
    }
}
