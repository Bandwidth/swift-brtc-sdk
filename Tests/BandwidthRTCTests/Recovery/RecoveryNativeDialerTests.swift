import XCTest
import AVFoundation
import WebRTC
@testable import BandwidthRTC

/// What a native dialer integration (CallKit) relies on across a recovery (catalogue row R-126):
/// the audio device belongs to the session, not to a connection, so a recovery keeps the same
/// `MixingAudioDevice` and makes no audio-session change. With manual activation the device follows
/// only what the app forwards, also during the recovery.
///
/// A real device in manual activation mode, under the mock peer connection manager.
final class RecoveryNativeDialerTests: XCTestCase {

    private static let manual = AudioProcessingOptions(manualAudioSessionActivation: true)
    private static let methodNotFound = BandwidthRTCError.rpcError(code: -32601, message: "method not found")

    /// The audio state an app (and the user) can observe.
    private struct AudioState: Equatable {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let deviceSessionActive: Bool
        let engineRunning: Bool
    }

    private func audioState(_ device: MixingAudioDevice) -> AudioState {
        let session = AVAudioSession.sharedInstance()
        return AudioState(
            category: session.category,
            mode: session.mode,
            deviceSessionActive: device.isSessionActive,
            engineRunning: device.engine.isRunning
        )
    }

    /// In a call, on a real manual-activation device the client holds.
    private func inACall(device given: MixingAudioDevice? = nil) async throws -> (RecoveryHarness, MixingAudioDevice) {
        let device = given ?? MixingAudioDevice(audioOptions: Self.manual)
        let h = RecoveryHarness(audioDevice: device)
        try await h.connect(options: RtcOptions(audioProcessing: Self.manual))
        h.startCall(streamId: "call-1", trackId: "track-1", mid: "0")
        XCTAssertTrue(h.sut.mixingDevice === device)
        return (h, device)
    }

    private func assertSameDeviceAndNoAudioChange(_ h: RecoveryHarness, _ device: MixingAudioDevice, before: AudioState, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(h.sut.mixingDevice === device, "the same device, never released and rebuilt", file: file, line: line)
        XCTAssertEqual(audioState(device), before, "no audio-session or engine change", file: file, line: line)
        XCTAssertEqual(h.events.errors, [], file: file, line: line)
    }

    /// A recovery that brings the call back (R-22).
    func test_R126_recoveryKeepsTheSameDeviceAndChangesNoAudioState() async throws {
        let (h, device) = try await inACall()
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        let before = audioState(device)

        h.loseConnection()
        await waitFor("call recovered") { h.state == .connected && h.events.recovered.count == 1 }

        assertSameDeviceAndNoAudioChange(h, device, before: before)
    }

    /// A recovery through the ordinary setup after method not found (R-43).
    func test_R126_recoveryThroughTheSetupAfterMethodNotFoundKeepsTheSameDevice() async throws {
        let (h, device) = try await inACall()
        h.sig.setMediaPreferencesResult = SetMediaPreferencesResult(
            endpointId: "mock-endpoint",
            deviceId: "mock-device",
            publishSdpOffer: SdpOffer(peerType: "publish", sdpOffer: "setup-publish-offer"),
            subscribeSdpOffer: SdpOffer(peerType: "subscribe", sdpOffer: "setup-subscribe-offer")
        )
        h.sig.recoverSessionScript = { _ in
            throw Self.methodNotFound
        }
        let before = audioState(device)

        h.loseConnection()
        await waitFor("session set up again") {
            h.state == .connected && h.sig.setMediaPreferencesCallCount == 2 && h.events.unavailable == ["call-1"]
        }

        assertSameDeviceAndNoAudioChange(h, device, before: before)
    }

    /// A recovery with no surviving stream (R-105).
    func test_R126_recoveryWithNoSurvivingStreamKeepsTheSameDevice() async throws {
        let (h, device) = try await inACall()
        let before = audioState(device)

        h.loseConnection()
        await waitFor("recovered, the call ended") { h.state == .connected && h.events.unavailable == ["call-1"] }

        assertSameDeviceAndNoAudioChange(h, device, before: before)
    }

    /// The app forwards CallKit's deactivation during the recovery: the device follows it, and the
    /// recovery does not undo it (the SDK never activates the session itself).
    func test_R126_deactivationForwardedDuringARecoveryHoldsAfterIt() async throws {
        let (h, device) = try await inACall(device: MixingAudioDevice(audioOptions: Self.manual, isSessionActive: true))
        h.sig.holdRecoverSession = true
        h.gatewayRestores([RestoredStream(streamId: "call-1", trackId: "track-1-recovered", mid: "0")])
        h.loseConnection()
        await waitFor("recoverSession sent") { h.sig.isRecoverSessionPending }

        h.sut.audioSessionDidDeactivate(AVAudioSession.sharedInstance())
        XCTAssertFalse(device.isSessionActive)
        let before = audioState(device)

        h.sig.releaseRecoverSession(with: .success(RecoveryHarness.recoveredResult()))
        await waitFor("call recovered") { h.state == .connected && h.events.recovered.count == 1 }

        assertSameDeviceAndNoAudioChange(h, device, before: before)
        XCTAssertFalse(device.isSessionActive, "still as the app left it")
        XCTAssertFalse(h.sut.isAudioSessionActive)
    }
}
