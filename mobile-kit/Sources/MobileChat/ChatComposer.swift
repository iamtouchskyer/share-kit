import MobileVoice
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Platform-neutral menu decision, pinned by tests without UIKit.
enum ComposerMenuPolicy {
    static func allows(_ superAllows: Bool, suppress: Bool) -> Bool {
        suppress ? false : superAllows
    }
}

/// Press timing shared by the text field and the voice button.
///
/// Text waits for a hold before beginning. The voice button begins capture and
/// shows feedback on touch-down; release clears the panel even for a short tap.
enum ComposerHoldPolicy {
    static let threshold: Duration = .milliseconds(60)

    static func startDelay(for mode: ComposerMode) -> Duration {
        switch mode {
        case .text: return threshold
        case .voice: return .zero
        }
    }

    static func acceptanceDelay(for mode: ComposerMode) -> Duration {
        switch mode {
        case .text: return .zero
        case .voice: return .zero
        }
    }
}

enum ComposerFieldHold {
    case began(CGPoint)
    case moved(CGPoint)
    case ended
    case cancelled
}

/// Batch transcription is asynchronous and may finish after the user started
/// another turn. Only the newest generation may write into the draft.
struct TranscriptionGate: Equatable {
    private(set) var generation = 0

    mutating func begin() -> Int {
        generation += 1
        return generation
    }

    mutating func cancelAll() {
        generation += 1
    }

    func accepts(_ candidate: Int) -> Bool {
        candidate == generation
    }
}

/// What a transcription attempt ended as, trimmed to what the composer's
/// feedback needs. Hosts map their richer outcome type onto this (the payload
/// of a failure is a host concern, not a composer one).
public enum ChatComposerOutcome: Equatable, Sendable {
    case transcribed
    case empty
    case failed
    case cancelled
}

/// A batch transcription result. The host returns the transcript instead of
/// writing the draft itself: ChatComposer checks the request generation first
/// and is the single batch writer into the host binding.
public enum ChatComposerTranscriptionResult: Equatable, Sendable {
    case transcribed(String)
    case empty
    case failed
    case cancelled
}

/// Injected look for the shared composer. The reference app's palette, radius
/// and font arrive here; the composer itself never reads a host design system.
public struct ChatComposerTheme: Sendable {
    public var accent: Color
    public var background: Color
    public var secondaryBackground: Color

    /// Shape and typography overrides. Nil keeps the original look, so hosts
    /// that do not care (Lodestar, PiMath) see no change.
    public var cornerRadius: CGFloat?
    /// Font for the text field and the composer's own labels. A host with a
    /// house typeface passes it here so the input does not switch fonts.
    public var font: (@Sendable (CGFloat, Font.Weight) -> Font)?
    /// Diameter of the round trailing buttons (mic, send).
    public var circleSize: CGFloat?
    /// The outer container's fill. Nil means the composer draws no band of its
    /// own, which is what a host that wants it to float over its own surface
    /// needs. The input pill keeps `background` either way.
    public var containerBackground: Color?

    public init(
        accent: Color,
        background: Color,
        secondaryBackground: Color,
        cornerRadius: CGFloat? = nil,
        font: (@Sendable (CGFloat, Font.Weight) -> Font)? = nil,
        circleSize: CGFloat? = nil,
        containerBackground: Color? = nil,
        hidesContainerBackground: Bool = false
    ) {
        self.accent = accent
        self.background = background
        self.secondaryBackground = secondaryBackground
        self.cornerRadius = cornerRadius
        self.font = font
        self.circleSize = circleSize
        self.containerBackground = containerBackground
        self.hidesContainerBackground = hidesContainerBackground
    }

    public static let standard = ChatComposerTheme(
        accent: .accentColor,
        background: Color.primary.opacity(0.04),
        secondaryBackground: Color.primary.opacity(0.08)
    )

    /// House typeface when the host supplied one, otherwise the system default.
    func text(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        font?(size, weight) ?? .system(size: size, weight: weight)
    }

    var resolvedCornerRadius: CGFloat { cornerRadius ?? 24 }
    /// A host sets this to drop the outer band entirely.
    public var hidesContainerBackground: Bool = false
    var resolvedCircleSize: CGFloat { circleSize ?? 44 }
}

/// Injected copy. Every visible string the composer can show lives here.
public struct ChatComposerStrings: Sendable {
    public var placeholderIdle: String
    public var placeholder: String
    public var send: String
    public var stop: String
    public var holdToTalk: String
    public var more: String
    public var camera: String
    public var photos: String
    public var files: String
    public var voiceStart: String
    public var textInput: String
    public var voiceListening: String
    public var voiceEmpty: String
    public var voiceFailed: String
    public var voiceMicDenied: String
    public var voiceTooShort: String
    public var voiceNotReady: String

    public init(placeholderIdle: String, placeholder: String, send: String,
                stop: String, holdToTalk: String, more: String,
                camera: String, photos: String, files: String,
                voiceStart: String, textInput: String, voiceListening: String,
                voiceEmpty: String, voiceFailed: String, voiceMicDenied: String,
                voiceTooShort: String, voiceNotReady: String) {
        self.placeholderIdle = placeholderIdle
        self.placeholder = placeholder
        self.send = send
        self.stop = stop
        self.holdToTalk = holdToTalk
        self.more = more
        self.camera = camera
        self.photos = photos
        self.files = files
        self.voiceStart = voiceStart
        self.textInput = textInput
        self.voiceListening = voiceListening
        self.voiceEmpty = voiceEmpty
        self.voiceFailed = voiceFailed
        self.voiceMicDenied = voiceMicDenied
        self.voiceTooShort = voiceTooShort
        self.voiceNotReady = voiceNotReady
    }

    public static let english = ChatComposerStrings(
        placeholderIdle: "Message or hold to talk",
        placeholder: "Message",
        send: "Send",
        stop: "Stop",
        holdToTalk: "Hold to talk",
        more: "More",
        camera: "Camera",
        photos: "Photos",
        files: "Files",
        voiceStart: "Voice input",
        textInput: "Text input",
        voiceListening: "Transcribing",
        voiceEmpty: "Nothing was heard. Try again.",
        voiceFailed: "Transcription failed. Try again.",
        voiceMicDenied: "Microphone access is off. Allow it in Settings.",
        voiceTooShort: "Too short — nothing was recorded.",
        voiceNotReady: "The recorder did not start. Try again."
    )
}

/// The shared chat composer: one rounded row with camera | field (or
/// hold-to-talk) | mode toggle | send/plus, plus the failure banner, the
/// transcribing hint, and the attachment tray.
///
/// The voice engine is MobileVoice's VoiceInputController, read from the
/// environment like the reference did. The host supplies the draft binding,
/// turn state, and the four callbacks; the composer owns every interaction
/// detail: tap-to-type vs hold-to-record, the placeholder typing effect, the
/// sent-draft write-back guard, mode swapping, and the press clock.
public struct ChatComposer: View {
    @Binding private var draft: String
    private let isStreaming: Bool
    private let canSend: Bool
    private let isSendBlocked: Bool
    private let isTranscribing: Bool
    private let theme: ChatComposerTheme
    private let strings: ChatComposerStrings
    private let identifierPrefix: String
    private let onModeChange: (() -> Void)?
    private let onSubmit: (String) async -> Void
    private let onStop: () -> Void
    /// When a host supplies this, the plus button calls it instead of opening
    /// the built-in camera/photos/files panel, which those hosts do not wire.
    private let onAttach: (() -> Void)?
    private let onCamera: (() -> Void)?
    private let onPressDown: (() -> Void)?
    private let onTranscribe: (Data, String) async -> ChatComposerTranscriptionResult
    private let onAcceptTranscript: ((String) -> ChatComposerOutcome)?

    @Environment(VoiceInputController.self) private var voiceInput
    @Environment(\.scenePhase) private var scenePhase
    @FocusState.Binding private var composerFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var mode: ComposerMode = .text
    @State private var showPanel = false
    @State private var fieldPressStart: CGPoint?
    @State private var fieldPressTask: Task<Void, Never>?
    @State private var fieldPressIsRecording = false
    /// A short press is a tap-to-focus; long-press is press-to-talk.
    @State private var fieldPressedAt: Date?
    @State private var batchTranscription = BatchTranscriptionState()
    @State private var provisionalTranscript = ComposerProvisionalTranscript()
    @State private var voiceHandlerToken: VoiceInputController.HandlerToken?
    @State private var outcomeFeedback: String?
    @State private var typedPlaceholder = ""
    /// UIKit owns the live text while editing; the SwiftUI binding is written
    /// back after a debounce. Placeholder visibility must follow the text the
    /// user can actually see, not the delayed binding.
    @State private var hasVisibleText = false
    /// UIKit's current text, which is authoritative while the binding is
    /// waiting for the debounced write-back.
    @State private var liveDraft: String?
    /// Incremented only for a host-authored draft replacement or clear. A
    /// focused UITextView owns its text, so renders with the same revision must
    /// not overwrite it or cancel its debounce.
    @State private var draftExternalRevision = 0
    @State private var placeholderTask: Task<Void, Never>?
    @State private var pressTracked = false
    public init(
        draft: Binding<String>,
        composerFocused: FocusState<Bool>.Binding,
        isStreaming: Bool,
        canSend: Bool,
        isTranscribing: Bool,
        theme: ChatComposerTheme,
        strings: ChatComposerStrings,
        identifierPrefix: String = "chat",
        onModeChange: (() -> Void)? = nil,
        onSubmit: @escaping (String) async -> Void,
        onStop: @escaping () -> Void,
        onAttach: (() -> Void)? = nil,
        onCamera: (() -> Void)? = nil,
        isSendBlocked: Bool = false,
        onPressDown: (() -> Void)? = nil,
        onTranscribe: @escaping (Data, String) async -> ChatComposerTranscriptionResult,
        onAcceptTranscript: ((String) -> ChatComposerOutcome)? = nil
    ) {
        self._draft = draft
        self._composerFocused = composerFocused
        self.isStreaming = isStreaming
        self.canSend = canSend
        self.isTranscribing = isTranscribing
        self.theme = theme
        self.strings = strings
        self.identifierPrefix = identifierPrefix
        self.onModeChange = onModeChange
        self.onSubmit = onSubmit
        self.onStop = onStop
        self.onAttach = onAttach
        self.onCamera = onCamera
        self.isSendBlocked = isSendBlocked
        self.onPressDown = onPressDown
        self.onTranscribe = onTranscribe
        self.onAcceptTranscript = onAcceptTranscript
    }

    public var body: some View {
        VStack(spacing: 6) {
            if let failureText {
                failureBanner(failureText)
            }
            if showsTranscribingHint {
                transcribingHint
            }
            if showPanel, draftIsEmpty, onAttach == nil {
                attachmentPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            composerBar
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            // Opt-in only: a host that wants the composer to float over its own
            // surface leaves containerBackground nil and gets no band. Hosts
            // that never set it keep the original full-width fill.
            if theme.hidesContainerBackground {
                Color.clear
            } else {
                (theme.containerBackground ?? theme.background)
            }
        }
        .task {
            if let token = voiceHandlerToken {
                voiceInput.unregisterHandlers(token)
            }
            let token = voiceInput.registerHandlers(
                onFinalized: { audio, format in
                    let generation = withAnimation(nil) { batchTranscription.begin() }
                    Task {
                        let result = await onTranscribe(audio, format)
                        guard let result = batchTranscription.finish(
                            generation: generation,
                            with: result
                        ) else { return }
                        acceptTranscription(result)
                    }
                },
                onFinalizedText: { text in
                    if let onAcceptTranscript {
                        provisionalTranscript.cancel()
                        apply(onAcceptTranscript(text))
                    } else {
                        acceptTranscription(.transcribed(text))
                    }
                },
                onPreviewText: { text in
                    guard onAcceptTranscript == nil,
                          let inserted = provisionalTranscript.insertPreview(
                            text, into: effectiveDraft
                          ) else { return }
                    setDraft(inserted)
                },
                onTurnStarted: {
                    batchTranscription.cancelAll()
                    provisionalTranscript.beginTurn()
                })
            voiceHandlerToken = token
            // If the view task is cancelled without onDisappear (an extremely
            // rare SwiftUI edge), the defer removes the token anyway.
            defer { voiceInput.unregisterHandlers(token) }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onChange(of: voiceInput.phase) { _, phase in
            if phase == .preparing {
                outcomeFeedback = nil
            }
            // The final ASR round trip can take a beat. Return to the text
            // surface as soon as the user releases so the transcript lands in
            // the input they are already looking at, rather than appearing
            // only when mode switches after transcription completes.
            if phase == .finishing {
                if mode == .voice { setMode(.text) }
            }
        }
        .onChange(of: draft) { _, newDraft in
            let isExternal = ComposerDraftRevisionPolicy.isExternal(
                bindingText: newDraft,
                liveText: liveDraft
            )
            hasVisibleText = !newDraft.isEmpty
            if isExternal {
                provisionalTranscript.noteEdit(newDraft)
                liveDraft = newDraft
                draftExternalRevision += 1
            }
            if newDraft.isEmpty { restartPlaceholderTyping() } else { placeholderTask?.cancel() }
        }
        .onChange(of: composerFocused) { _, _ in restartPlaceholderTyping() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                provisionalTranscript.cancel()
                batchTranscription.cancelAll()
            }
            voiceInput.setAppActive(phase == .active)
        }
        .onAppear {
            restartPlaceholderTyping()
            voiceInput.setVoiceModeActive(true)
        }
        .onDisappear {
            batchTranscription.cancelAll()
            provisionalTranscript.cancel()
            if let token = voiceHandlerToken {
                voiceInput.unregisterHandlers(token)
                voiceHandlerToken = nil
            }
            voiceInput.cancel()
            voiceInput.setVoiceModeActive(false)
        }
    }

    private func apply(_ outcome: ChatComposerOutcome) {
        if ComposerModeDecision.mode(after: outcome, current: mode) != mode {
            setMode(.text)
        }
        switch outcome {
        case .transcribed: break
        case .empty: outcomeFeedback = strings.voiceEmpty
        case .failed: outcomeFeedback = strings.voiceFailed
        case .cancelled: break
        }
    }

    private func acceptTranscription(_ result: ChatComposerTranscriptionResult) {
        let application = provisionalTranscript.finish(result, currentDraft: effectiveDraft)
        if let text = application.draft { setDraft(text) }
        apply(application.outcome)
    }

    private func setDraft(_ text: String) {
        draftExternalRevision += 1
        liveDraft = text
        draft = text
    }

    private func setMode(_ newMode: ComposerMode, feedback: Bool = false) {
        if feedback { onModeChange?() }
        if newMode == .voice { composerFocused = false }
        withAnimation(.easeOut(duration: 0.15)) { mode = newMode }
        // A long hold on the text field also uses live recognition. Keep the
        // socket warm in both modes; only the composer disappearing releases it.
        voiceInput.setVoiceModeActive(true)
    }

    private func fieldPressChanged(_ value: DragGesture.Value) {
        // A focused field still owns press-to-talk: holding it must record,
        // while a short tap falls through to normal cursor placement.
        if fieldPressStart == nil {
            fieldPressStart = value.startLocation
            fieldPressedAt = Date()
            fieldPressIsRecording = false
            fieldPressTask = Task {
                try? await Task.sleep(for: ComposerHoldPolicy.startDelay(for: .text))
                guard !Task.isCancelled, mode == .text,
                      voiceInput.phase == .idle,
                      let start = fieldPressStart else { return }
                fieldPressIsRecording = true
                // Keep the text field mounted while the finger is down. Lodestar
                // and PiMath's shared contract enters the recording overlay
                // from a text-field hold; swapping to the voice button here
                // would remove the active gesture before release.
                onPressDown?()
                composerFocused = false
                dismissNativeEditMenu()
                voiceInput.prewarmStreaming()
                voiceInput.begin(at: start,
                                 startedAt: fieldPressedAt,
                                 acceptanceDelay: ComposerHoldPolicy.acceptanceDelay(for: .text))
            }
        } else if fieldPressIsRecording {
            voiceInput.move(to: value.location)
        }
    }

    private func dismissComposerKeyboard() {
        composerFocused = false
        #if canImport(UIKit)
        NotificationCenter.default.post(name: .composerShouldResign, object: nil)
        #endif
    }

    private func dismissNativeEditMenu() {
        #if canImport(UIKit)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
        #endif
    }

    private func fieldPressEnded() {
        fieldPressTask?.cancel()
        fieldPressTask = nil
        if fieldPressIsRecording {
            voiceInput.end()
        } else if let started = fieldPressedAt,
                  ComposerFocusPolicy.shouldFocus(
                    pressIsRecording: fieldPressIsRecording,
                    pressDuration: Date().timeIntervalSince(started)
                  ) {
            // The hidden gesture sits above the UIKit field, so a short press
            // must hand focus to the field itself.
            composerFocused = true
        }
        fieldPressedAt = nil
        fieldPressIsRecording = false
        fieldPressStart = nil
    }

    private func fieldHold(_ event: ComposerFieldHold) {
        switch event {
        case .began(let point):
            guard mode == .text, voiceInput.phase == .idle else { return }
            onPressDown?()
            composerFocused = false
            dismissNativeEditMenu()
            voiceInput.begin(at: point, startedAt: Date(),
                             acceptanceDelay: ComposerHoldPolicy.acceptanceDelay(for: .text))
        case .moved(let point):
            voiceInput.move(to: point)
        case .ended:
            voiceInput.end()
        case .cancelled:
            voiceInput.cancel()
        }
    }

    private var effectiveDraft: String {
        ComposerSubmitPolicy.effectiveText(binding: draft, liveText: liveDraft)
    }

    private var draftIsEmpty: Bool {
        effectiveDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var showsTranscribingHint: Bool {
        isTranscribing || batchTranscription.isTranscribing
    }

    private var failureText: String? {
        if let outcomeFeedback { return outcomeFeedback }
        switch voiceInput.error {
        case .microphoneDenied: return strings.voiceMicDenied
        case .tooShort: return strings.voiceTooShort
        case .captureNotReady: return strings.voiceNotReady
        case .startFailed: return strings.voiceFailed
        case nil: return nil
        }
    }

    private var composerBar: some View {
        HStack(alignment: .center, spacing: 2) {
            cameraButton
            inputSlot
            modeToggleButton
            actionButton
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .background(theme.background, in: RoundedRectangle(cornerRadius: theme.resolvedCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.12), radius: 9, y: 3)
        .shadow(color: .black.opacity(0.04), radius: 2, y: 1)
        .scaleEffect(isRecording && !reduceMotion ? 1.015 : 1)
        .brightness(isRecording ? 0.02 : 0)
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.72),
                   value: isRecording)
        .animation(.easeOut(duration: 0.15), value: composerFocused)
        .animation(.easeOut(duration: 0.15), value: mode)
    }

    private var inputSlot: some View {
        ZStack {
            if mode == .voice {
                holdToTalkButton
            } else {
                #if canImport(UIKit)
                field
                #else
                // The field owns its own gestures. A drag recognizer on the
                // container consumed the touch before UIKit saw it, so the
                // text view never became first responder and the user could
                // not type at all.
                field
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { value in
                                guard mode == .text else { return }
                                fieldPressChanged(value)
                            }
                            .onEnded { _ in fieldPressEnded() }
                    )
                    // A plain tap always means "type", whichever recognizer
                    // won the touch.
                    .simultaneousGesture(
                        TapGesture().onEnded { composerFocused = true }
                    )
                #endif
            }
        }
        // The field hosts the hidden press-to-talk gesture too; warming at
        // mount means the first long-press already has a live socket.
        .onAppear { voiceInput.prewarmStreaming() }
        .accessibilityAction(named: Text(voiceInput.phase == .idle ? strings.holdToTalk : strings.stop)) {
            if voiceInput.phase == .idle {
                voiceInput.prewarmStreaming()
                voiceInput.begin(at: .zero)
            } else {
                voiceInput.end()
            }
        }
    }

    private var field: some View {
        ZStack(alignment: .leading) {
            // Keep this overlay mounted and just fade it out. Removing it from
            // the stack when the first character arrives forced SwiftUI to
            // rebuild the sibling UIViewRepresentable, which dropped the
            // keyboard after one keystroke.
            if !isRecording, !typedPlaceholder.isEmpty,
               ComposerPlaceholderPolicy.shouldShow(hasVisibleText: hasVisibleText,
                                                     draftIsEmpty: draft.isEmpty) {
                Text(typedPlaceholder)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 22)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            ComposerTextField(text: $draft,
                              isFocused: $composerFocused,
                              suppressMenu: isRecording || voiceInput.showsRecordingOverlay || fieldPressStart != nil,
                              idlePlaceholder: strings.placeholderIdle,
                              focusedPlaceholder: strings.placeholder,
                              identifier: "\(identifierPrefix).composer",
                              onTextChange: { text in
                                  hasVisibleText = !text.isEmpty
                                  provisionalTranscript.noteEdit(text)
                                  liveDraft = text
                              },
                              externalRevision: draftExternalRevision,
                              onSubmit: { submitIfPossible() },
                              onVoiceHold: fieldHold)
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
                .fixedSize(horizontal: false, vertical: true)
                // While the press-to-talk overlay owns the screen the field
                // must not accept a second press.
                #if !canImport(UIKit)
                .disabled(isRecording)
                #endif
        }
    }

    private var holdToTalkButton: some View {
        Text(strings.holdToTalk)
            .font(theme.text(15, .regular))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        if !pressTracked {
                            pressTracked = true
                            onPressDown?()
                            let pressedAt = Date()
                            voiceInput.begin(
                                at: value.location,
                                startedAt: pressedAt,
                                acceptanceDelay: ComposerHoldPolicy.acceptanceDelay(for: .voice),
                                hapticDelay: .zero
                            )
                        } else {
                            voiceInput.move(to: value.location)
                        }
                    }
                    .onEnded { _ in
                        pressTracked = false
                        voiceInput.end()
                    }
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel(strings.holdToTalk)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("\(identifierPrefix).holdToTalk")
    }

    private var isRecording: Bool {
        voiceInput.phase == .recording || voiceInput.phase == .cancelPending
    }

    private var cameraButton: some View {
        Button { onCamera?() } label: {
            Image(systemName: "camera.fill")
                .font(.title3)
                .foregroundStyle(theme.accent)
                .frame(minWidth: theme.resolvedCircleSize, minHeight: theme.resolvedCircleSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(onCamera == nil ? 0.5 : 1)
        .disabled(onCamera == nil)
        .accessibilityLabel(strings.camera)
        .accessibilityIdentifier("\(identifierPrefix).camera")
    }

    private var modeToggleButton: some View {
        Button {
            voiceInput.cancel()
            setMode(mode == .voice ? .text : .voice, feedback: true)
        } label: {
            Image(systemName: mode == .voice ? "keyboard.fill" : "mic.fill")
                .font(.title3)
                .foregroundStyle(theme.accent)
                .frame(minWidth: theme.resolvedCircleSize, minHeight: theme.resolvedCircleSize)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(mode == .voice ? strings.textInput : strings.voiceStart)
        .accessibilityIdentifier("\(identifierPrefix).modeToggle")
    }

    @ViewBuilder
    private var actionButton: some View {
        if isStreaming {
            Button { onStop() } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.title2)
                    .frame(minWidth: theme.resolvedCircleSize, minHeight: theme.resolvedCircleSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(strings.stop)
            .accessibilityIdentifier("\(identifierPrefix).stop")
        } else if draftIsEmpty {
            Button {
                if let onAttach {
                    onAttach()
                } else {
                    withAnimation(.easeOut(duration: 0.2)) { showPanel.toggle() }
                }
            } label: {
                Image(systemName: onAttach == nil && showPanel ? "xmark.circle.fill" : "plus.circle.fill")
                    .font(.title2)
                    .frame(minWidth: theme.resolvedCircleSize, minHeight: theme.resolvedCircleSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(strings.more)
            .accessibilityIdentifier("\(identifierPrefix).more")
        } else {
            Button { submitIfPossible() } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
                    .frame(minWidth: theme.resolvedCircleSize, minHeight: theme.resolvedCircleSize)
                    .contentShape(Rectangle())
            }
            .disabled(!ComposerSubmitPolicy.canSubmit(text: effectiveDraft,
                                                       bindingText: draft,
                                                       liveText: liveDraft,
                                                       hostCanSend: canSend,
                                                       isStreaming: isStreaming,
                                                       isBlocked: isSendBlocked))
            .accessibilityLabel(strings.send)
            .accessibilityIdentifier("\(identifierPrefix).send")
        }
    }

    private var attachmentPanel: some View {
        HStack(spacing: 0) {
            panelItem(icon: "camera.fill", label: strings.camera,
                      identifier: "\(identifierPrefix).panel.camera", enabled: false)
            panelItem(icon: "photo.on.rectangle", label: strings.photos,
                      identifier: "\(identifierPrefix).panel.photos", enabled: false)
            panelItem(icon: "folder.fill", label: strings.files,
                      identifier: "\(identifierPrefix).panel.files", enabled: false)
        }
        .padding(.vertical, 10)
    }

    private func panelItem(icon: String, label: String,
                           identifier: String, enabled: Bool,
                           action: (() -> Void)? = nil) -> some View {
        Button {
            if enabled, let action { action() }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.title3)
                    .frame(width: 48, height: 48)
                    .background(theme.secondaryBackground, in: RoundedRectangle(cornerRadius: 12))
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private func failureBanner(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
            Text(text)
                .font(.footnote)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }

    private var transcribingHint: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.small)
            Text(strings.voiceListening)
                .font(.footnote)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }

    private var placeholderText: String {
        composerFocused ? strings.placeholder : strings.placeholderIdle
    }

    private func restartPlaceholderTyping() {
        placeholderTask?.cancel()
        typedPlaceholder = ""
        let full = placeholderText
        guard !reduceMotion else {
            typedPlaceholder = full
            return
        }
        placeholderTask = Task { @MainActor in
            var revealed = ""
            for character in full {
                try? await Task.sleep(for: .milliseconds(55))
                guard !Task.isCancelled else { return }
                revealed.append(character)
                typedPlaceholder = revealed
            }
        }
    }

    private func submitIfPossible() {
        let text = effectiveDraft
        guard ComposerSubmitPolicy.canSubmit(text: text,
                                             bindingText: draft,
                                             liveText: liveDraft,
                                             hostCanSend: canSend,
                                             isStreaming: isStreaming,
                                             isBlocked: isSendBlocked) else { return }
        // Return can arrive before the binding's 200 ms debounce. Capture the
        // visible text now so the async host callback cannot observe a newer
        // edit or an empty shared binding.
        guard let submitted = ComposerSubmitPolicy.submittedText(
            bindingText: draft,
            liveText: liveDraft
        ) else { return }
        provisionalTranscript.cancel()
        batchTranscription.cancelAll()
        // Keep the binding in sync so a host clear after this callback is a
        // real external change. The composer itself does not clear; the host
        // receives the captured snapshot first.
        if draft != submitted { draft = submitted }
        dismissComposerKeyboard()
        Task { await onSubmit(submitted) }
    }
}

#if canImport(UIKit)
/// A text view that never offers the system edit menu: the composer's
/// long-press is press-to-talk, so paste/select menus must not float over the
/// custom voice overlay. `canPerformAction` drives every menu entry UIKit
/// offers, so refusing them all removes the popover at its source.
extension Notification.Name {
    /// Ask any focused composer field to give up the keyboard.
    /// The SwiftUI FocusState binding has proven unreliable for dismissal when
    /// the view takes focus from a direct touch, so the host posts this instead
    /// and the UIKit view resigns itself.
    public static let composerShouldResign = Notification.Name("MobileChat.composerShouldResign")
}

final class MenuFreeTextView: UITextView {
    /// Registered once, weakly capturing the view. NotificationCenter holds the
    /// token, the closure holds the view weakly, so there is no cycle and no
    /// deinit work needed (Swift 6 forbids touching this from a nonisolated
    /// deinit).
    func observeResignRequests() {
        NotificationCenter.default.addObserver(
            forName: .composerShouldResign, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isFirstResponder else { return }
            self.resignFirstResponder()
        }
    }

    private var lastWidth: CGFloat = 0
    var onVoiceHold: ((ComposerFieldHold) -> Void)?

    func installVoiceHold() {
        let recognizer = VoiceFieldHoldRecognizer(target: nil, action: nil)
        recognizer.onHold = { [weak self] event in self?.onVoiceHold?(event) }
        addGestureRecognizer(recognizer)
    }

    /// True only while the voice overlay owns the screen. Outside that window
    /// the field must keep normal paste/copy/select behavior.
    var suppressesNativeMenu = false
    /// UIKit's selection long-press competes with press-to-talk. A hold belongs
    /// to voice whether the field has keyboard focus or not.
    #if DEBUG
    override func resignFirstResponder() -> Bool {
        let was = isFirstResponder
        let ok = super.resignFirstResponder()
        if was {
            NSLog("RESIGN firstResponder was=%d ok=%d\n%@", was ? 1 : 0, ok ? 1 : 0,
                  Thread.callStackSymbols.prefix(10).joined(separator: "\n"))
        }
        return ok
    }
    #endif

    var allowsSelectionGestures = true {
        didSet {
            guard allowsSelectionGestures != oldValue else { return }
            for recognizer in gestureRecognizers ?? [] {
                if recognizer is UILongPressGestureRecognizer {
                    recognizer.isEnabled = allowsSelectionGestures
                }
            }
        }
    }
    /// Called when the field is touched directly. The SwiftUI press-to-talk
    /// gesture wraps the field and, on some layouts, consumes the tap before
    /// UIKit sees it; this is the field's own path to the keyboard.
    var onDirectTap: (() -> Void)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        ComposerMenuPolicy.allows(super.canPerformAction(action, withSender: sender),
                                  suppress: suppressesNativeMenu)
    }

    /// UIViewRepresentable otherwise accepts the whole proposed height and
    /// the composer grows into a full-screen panel. Report one to five text
    /// lines instead, the same bound the SwiftUI field had.
    override var intrinsicContentSize: CGSize {
        let width = bounds.width > 0 ? bounds.width : 320
        let fitting = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let line = font?.lineHeight ?? 20
        return CGSize(width: UIView.noIntrinsicMetric,
                      height: min(max(fitting.height, line),
                                  ComposerFieldMetrics.maxVisibleHeight(lineHeight: line)))
    }

    /// A tap that reaches UIKit claims focus directly. Without this the only
    /// focus path was the SwiftUI gesture call above, and when that gesture
    /// consumed the touch the field stayed unfocused and the keyboard never
    /// appeared - a user could not type a prompt at all.
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        onDirectTap?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }
}

private final class VoiceFieldHoldRecognizer: UIGestureRecognizer {
    var onHold: ((ComposerFieldHold) -> Void)?
    private var startPoint: CGPoint?
    private var holdTask: Task<Void, Never>?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let point = touches.first?.location(in: nil), touches.count == 1 else {
            state = .failed
            return
        }
        startPoint = point
        holdTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard let self, !Task.isCancelled, self.state == .possible,
                  let point = self.startPoint else { return }
            self.state = .began
            self.onHold?(.began(point))
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let point = touches.first?.location(in: nil), let startPoint else { return }
        if state == .possible, hypot(point.x - startPoint.x, point.y - startPoint.y) > 20 {
            holdTask?.cancel()
            state = .failed
        } else if state == .began || state == .changed {
            state = .changed
            onHold?(.moved(point))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        holdTask?.cancel()
        if state == .began || state == .changed {
            state = .ended
            onHold?(.ended)
        } else {
            state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        holdTask?.cancel()
        if state == .began || state == .changed {
            state = .cancelled
            onHold?(.cancelled)
        } else {
            state = .failed
        }
    }

    override func reset() {
        holdTask?.cancel()
        holdTask = nil
        startPoint = nil
        super.reset()
    }
}

/// Multiline composer field backed by `MenuFreeTextView`; grows to five lines.
private struct ComposerTextField: UIViewRepresentable {
    @Binding var text: String
    @FocusState.Binding var isFocused: Bool
    let suppressMenu: Bool
    let idlePlaceholder: String
    let focusedPlaceholder: String
    let identifier: String
    let onTextChange: (String) -> Void
    let externalRevision: Int
    let onSubmit: () -> Void
    let onVoiceHold: (ComposerFieldHold) -> Void

    func makeUIView(context: Context) -> MenuFreeTextView {
        let view = MenuFreeTextView()
        view.delegate = context.coordinator
        context.coordinator.lastExternalRevision = externalRevision
        view.isScrollEnabled = false
        view.isEditable = true
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.font = UIFont.preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityIdentifier = identifier
        view.accessibilityLabel = text.isEmpty ? idlePlaceholder : nil
        view.suppressesNativeMenu = suppressMenu
        view.allowsSelectionGestures = false
        view.text = text
        view.observeResignRequests()
        view.onDirectTap = { [weak view, weak coordinator = context.coordinator] in
            guard let view else { return }
            if !view.isFirstResponder { view.becomeFirstResponder() }
            // becomeFirstResponder from a direct touch does not invoke the
            // delegate, so sync the host binding with UIKit focus here.
            coordinator?.noteFocusBegan(view)
        }
        view.onVoiceHold = { [weak coordinator = context.coordinator] event in
            coordinator?.parent.onVoiceHold(event)
        }
        view.installVoiceHold()
        return view
    }

    func updateUIView(_ view: MenuFreeTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        defer {
            let label: String? = view.text.isEmpty
                ? (view.isFirstResponder ? focusedPlaceholder : idlePlaceholder) : nil
            if view.accessibilityLabel != label { view.accessibilityLabel = label }
        }
        let wasFocused = coordinator.lastFocused
        coordinator.lastFocused = isFocused
        if view.isFirstResponder, !isFocused, wasFocused == true {
            view.resignFirstResponder()
        }
        // While the field still owns the keyboard, avoid changing its layout.
        // Even assigning textContainerInset / invalidating intrinsic size
        // is enough to make UIKit drop the next keystroke - a burst produced
        // exactly one character whether it came from typeText or from tapping
        // on-screen keys.
        if view.isFirstResponder {
            view.suppressesNativeMenu = suppressMenu
            if ComposerExternalDraftPolicy.shouldPushExternalText(
                isFirstResponder: true,
                coordinatorRevision: coordinator.lastExternalRevision,
                externalRevision: externalRevision,
                text: text
            ) {
                if ComposerExternalDraftPolicy.cancelsPendingWrite(
                    isFirstResponder: true,
                    coordinatorRevision: coordinator.lastExternalRevision,
                    externalRevision: externalRevision
                ) {
                    coordinator.cancelPendingWrite()
                }
                view.text = text
                coordinator.lastExternalRevision = externalRevision
                view.invalidateIntrinsicContentSize()
            }
            return
        }
        coordinator.lastExternalRevision = externalRevision
        view.suppressesNativeMenu = suppressMenu
        // Only push text into the view when it really differs AND the view is
        // not the active editor. A keystroke updates `text`, SwiftUI re-renders
        // with that value, and blindly assigning view.text on every pass can
        // clobber the caret and the next character - which showed up as only
        // the first letter of a typed prompt surviving.
        if !view.isFirstResponder, view.text != text {
            view.text = text
            view.invalidateIntrinsicContentSize()
        }
        // Do not touch sizing while the user is editing. Recomputing the
        // intrinsic size and toggling isScrollEnabled on every keystroke
        // re-enters UIKit's text machinery mid-edit, which dropped every
        // character after the first.
        if !view.isFirstResponder {
            let width = view.bounds.width > 0 ? view.bounds.width : 320
            let fitting = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
            let lineHeight = view.font?.lineHeight ?? 20
            view.isScrollEnabled = ComposerFieldMetrics.shouldScroll(
                fittingHeight: fitting.height, lineHeight: lineHeight)
        }
        // Focus only on a real false -> true transition of the binding. Acting
        // on the mere value re-focused the field every time a sibling prop
        // changed (canSend flips when the draft becomes non-empty), which
        // pulled the keyboard back up right after the user dismissed it.
        let requestedFocus = isFocused && wasFocused != true
        if requestedFocus, !view.isFirstResponder {
            // A focus request can arrive before the view is in a window (SwiftUI
            // builds it in two passes). Retry once on the next runloop so the
            // keyboard actually opens instead of silently doing nothing.
            view.becomeFirstResponder()
            if !view.isFirstResponder {
                DispatchQueue.main.async { [weak view] in
                    guard let view, view.window != nil, !view.isFirstResponder else { return }
                    view.becomeFirstResponder()
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerTextField
        var lastFocused: Bool?
        var lastExternalRevision = 0

        init(_ parent: ComposerTextField) { self.parent = parent }

        private var pendingWrite: DispatchWorkItem?

        func cancelPendingWrite() {
            pendingWrite?.cancel()
            pendingWrite = nil
        }

        func textViewDidChange(_ textView: UITextView) {
            // Placeholder is visual guidance, not an accessibility label once
            // the field has content. Leaving it set made VoiceOver and XCUITest
            // announce a "second line" that sighted users no longer saw.
            textView.accessibilityLabel = textView.text.isEmpty
                ? (textView.isFirstResponder ? parent.focusedPlaceholder : parent.idlePlaceholder) : nil
            parent.onTextChange(textView.text)
            // Writing the SwiftUI binding inside this callback re-renders the
            // representable mid-edit; UIKit then delivered exactly one character
            // and stopped ('hello' left 'h'). Flushing shortly after typing
            // pauses keeps the binding current without racing each keystroke.
            pendingWrite?.cancel()
            let revision = parent.externalRevision
            let work = DispatchWorkItem { [weak self, weak textView] in
                guard let self, let textView,
                      self.parent.externalRevision == revision else { return }
                self.parent.text = textView.text
            }
            pendingWrite = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
        }

        func textView(_ textView: UITextView,
                      shouldChangeTextIn range: NSRange,
                      replacementText text: String) -> Bool {
            if text == "\n" {
                parent.onSubmit()
                return false
            }
            return true
        }

        /// Sync UIKit focus back to the host before its next render.
        func noteFocusBegan(_ textView: UITextView) {
            textView.accessibilityLabel = textView.text.isEmpty ? parent.focusedPlaceholder : nil
            if !parent.isFocused { parent.isFocused = true }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            noteFocusBegan(textView)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            textView.accessibilityLabel = textView.text.isEmpty ? parent.idlePlaceholder : nil
            parent.isFocused = false
        }
    }
}
#else
/// macOS keeps SwiftUI's field: the menu-free subclass is UIKit-only.
private struct ComposerTextField: View {
    @Binding var text: String
    @FocusState.Binding var isFocused: Bool
    let suppressMenu: Bool
    let idlePlaceholder: String
    let focusedPlaceholder: String
    let identifier: String
    let onTextChange: (String) -> Void
    let externalRevision: Int
    let onSubmit: () -> Void
    let onVoiceHold: (ComposerFieldHold) -> Void

    var body: some View {
        TextField("", text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .lineLimit(1...5)
            .focused($isFocused)
            .onSubmit { onSubmit() }
            .accessibilityLabel(isFocused ? focusedPlaceholder : idlePlaceholder)
            .accessibilityIdentifier(identifier)
    }
}
#endif
