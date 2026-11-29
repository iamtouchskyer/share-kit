import Foundation
import SwiftUI
import Testing
@testable import MobileChat
@testable import MobileCore
@testable import MobileVoice

@MainActor
private final class RenderOnlyRecorder: VoiceCaptureService {
    var level: Double = 0
    var elapsed: TimeInterval = 0
    var isRecording: Bool = false
    var onFrame: ((Data) -> Void)?
    func start() async throws {}
    func stop() -> (audio: Data, format: String)? { nil }
    func cancel() {}
}

@MainActor
private final class DeniedRecorder: VoiceCaptureService {
    var level: Double = 0
    var elapsed: TimeInterval = 0
    var isRecording: Bool = false
    var onFrame: ((Data) -> Void)?
    func start() async throws { throw VoiceRecorderError.microphoneDenied }
    func stop() -> (audio: Data, format: String)? { nil }
    func cancel() {}
}

@MainActor
private final class SlowRecorder: VoiceCaptureService {
    var level: Double = 0
    var elapsed: TimeInterval = 0
    var isRecording: Bool = false
    var onFrame: ((Data) -> Void)?
    func start() async throws { try await Task.sleep(for: .milliseconds(150)) }
    func stop() -> (audio: Data, format: String)? { (Data([1]), "wav") }
    func cancel() {}
}

private struct RenderRow: Identifiable {
    let id: Int
}

private struct ComposerHarness: View {
    @State private var draft: String
    @FocusState private var focused: Bool
    let controller: VoiceInputController
    let isStreaming: Bool
    let canSend: Bool
    let isTranscribing: Bool

    init(draft: String, controller: VoiceInputController,
         isStreaming: Bool = false, canSend: Bool = false,
         isTranscribing: Bool = false) {
        _draft = State(initialValue: draft)
        self.controller = controller
        self.isStreaming = isStreaming
        self.canSend = canSend
        self.isTranscribing = isTranscribing
    }

    var body: some View {
        ChatComposer(
            draft: $draft,
            composerFocused: $focused,
            isStreaming: isStreaming,
            canSend: canSend,
            isTranscribing: isTranscribing,
            theme: .standard,
            strings: .english,
            onSubmit: { _ in },
            onStop: {},
            onTranscribe: { _, _ in .transcribed("") },
            onAcceptTranscript: { _ in .transcribed }
        )
        .environment(controller)
        .frame(width: 390, height: 220)
    }
}

@MainActor
private func canRender<V: View>(_ view: V, size: CGSize = CGSize(width: 390, height: 260)) -> Bool {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 1
    renderer.proposedSize = ProposedViewSize(size)
    return renderer.cgImage != nil
}

@Suite("Chat view rendering", .serialized)
@MainActor
struct ChatViewRenderingTests {
    @Test func bubbleStatesRender() {
        let messages: [ChatBubbleMessage] = [
            ChatBubbleMessage(id: "u", text: "User **literal**", isFromUser: true, state: .sent),
            ChatBubbleMessage(id: "a", text: "**Assistant** markdown", isFromUser: false, state: .saved),
            ChatBubbleMessage(id: "s", text: "", isFromUser: false, state: .streaming),
            ChatBubbleMessage(id: "stop", text: "partial", isFromUser: false,
                              state: .interrupted(reason: .stopped)),
            ChatBubbleMessage(id: "lost", text: "partial", isFromUser: true,
                              state: .interrupted(reason: .connectionLost)),
            ChatBubbleMessage(id: "failed", text: "partial", isFromUser: false,
                              state: .interrupted(reason: .sendFailed)),
            ChatBubbleMessage(id: "history", text: "old", isFromUser: false,
                              state: .historyIncomplete),
            ChatBubbleMessage(id: "image", text: "figure", isFromUser: false,
                              state: .saved,
                              images: [URL(string: "https://unit.test/figure.png")!]),
        ]

        for message in messages {
            let view = ChatBubble(message: message, theme: .standard, strings: .english)
            #expect(canRender(view), "bubble did not render: \(message.id)")
        }

        let accessible = ChatBubble(
            message: messages[1],
            theme: .standard,
            strings: .english,
            accessory: { Text("Tool").padding(2) }
        )
        #expect(canRender(accessible))
        #expect(canRender(ChatTypingDots(), size: CGSize(width: 80, height: 40)))
    }

    @Test func transcriptEmptyAndPopulatedStatesRender() {
        let empty = ChatTranscript(items: [RenderRow](), scrollToLatestLabel: "Latest") { item in
            Text("Row \(item.id)")
        }
        #expect(canRender(empty))

        let populated = ChatTranscript(items: (1...6).map(RenderRow.init(id:)),
                                       scrollToLatestLabel: "Latest",
                                       spacing: 4, horizontalPadding: 2, topPadding: 2) { item in
            Text("Row \(item.id)")
        }
        #expect(canRender(populated))
    }

    @Test func composerIdleTextStreamingAndTranscribingStatesRender() {
        let controller = VoiceInputController(recording: RenderOnlyRecorder())
        let states = [
            ComposerHarness(draft: "", controller: controller),
            ComposerHarness(draft: "A draft", controller: controller, canSend: true),
            ComposerHarness(draft: "Stop this", controller: controller, isStreaming: true, canSend: true),
            ComposerHarness(draft: "", controller: controller, isTranscribing: true),
        ]
        for state in states {
            #expect(canRender(state))
        }

        #expect(canRender(
            ChatMarkdownText(text: """
            # Heading
            Paragraph with **bold** and [link](https://unit.test)
            - bullet
            1. numbered
            > quote
            ```swift
            let value = 1
            ```
            """)
        ))
        #expect(canRender(ChatMarkdownText(text: "~~~\nline\n~~~")))
    }

    @Test func composerErrorStatesRender() async {
        let denied = VoiceInputController(recording: DeniedRecorder())
        denied.begin(at: .zero)
        for _ in 0..<100 where denied.error == nil {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(denied.error == .microphoneDenied)
        #expect(canRender(ComposerHarness(draft: "", controller: denied)))

        let short = VoiceInputController(recording: RenderOnlyRecorder())
        short.minDuration = 10
        short.feedbackDelay = .zero
        short.begin(at: .zero)
        short.end()
        for _ in 0..<100 where short.error == nil {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(short.error == .tooShort)
        #expect(canRender(ComposerHarness(draft: "", controller: short)))

        let slow = VoiceInputController(recording: SlowRecorder())
        slow.minDuration = 0
        slow.feedbackDelay = .zero
        slow.begin(at: .zero)
        slow.end()
        for _ in 0..<100 where slow.error == nil {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(slow.error == .captureNotReady)
        #expect(canRender(ComposerHarness(draft: "", controller: slow)))
    }

    @Test func composerRecordingStateRenders() async {
        let recorder = RenderOnlyRecorder()
        recorder.isRecording = true
        let controller = VoiceInputController(recording: recorder)
        controller.feedbackDelay = .zero
        controller.begin(at: .zero)
        for _ in 0..<100 where controller.phase != .recording {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(controller.phase == .recording)
        #expect(canRender(ComposerHarness(draft: "", controller: controller)))
        controller.cancel()
    }
}
