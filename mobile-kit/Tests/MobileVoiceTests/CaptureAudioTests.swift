import Foundation
import Testing
@testable import MobileVoice

/// The capture rule the batch route depends on, without an audio device.
///
/// This exists because the bug was an ordering one: VoiceRecorder.stop() read
/// the captured buffer *after* teardown() cleared it, so every press that used
/// the batch route - and every live failure that fell back to the kept WAV -
/// came back as "too short" and no audio ever reached the transcriber. The
/// controller's own tests could not see it: they inject a fake recorder. The
/// recorder is iOS-only, so the rule lives in CaptureAudio where the host Mac
/// can test it.
@Suite("CaptureAudio")
struct CaptureAudioTests {
    @Test func silenceIsNotAnUtterance() {
        #expect(CaptureAudio.wavPayload(from: Data()) == nil)
        // Exactly a header's worth of frames: still nothing to transcribe.
        #expect(CaptureAudio.wavPayload(from: Data(count: 320)) == nil)
    }

    @Test func capturedFramesSurviveAsWav() {
        let frames = Data(repeating: 0x11, count: 640)
        let payload = CaptureAudio.wavPayload(from: frames)
        #expect(payload != nil)
        // A 44 byte RIFF header plus the frames themselves.
        #expect((payload?.count ?? 0) == frames.count + 44)
        #expect(payload?.prefix(4) == Data("RIFF".utf8))
    }
}