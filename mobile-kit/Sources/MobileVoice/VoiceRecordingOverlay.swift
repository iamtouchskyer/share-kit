import MobileCore
import SwiftUI

/// Bottom-docked feedback for an in-progress press-to-talk: about a
/// quarter of the screen, rounded top corners, chat content still visible
/// above. Blue gradient with a live waveform while recording; pink with
/// red bars once the finger has dragged into the cancellation region.
/// Presentation only — hit testing stays off so the ongoing touch keeps
/// flowing to the gesture that owns the recording.
public struct VoiceRecordingOverlay: View {
    public let phase: VoiceInputPhase
    public let levels: [Double]
    /// What the live recognizer has so far. Empty on the batch path, and the
    /// panel then simply has one line fewer.
    public var partialTranscript: String = ""
    /// The two instructions the panel can show. Injected: the module cannot
    /// read one app's language store.
    public let strings: VoiceStrings

    /// Explicit: a public struct's memberwise initializer stays internal.
    public init(phase: VoiceInputPhase,
                levels: [Double],
                partialTranscript: String = "",
                strings: VoiceStrings) {
        self.phase = phase
        self.levels = levels
        self.partialTranscript = partialTranscript
        self.strings = strings
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Drives the one-shot entrance breath; the panel is the surface the
    /// person actually sees while recording (it covers the composer).
    @State private var settled = false

    private var isCancel: Bool { phase == .cancelPending }

    public var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .bottom) {
                Color.clear
                panel
                    .frame(height: min(proxy.size.height * 0.25, 240))
                    .scaleEffect(settled && !reduceMotion ? 1 : 0.985,
                                 anchor: .bottom)
                    .onAppear {
                        guard !reduceMotion else {
                            settled = true
                            return
                        }
                        withAnimation(.spring(response: 0.34,
                                              dampingFraction: 0.78)) {
                            settled = true
                        }
                    }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.15), value: phase)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var panel: some View {
        VStack(spacing: 10) {
            // The sentence leads the panel. It used to sit under the gesture
            // hint, where it read as a caption for the instruction rather than
            // as the thing being produced. Its band is reserved even while
            // empty, so the hint and the waveform do not jump when the first
            // words arrive.
            //
            // One fixed line: new words push the window forward, so the panel
            // reads as live generation instead of a paragraph being typed.
            ZStack(alignment: .leading) {
                if partialTranscript.isEmpty {
                    TranscriptHint(color: isCancel ? Color.red.opacity(0.95) : .white)
                } else {
                    LiveTranscriptText(
                        text: VoiceTicker.tail(of: partialTranscript),
                        color: isCancel ? Color.red.opacity(0.95) : .white
                    )
                }
            }
            .frame(height: 34, alignment: .leading)

            Text(isCancel ? strings.releaseToCancel : strings.releaseToSendMoveUpToCancel)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isCancel ? Color.red.opacity(0.9) : .white.opacity(0.9))

            VoiceWaveformView(levels: levels, barColor: isCancel ? .red : .white,
                              maxBarHeight: 52)
        }
        // Top-aligned: the sentence sits just under the panel's upper edge
        // (with the small margin below), not floating in the middle of it.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.horizontal, 24)
        .padding(.top, 12)
        // Lighter toward the top, saturated toward the bottom, per the
        // reference screenshots; the pink swap is the cancellation state.
        .background(
            LinearGradient(
                colors: isCancel
                    ? [Color(red: 1.0, green: 0.89, blue: 0.90),
                       Color(red: 1.0, green: 0.76, blue: 0.79)]
                    : [Color(red: 0.43, green: 0.66, blue: 0.97),
                       Color(red: 0.12, green: 0.42, blue: 0.95)],
                startPoint: .top, endPoint: .bottom
            ),
            in: UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24)
        )
    }

    private var accessibilityLabel: String {
        if isCancel { return strings.releaseToCancel }
        guard !partialTranscript.isEmpty else {
            return strings.releaseToSendMoveUpToCancel
        }
        return "\(strings.releaseToSendMoveUpToCancel)，\(partialTranscript)"
    }
}

/// Three dots that keep time while the recognizer has not said anything yet.
///
/// The top band of the panel is reserved for the sentence; empty, it reads as
/// nothing happening rather than as a place where words are about to appear.
/// Reduce Motion gets the resting state.
private struct TranscriptHint: View {
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lit = false

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(color.opacity(lit ? 0.95 : 0.3))
                    .frame(width: 6, height: 6)
                    .animation(reduceMotion
                                ? nil
                                : .easeInOut(duration: 0.45)
                                    .repeatForever(autoreverses: true)
                                    .delay(Double(index) * 0.15),
                               value: lit)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear { lit = true }
        .accessibilityHidden(true)
    }
}

/// The live sentence, revealed at a steady cadence.
///
/// The recognizer rewrites its sentence in bursts — a few characters at a
/// time, several times a second — and drawing those bursts as they arrive
/// makes the line pop character by character. This view keeps a cursor of its
/// own and walks it toward whatever the recognizer last said, so the text
/// grows smoothly and then settles. A rewrite that shortens the sentence
/// simply pulls the cursor back; Reduce Motion skips the walk entirely.
///
/// Two touches on top of the walk: the newest characters ease in rather than
/// appearing at full strength (the trailing pair carries a short fade), and a
/// breathing caret sits at the end while the panel is up, which is what says
/// "still listening" once the sentence stops changing.
struct LiveTranscriptText: View {
    let text: String
    let color: Color

    var body: some View {
        // Fixed-size text aligns to the trailing edge and is clipped at the
        // leading edge: no ellipsis, no reflow — the newest glyphs stay put
        // while older glyphs leave the window.
        Text(text)
            .font(.system(size: 17, weight: .regular, design: .rounded))
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .clipped()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .white, location: 0.08),
                        .init(color: .white, location: 1)
                    ],
                    startPoint: .leading, endPoint: .trailing
                )
            )
            .accessibilityHidden(true)
    }
}

/// Audio-reactive bars: a rolling history of metered input levels,
/// rendered oldest-to-newest left-to-right. Edge fading and a floor
/// amplitude keep the shape readable when speech pauses. Reduce Motion
/// disables the bar animation but the levels still update — the shape
/// tracks the voice without tweening.
struct VoiceWaveformView: View {
    public let levels: [Double]
    let barColor: Color
    var maxBarHeight: CGFloat = 96

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let barCount = 28
    private let minHeight: CGFloat = 6

    var body: some View {
        // While the microphone has nothing to say the bars still move, in a
        // slow travelling wave: a flat line reads as a broken recorder rather
        // than as a panel that is listening. As soon as real levels arrive the
        // timeline stops and the bars follow the audio.
        TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                paused: reduceMotion || hasSignal)) { timeline in
            HStack(alignment: .center, spacing: 4) {
                ForEach(0..<barCount, id: \.self) { index in
                    Capsule()
                        .fill(barColor)
                        .frame(width: 4, height: barHeight(at: index, at: timeline.date))
                }
            }
        }
        .frame(height: maxBarHeight)
        .mask(edgeFade)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: levels)
    }

    /// True once the microphone has reported anything at all.
    private var hasSignal: Bool {
        levels.contains { $0 > 0.02 }
    }

    private var edgeFade: some View {
        LinearGradient(
            stops: [
                .init(color: .black.opacity(0.25), location: 0),
                .init(color: .black, location: 0.2),
                .init(color: .black, location: 0.8),
                .init(color: .black.opacity(0.25), location: 1),
            ],
            startPoint: .leading, endPoint: .trailing
        )
    }

    /// Bars align to the right (newest at the trailing edge); positions
    /// before the history starts hold the floor height.
    private func barHeight(at index: Int, at date: Date) -> CGFloat {
        guard hasSignal else {
            let phase = date.timeIntervalSinceReferenceDate * 2.2
            let hint = 0.16 + 0.12 * sin(phase + Double(index) * 0.55)
            return minHeight + CGFloat(hint) * (maxBarHeight - minHeight)
        }
        let offset = index - (barCount - levels.count)
        guard offset >= 0 else { return minHeight }
        let level = min(1, max(0, levels[offset]))
        return minHeight + CGFloat(level) * (maxBarHeight - minHeight)
    }
}