import Foundation
import Testing
@testable import MobileCore
@testable import MobileVoice

@Suite("Voice controller edge cases")
@MainActor
struct VoiceControllerEdgeTests {
    private func waitUntil(_ condition: @autoclosure () -> Bool,
                           timeout: TimeInterval = 2,
                           sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("condition never became true", sourceLocation: sourceLocation)
    }

    @Test func newestHandlerWinsForLiveFinalsAndUnregisterFallsBack() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var first: [String] = []
        var second: [String] = []
        var fallback: [String] = []
        controller.onFinalizedText = { fallback.append($0) }
        _ = controller.registerHandlers(onFinalized: nil,
                                        onFinalizedText: { first.append($0) })
        let secondToken = controller.registerHandlers(onFinalized: nil,
                                                      onFinalizedText: { second.append($0) })

        controller.setVoiceModeActive(true)
        await waitUntil(streaming.sessions.count == 1)
        controller.begin(at: .zero)
        await waitUntil(controller.usingLiveStream)
        streaming.sessions[0].eventsOnFinish = [.final("newest")]
        streaming.sessions[0].endAfterFinish = true
        controller.end()
        await waitUntil(controller.phase == .idle)
        #expect(first.isEmpty)
        #expect(second == ["newest"])
        #expect(fallback.isEmpty)

        controller.unregisterHandlers(secondToken)
        controller.begin(at: .zero)
        await waitUntil(controller.usingLiveStream)
        streaming.sessions.last?.eventsOnFinish = [.final("older")]
        streaming.sessions.last?.endAfterFinish = true
        controller.end()
        await waitUntil(controller.phase == .idle)
        #expect(first == ["older"])
    }

    @Test func appInactiveCancelsRecordingAndVoiceModePrewarmsAgain() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: .zero)
        await waitUntil(controller.phase == .recording)

        controller.setAppActive(false)
        #expect(controller.phase == .idle)
        await waitUntil(streaming.sessions.first?.cancelled == true)

        controller.setAppActive(true)
        await waitUntil(streaming.openCount == 2)
        controller.setVoiceModeActive(false)
        await waitUntil(streaming.sessions.last?.cancelled == true)
    }

    @Test func duplicateEmptyAndPreviewEventsAreHandled() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        var previews: [String] = []
        var finals: [String] = []
        _ = controller.registerHandlers(onFinalized: nil,
                                        onFinalizedText: { finals.append($0) },
                                        onPreviewText: { previews.append($0) })
        controller.minDuration = 0
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.sessions.count == 1)
        controller.begin(at: .zero)
        await waitUntil(controller.usingLiveStream)
        let session = streaming.sessions[0]
        session.emit(.partial("hel"))
        await waitUntil(controller.partialTranscript == "hel")
        session.eventsOnFinish = [.final(""), .final("one"), .final("one"), .final("two")]
        session.endAfterFinish = true
        controller.end()
        await waitUntil(controller.phase == .idle)
        #expect(previews == ["hel"])
        #expect(finals == ["one two"])
    }

    @Test func noAudioAndIdleCancelAreSafe() async {
        let recorder = FixtureRecording()
        recorder.stopResult = nil
        let controller = VoiceInputController(recording: recorder, meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.cancel()
        #expect(controller.phase == .idle)
        controller.begin(at: .zero)
        await waitUntil(controller.phase == .recording)
        controller.end()
        await waitUntil(controller.phase == .idle)
        #expect(controller.error == .tooShort)
    }
}
