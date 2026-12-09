import AVFoundation

/// Audio processing and format configuration for a BRTC session.
///
/// Pass this inside `RtcOptions.audioProcessing` when calling `connect()`.
/// All fields are optional — defaults match the SDK's previous hard-coded behaviour.
public struct AudioProcessingOptions: Sendable {

    // MARK: - AVAudioSession mode / hardware processing

    /// AVAudioSession mode used when initializing the audio device. `.voiceChat` (default) tunes
    /// the session for a voice call. On its own it does not turn on echo cancellation: that is
    /// `voiceProcessing`.
    public var audioSessionMode: AVAudioSession.Mode

    /// Apple's voice processing on the SDK's audio engine (default `true`): echo cancellation, so
    /// the other side does not hear itself back when this device plays on the speaker; automatic
    /// gain control of the microphone; and ducking (lowering) of other apps' audio during the
    /// call. Set to `false` to keep the audio as it was before this option existed (no echo
    /// cancellation). If the system cannot turn it on, the call goes ahead without it and the
    /// SDK logs an error.
    public var voiceProcessing: Bool

    /// AVAudioSession category options (e.g. `.allowBluetoothHFP`, `.defaultToSpeaker`).
    public var audioSessionCategoryOptions: AVAudioSession.CategoryOptions

    // MARK: - Sample rate / channel count

    /// Input (recording) sample rate in Hz. Defaults to 48 000 (WebRTC Opus rate).
    /// WebRTC's internal resampler handles mismatches, but 48 kHz avoids a conversion step.
    public var inputSampleRate: Double

    /// Output (playout) sample rate in Hz. Defaults to 48 000.
    public var outputSampleRate: Double

    /// Number of input channels. Defaults to 1 (mono).
    public var inputChannels: Int

    /// Number of output channels. Defaults to 1 (mono).
    public var outputChannels: Int

    // MARK: - Buffer / latency

    /// Request low-latency I/O from AVAudioSession (sets preferred I/O buffer duration to 5 ms).
    /// Reduces latency at the cost of higher CPU usage. Defaults to `false`.
    public var useLowLatency: Bool

    /// Preferred I/O buffer duration in seconds. Overrides `useLowLatency` when non-nil.
    /// The OS rounds this to the nearest supported value.
    public var preferredIOBufferDuration: TimeInterval?

    // MARK: - CallKit

    /// When `true`, the SDK never calls `AVAudioSession.setActive` itself — the app is
    /// expected to own activation via CallKit and forward `CXProviderDelegate` callbacks
    /// to `BandwidthRTCClient.audioSessionDidActivate`/`audioSessionDidDeactivate`.
    /// Defaults to `false`, in which case the SDK activates the session as before.
    public var manualAudioSessionActivation: Bool

    // MARK: - Init

    public init(
        audioSessionMode: AVAudioSession.Mode = .voiceChat,
        audioSessionCategoryOptions: AVAudioSession.CategoryOptions = [.allowBluetoothHFP],
        inputSampleRate: Double = 48000,
        outputSampleRate: Double = 48000,
        inputChannels: Int = 1,
        outputChannels: Int = 1,
        useLowLatency: Bool = false,
        preferredIOBufferDuration: TimeInterval? = nil,
        manualAudioSessionActivation: Bool = false,
        voiceProcessing: Bool = true
    ) {
        self.audioSessionMode = audioSessionMode
        self.audioSessionCategoryOptions = audioSessionCategoryOptions
        self.inputSampleRate = inputSampleRate
        self.outputSampleRate = outputSampleRate
        self.inputChannels = inputChannels
        self.outputChannels = outputChannels
        self.useLowLatency = useLowLatency
        self.preferredIOBufferDuration = preferredIOBufferDuration
        self.manualAudioSessionActivation = manualAudioSessionActivation
        self.voiceProcessing = voiceProcessing
    }
}
