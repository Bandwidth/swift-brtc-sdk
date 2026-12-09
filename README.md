# Bandwidth RTC Swift SDK

An iOS SDK for building real-time audio communication apps on the [Bandwidth](https://www.bandwidth.com) platform. Wraps WebRTC and connects to the Bandwidth BRTC gateway over a JSON-RPC 2.0 WebSocket signaling channel. Distributed as a signed XCFramework via Swift Package Manager.

For product documentation, see the [Bandwidth RTC developer docs](https://dev.bandwidth.com/docs/brtc/).

---

## Requirements

- iOS 15+
- Swift 5.9+
- Xcode 16+
- Swift Package Manager

---

## Installation

### Swift Package Manager

In Xcode, go to **File → Add Package Dependencies** and enter the repository URL. Or add it directly to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Bandwidth/swift-brtc-sdk", from: "1.0.0"),
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "BandwidthRTC", package: "swift-brtc-sdk")
        ]
    ),
]
```

---

## Quick Start

```swift
import BandwidthRTC

class CallService {
    let client = BandwidthRTCClient()

    func startCall(token: String) async throws {
        // Called when a remote participant starts streaming
        client.onStreamAvailable = { stream in
            print("Remote stream available: \(stream.streamId)")
        }

        // Called when a remote participant stops streaming
        client.onStreamUnavailable = { streamId in
            print("Remote stream removed: \(streamId)")
        }

        // Called once the gateway signals readiness
        client.onReady = { metadata in
            print("Connected — endpointId: \(metadata.endpointId ?? "unknown")")
        }

        // A lost connection is recovered by the SDK; these say when that starts and ends
        client.onReconnecting = {
            print("Reconnecting")
        }
        client.onReconnected = {
            print("Reconnected")
        }

        // Called when the session could not be repaired automatically (see Reconnecting)
        client.onDisconnected = { error in
            print("Session needs attention: \(error.localizedDescription)")
        }

        // Connect and publish local microphone audio
        try await client.connect(authParams: RtcAuthParams(endpointToken: token))
        let localStream = try await client.publish(audio: true)
        print("Publishing local audio: \(localStream.streamId)")
    }

    func endCall() async {
        await client.disconnect()
    }
}
```

---

## Callbacks

| Property | When it fires |
|---|---|
| `onReady` | Gateway signals the endpoint is ready to receive calls |
| `onStreamAvailable` | A remote participant begins streaming audio |
| `onStreamUnavailable` | A remote participant stops streaming |
| `onReconnecting` | The connection was lost and the SDK is reconnecting the session; once per loss, not per attempt |
| `onReconnected` | The session reconnected; once per completed recovery, also when no stream survived. Not called when the recovery fails (`onDisconnected` is) |
| `onStreamRecovered` | A stream survived the reconnection; audio resumes through the same stream, nothing to do |
| `onRemoteDisconnected` | Deprecated and never called. Use `onReconnecting` / `onReconnected` for a lost connection and `onStreamUnavailable` for a call that ended |
| `onDisconnected` | The session needs your attention and could not be repaired automatically (see Reconnecting) |
| `onLocalAudioLevel` | Per-chunk Float32 mic samples (for visualization) |
| `onRemoteAudioLevel` | Per-chunk Float32 remote playout samples (for visualization) |

The session reconnects (`onReconnecting`, then `onReconnected`) and a stream is recovered
(`onStreamRecovered`). At the end of a reconnection the callbacks come in this order: the
`onStreamUnavailable` / `onStreamRecovered` calls, then `onReconnected`, then the
`onStreamAvailable` of any call offered while reconnecting. These callbacks of a completed
reconnection, and `onReconnecting`, are called on the main queue.

Once `disconnect()` has started running, none of them is delivered. `disconnect()` is `async`: a
`Task { await client.disconnect() }` started from inside one of these callbacks starts running
later. From a main-actor Task that is after the rest of the current batch has been delivered;
from another Task, some of the rest may still come first. This is the intended behaviour.

Do not block the main thread waiting for `disconnect()`. On a connected session it reads the
final call stats, whose result is delivered on the main queue; if the main thread is blocked,
that read gives up after its own timeout and `disconnect()` completes after a short delay.

`isConnected` is false from the moment `disconnect()` is called, before it returns.

`onReady` is called once per session, at the first `ready` the gateway sends for it; it is not
called again after a reconnection. `connect()` returns once the session is set up and that first
`ready` has arrived, after `onReady`. **This is later than in earlier releases**, where
`connect()` returned as soon as the setup was answered. If the connection is lost after the setup
is answered and before `ready`, the SDK recovers it inside `connect()` (`onReconnecting`, then
`onReconnected`): `connect()` returns once the session is back, and throws the terminal error
(the one `onDisconnected` gets) if it cannot be recovered. `disconnect()` while `connect()` waits makes it throw `notConnected`. There is no time
limit on the wait for `ready` beyond the connection's own. `publish()` and the other actions can
be called as soon as the setup has finished, also while `connect()` still waits for `ready`. An
action whose request has not gone out when the connection is lost fails with `notConnected` and
is not sent later. A `publish()` still in progress when you call `disconnect()` fails with
`publishFailed("disconnect() was called while publishing")`, or with `notConnected` if its offer
had been sent and the answer had not come yet; either way its media is released.

### Where each callback is called

| Callback | Queue |
|---|---|
| `onStreamAvailable` | The main queue |
| `onStreamUnavailable` | The main queue; at a terminal end, the SDK's background task that then calls `onDisconnected` |
| `onStreamRecovered` | The main queue |
| `onReconnecting` | The main queue |
| `onReconnected` | The main queue |
| `onReady` | A background thread. When the session's first `ready` comes during a reconnection, `onReady` may come before or after `onReconnected` |
| `onDisconnected` | `.reconnectFailed` and `.nonRetryableClose`: a background task, never the main queue. `.publishFailed`: a background queue, after the reconnection's other callbacks. `.connectionFailed`: a background queue, as `connect()` throws |
| `onRemoteDisconnected` | Never called (deprecated) |
| `onLocalAudioLevel`, `onRemoteAudioLevel` | The main queue |
| `onDtmfSent` | The thread that called `sendDtmf`, before it returns |
| `getCallStats` completion | The main queue; the calling thread when there is no session |

An `onReconnecting` still waiting on the main queue when the session ends for good is not
delivered. While the application keeps the main queue busy, the callbacks of a completed
reconnection still waiting there are not ordered against the terminal end of a later loss, and can
arrive after its `onDisconnected`.

`onStreamAvailable` can fire at any time, including just after `hangupConnection()`: present or
hang up every stream. With CallKit, use `AudioProcessingOptions.manualAudioSessionActivation`. An
action made while reconnecting (`hangupConnection()`, `acceptStream()`, `declineStream()`,
`publish()`, `requestOutboundConnection()`) fails with `notConnected`, and is not sent later; after
`onStreamRecovered`, hang up again if the user ended the call meanwhile.

---

## Reconnecting

When the connection is lost for any reason other than your own `disconnect()` (the WebSocket
closes or fails, the gateway's heartbeat stops, a peer connection fails, or the network changes),
the SDK recovers the session by itself. It reconnects with the same device id, one attempt at a
time, `recoveryAttemptInterval` apart (1 s by default), for up to `recoveryWindow` (60 s by
default). The call streams you hold stay valid: a call that survived gets `onStreamRecovered` and
its audio resumes through the same stream; a call that ended during the outage gets
`onStreamUnavailable`. Published streams are offered again on the new connection.

`onReconnecting` fires when the recovery starts and `onReconnected` when it completes. In between,
`isConnected` is false and every action (`hangupConnection()`, `acceptStream()`,
`declineStream()`, `publish()`, `requestOutboundConnection()`) fails at once with `notConnected`;
nothing is queued, and DTMF is dropped. An `unpublish()` made while reconnecting, or still in
progress when the connection is lost, ends locally: the stream's tracks stop and nothing is sent.
A `publish()` whose offer was sent just before the connection was lost, with no answer yet,
does not fail: its stream is offered again by the reconnection, and `publish()` returns it once
the session is back (it throws the terminal error if the session cannot be recovered,
`notConnected` if you call `disconnect()` meanwhile, and `publishFailed` if offering it again
fails). A `connect()` made meanwhile waits for the outcome, and throws the terminal error if the
session cannot be recovered.
`disconnect()` returns at once, and nothing more is reported for the session.

`onDisconnected` fires only when the SDK could not repair the session:

- **`.reconnectFailed(cause)`** - the recovery window ended without a recovery (the cause names an
  HTTP 403 or 409 refusal when there was one). The session has ended and every call stream got
  `onStreamUnavailable` first; `isConnected` is false. Call `connect()` again.
- **`.nonRetryableClose(code)`** - the gateway closed with a "do not retry" code (4401 or 4409).
  The session has ended and every call stream got `onStreamUnavailable` first; `isConnected` is
  false.
- **`.publishFailed`** - the session came back but the published streams could not be restored.
  `isConnected` is still true; call `publish()` again yourself.
- **`.connectionFailed(cause)`** - `connect()` could not set the session up: the upgrade was
  refused, the setup was answered with an error, the connection closed before the setup was
  answered, or the setup failed after it. `connect()` also throws its own error, which can be a
  different case (for example `.invalidToken`). Not reported for a `connect()` called while
  connected, nor for one you abandon with `disconnect()`.

Each of these carries a `code` and `terminal`:

| Error | `code` | `terminal` |
|---|---|---|
| `.connectionFailed` | `CONNECT_FAILED` | true |
| `.reconnectFailed` | `CONNECTION_LOST` | true |
| `.nonRetryableClose` | `CONNECTION_CLOSED` | true |
| `.publishFailed` | `REPUBLISH_FAILED` | false |

---

## Call stats and diagnostics

`getCallStats(previousSnapshot:completion:)` returns a `CallStatsSnapshot` for the current call.

The snapshot also carries per-peer counters, each read from that peer connection's own stats report (audio RTP only), so stats can be attributed to the peer they came from:

- `publishPeer` - the peer connection that sends local media.
- `subscribePeer` - the peer connection that receives remote media.

Each is a `PeerCallStats` with `packetsSent`, `bytesSent`, `packetsReceived` and `bytesReceived`. Normally only the sent fields of `publishPeer` and the received fields of `subscribePeer` are non-zero. All counters are 0 for a peer connection that has no stats yet. The existing flat fields (`packetsSent`, `bytesReceived`, and so on) are unchanged.

The SDK also writes call stats to the debug log (set `logLevel` to `.debug`):

- **Every 5 minutes** while connected ("Call stats"), and once more when the session ends ("Final call stats").
- **Every 10 seconds** while a call is active, meaning at least one subscribe stream is available ("In-call stats"), and once more when the call ends ("Final in-call stats"). The two traces run independently and may log at the same moment.

Client logs are also sent to Bandwidth as `deviceDiagnostics` notifications over the signaling connection: every log line at every level, whatever `logLevel` is set to, in a batch every 5 minutes while connected and a final batch on `disconnect()`. Whether Bandwidth keeps them is decided server side for your account. No SDK setting is needed.

---

## Configuration

### `BandwidthRTCClient` init

| Parameter | Type | Default | Description |
|---|---|---|---|
| `logLevel` | `LogLevel` | `.warn` | SDK log verbosity (`.off`, `.error`, `.warn`, `.info`, `.debug`, `.trace`) |

### `RtcAuthParams`

Passed to `connect(authParams:options:)`.

| Field | Type | Required | Description |
|---|---|---|---|
| `endpointToken` | `String` | Yes | JWT endpoint token obtained from the Bandwidth Endpoints API |

### `RtcOptions`

Passed as `options` to `connect(authParams:options:)`. All fields are optional.

| Field | Type | Default | Description |
|---|---|---|---|
| `websocketUrl` | `String?` | `nil` | Override the default BRTC gateway WebSocket URL |
| `iceServers` | `[RTCIceServer]?` | `nil` | Custom STUN/TURN servers. Uses WebRTC defaults when `nil` |
| `iceTransportPolicy` | `RTCIceTransportPolicy?` | `.all` | Restrict ICE candidate types (e.g. `.relay` to force TURN) |
| `audioProcessing` | `AudioProcessingOptions` | See below | Audio session, sample rate, and buffer configuration |
| `autoAccept` | `Bool` | `true` | Whether inbound calls are accepted at once or parked until `acceptStream()` / `declineStream()` |
| `recoveryWindow` | `TimeInterval` | `60` | How long, in seconds, the SDK keeps trying to recover the session after a lost connection |
| `recoveryAttemptInterval` | `TimeInterval` | `1` | Pause, in seconds, between a failed recovery attempt and the next |
| `heartbeatTimeout` | `TimeInterval` | `10` | Seconds without a gateway heartbeat after which the connection is treated as lost |

### `AudioProcessingOptions`

Nested inside `RtcOptions.audioProcessing`.

| Field | Type | Default | Description |
|---|---|---|---|
| `audioSessionMode` | `AVAudioSession.Mode` | `.voiceChat` | AVAudioSession mode. `.voiceChat` tunes the session for a voice call; on its own it does not turn on echo cancellation (see `voiceProcessing`) |
| `voiceProcessing` | `Bool` | `true` | Apple's voice processing on the SDK's audio engine: echo cancellation (the other side does not hear itself back from this device's speaker), automatic gain control of the microphone, and ducking of other apps' audio during the call. `false` keeps the audio without echo cancellation, as before this option existed. If the system cannot turn it on, the call goes ahead without it and an error is logged |
| `audioSessionCategoryOptions` | `AVAudioSession.CategoryOptions` | `[.allowBluetoothHFP]` | AVAudioSession category options (e.g. add `.defaultToSpeaker` to route audio to the loudspeaker) |
| `inputSampleRate` | `Double` | `48000` | Recording sample rate in Hz. 48 kHz matches WebRTC's Opus rate and avoids a resampling step |
| `outputSampleRate` | `Double` | `48000` | Playout sample rate in Hz |
| `inputChannels` | `Int` | `1` | Number of input (microphone) channels |
| `outputChannels` | `Int` | `1` | Number of output (speaker) channels |
| `useLowLatency` | `Bool` | `false` | Request a 5 ms I/O buffer from AVAudioSession. Reduces latency at the cost of higher CPU usage |
| `preferredIOBufferDuration` | `TimeInterval?` | `nil` | Explicit I/O buffer duration in seconds. Overrides `useLowLatency` when set; the OS rounds to the nearest supported value |

---

## Samples

Sample apps can be found in [Bandwidth-Samples](https://github.com/Bandwidth-Samples).

---

## Compatibility

This SDK follows [SemVer 2.0.0](https://semver.org/#semantic-versioning-200). Each release publishes three Git tags — `v{MAJOR}`, `v{MAJOR}.{MINOR}`, and `v{MAJOR}.{MINOR}.{PATCH}` — so you can pin at any granularity in your `Package.swift`:

```swift
// Exact version
.package(url: "https://github.com/Bandwidth/swift-brtc-sdk", exact: "1.0.0"),

// Latest patch in a minor series
.package(url: "https://github.com/Bandwidth/swift-brtc-sdk", from: "1.0.0"),
```

---

## Contributing

> **Every PR must bump the `VERSION` file.** CI will fail if you don't.

1. Make your changes.
2. Open `VERSION` at the repo root and increment the version (e.g. `1.0.1` → `1.0.2`). Use patch for bug fixes, minor for new features, major for breaking changes. Update `Sources/BandwidthRTC/SDKVersion.swift` to the same version (`SDKVersionTests` fails if they differ).
3. Open your PR — `build.yml` enforces that the new version is strictly greater than `main`.

### Running Unit Tests

#### In Xcode

1. Open the package:
   ```
   open Package.swift
   ```
2. Select the **BandwidthRTC** scheme.
3. Choose an iOS Simulator destination (e.g. **iPhone 17 Pro**).
4. Press **⌘U**.

#### From the command line

```bash
xcodebuild test \
  -scheme BandwidthRTC \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
```
