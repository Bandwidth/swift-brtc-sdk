import Foundation
import WebRTC

/// Sole owner of the remote call streams the application holds.
///
/// Each call stream is keyed on the gateway's stream id (the msid), never on a native track, peer
/// connection, mid or SSRC. The application gets an `RtcStream` whose `mediaStream` is an
/// SDK-owned container made by the peer connection factory (which outlives every peer
/// connection); the remote audio track is put into that container. When the source of the audio
/// changes (new peer connections after a recovery, a new native track), `attach` moves the new
/// track into the same container, so the application keeps the same stream object and hears the
/// new audio without doing anything.
///
/// `attach` is the one entry point that creates or rewires a stream. Thread-safe: stream callbacks
/// arrive on the main queue while the recovery loop runs elsewhere.
final class CallStreamRegistry: @unchecked Sendable {

    enum AttachOutcome {
        /// A call stream the SDK did not hold: deliver `onStreamAvailable` once.
        case added(RtcStream)
        /// A held call stream got a new source: deliver `onStreamRecovered`.
        case recovered(StreamRecoveredEvent)
        /// The same track again (a repeated offer or notification): deliver nothing.
        case duplicate
    }

    private struct Entry {
        let stream: RtcStream
        /// nil only for a stream that arrived with no audio track (the gateway always sends one
        /// per call; tolerated rather than dropped)
        var track: RTCAudioTrack?
        /// Whether `onStreamAvailable` has been delivered for it (see `claimAnnouncement`)
        var announced = false
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    /// Held streams a recovery has not brought back yet.
    private var awaitingRecovery: Set<String> = []

    /// Creates the stream for a new id, or moves `track` into the held stream for a known id.
    /// When the track ids differ, the new track is added before the old one is removed, so the
    /// container never passes through a state with no track. When they are equal, the old track
    /// has to be removed first (see the body).
    func attach(
        streamId: String,
        track: RTCAudioTrack?,
        mediaTypes: [MediaType],
        metadata: TrackMetadata?,
        makeContainer: (String) -> RTCMediaStream
    ) -> AttachOutcome {
        lock.lock()
        defer { lock.unlock() }
        awaitingRecovery.remove(streamId)

        guard var entry = entries[streamId] else {
            let container = makeContainer(streamId)
            if let track {
                container.addAudioTrack(track)
            }
            // Caller details are fixed here; a later rewire never changes or re-delivers them
            let stream = RtcStream(
                mediaStream: container,
                mediaTypes: mediaTypes,
                from: metadata?.from,
                fromType: metadata?.fromType,
                // A gateway that omits the field means false
                autoAccepted: metadata?.autoAccepted ?? false,
                tags: metadata?.tags
            )
            entries[streamId] = Entry(stream: stream, track: track)
            return .added(stream)
        }

        if entry.track === track {
            return .duplicate
        }
        let oldTrack = entry.track
        let container = entry.stream.mediaStream
        if let oldTrack, let track, oldTrack.trackId == track.trackId {
            // A media stream holds at most one track per id: libwebrtc refuses to add a track
            // whose id is already present, and removes by id. A new track with the old one's id
            // (the gateway can reuse the msid track id on the recovered peer) can only go in
            // after the old one is out. Both steps run under the registry lock, before any
            // application callback for this rewire.
            container.removeAudioTrack(oldTrack)
            container.addAudioTrack(track)
        } else {
            if let track {
                container.addAudioTrack(track)
            }
            if let oldTrack {
                container.removeAudioTrack(oldTrack)
            }
        }
        entry.track = track
        entries[streamId] = entry
        var trackIds: [String: String] = [:]
        if let oldTrack, let track {
            trackIds[oldTrack.trackId] = track.trackId
        }
        return .recovered(StreamRecoveredEvent(streamId: streamId, stream: entry.stream, trackIds: trackIds))
    }

    /// Claims the one `onStreamAvailable` for a held stream: true the first time for that stream,
    /// false afterwards (or for an id that is not held). A stream can become deliverable from two
    /// places at once (the stream callback on the main queue, and the end of a recovery); only
    /// the caller that gets true delivers it.
    func claimAnnouncement(_ streamId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[streamId], !entry.announced else {
            return false
        }
        entry.announced = true
        entries[streamId] = entry
        return true
    }

    /// Whether `onStreamAvailable` has been delivered for a held stream (false for an id that is
    /// not held).
    func isAnnounced(_ streamId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries[streamId]?.announced ?? false
    }

    /// Ids of held streams whose `onStreamAvailable` has not been delivered yet (they arrived
    /// while a recovery was running).
    func unannouncedStreamIds() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries.filter { !$0.value.announced }.keys.sorted()
    }

    /// Marks every held stream as not yet brought back by the recovery that is starting.
    func beginRecovery() {
        lock.lock()
        defer { lock.unlock() }
        awaitingRecovery = Set(entries.keys)
    }

    /// A held stream the recovery had brought back was removed again by a later offer before the
    /// recovery completed: it counts as not brought back (`notRecovered`), unless another offer
    /// of this recovery brings it back again (`attach`).
    func markNotRecovered(_ streamId: String) {
        lock.lock()
        defer { lock.unlock() }
        if entries[streamId] != nil {
            awaitingRecovery.insert(streamId)
        }
    }

    /// Ids of the held streams the finished recovery did not bring back. They are still held;
    /// the caller reports each one ended and then calls `release`.
    func notRecovered() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let missing = awaitingRecovery.filter { entries[$0] != nil }.sorted()
        awaitingRecovery.removeAll()
        return missing
    }

    /// Ids of every held stream.
    func heldStreamIds() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries.keys.sorted()
    }

    /// Stream id to the id of the remote track currently in its container (streams with no track
    /// are left out).
    func heldTrackIds() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return entries.compactMapValues { $0.track?.trackId }
    }

    /// The stream the application holds for `streamId`, if it is held.
    func stream(for streamId: String) -> RtcStream? {
        lock.lock()
        defer { lock.unlock() }
        return entries[streamId]?.stream
    }

    func contains(_ streamId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries[streamId] != nil
    }

    /// Stops holding a stream but leaves its track in the container for now, so the stream the
    /// application holds is unchanged until its `onStreamUnavailable` has been delivered. Returns
    /// the closure that empties the container (call it after that callback returns), or nil for
    /// an id that is not held.
    func detach(_ streamId: String) -> (() -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries.removeValue(forKey: streamId) else {
            return nil
        }
        awaitingRecovery.remove(streamId)
        return {
            if let track = entry.track {
                entry.stream.mediaStream.removeAudioTrack(track)
            }
        }
    }

    /// Stops holding a stream: removes its track from the container. Call after
    /// `onStreamUnavailable` has returned, so the stream stays valid while the application
    /// handles it. Returns false for an id that is not held.
    @discardableResult
    func release(_ streamId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries.removeValue(forKey: streamId) else {
            return false
        }
        awaitingRecovery.remove(streamId)
        if let track = entry.track {
            entry.stream.mediaStream.removeAudioTrack(track)
        }
        return true
    }
}
