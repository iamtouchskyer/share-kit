import SwiftUI
import Testing
@testable import MobileCore
@testable import MobileVoice

@MainActor
private func canRenderVoiceView<V: View>(_ view: V,
                                         size: CGSize = CGSize(width: 390, height: 220)) -> Bool {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 1
    renderer.proposedSize = ProposedViewSize(size)
    return renderer.cgImage != nil
}

@Suite("Voice view rendering")
@MainActor
struct VoiceRenderingTests {
    private let strings = VoiceStrings(releaseToCancel: "Release to cancel",
                                       releaseToSendMoveUpToCancel: "Release to send")

    @Test func recordingOverlayCoversEveryVisibleState() {
        let levels: [[Double]] = [[], [0], [0.1, 0.4, 0.8, 1.0]]
        for phase in [VoiceInputPhase.preparing, .recording, .cancelPending, .finishing] {
            for partial in ["", "live words"] {
                for level in levels {
                    let view = VoiceRecordingOverlay(
                        phase: phase,
                        levels: level,
                        partialTranscript: partial,
                        strings: strings
                    )
                    #expect(canRenderVoiceView(view), "overlay failed: \(phase) \(partial) \(level)")
                }
            }
        }

    }

    @Test func waveformAndLiveTranscriptRenderSignalAndIdleShapes() {
        #expect(canRenderVoiceView(
            VoiceWaveformView(levels: [], barColor: .white, maxBarHeight: 40),
            size: CGSize(width: 220, height: 60)
        ))
        #expect(canRenderVoiceView(
            VoiceWaveformView(levels: [0.01, 0.2, 0.7, 1.3, -1],
                              barColor: .red, maxBarHeight: 40),
            size: CGSize(width: 220, height: 60)
        ))
        #expect(canRenderVoiceView(
            LiveTranscriptText(text: "latest words", color: .white),
            size: CGSize(width: 220, height: 40)
        ))
    }
}
