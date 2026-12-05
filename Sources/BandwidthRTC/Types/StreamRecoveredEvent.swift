import Foundation

/// Delivered by `onStreamRecovered` when a call stream survived a lost connection and the SDK has
/// attached its new remote audio to the stream the application already holds.
public struct StreamRecoveredEvent: Sendable {
    /// The gateway's stream id; unchanged by the recovery.
    public let streamId: String

    /// The same stream the application received in `onStreamAvailable`: equal to it, and wrapping
    /// the same `RTCMediaStream` object.
    public let stream: RtcStream

    /// Old remote track id to new remote track id. Remote track ids change whenever the peer
    /// connections are rebuilt; an application that kept a track of its own rebinds with this.
    public let trackIds: [String: String]

    public init(streamId: String, stream: RtcStream, trackIds: [String: String]) {
        self.streamId = streamId
        self.stream = stream
        self.trackIds = trackIds
    }
}
