import Foundation
import os
import Observation
import MobileCore

/// The observable states of one press-to-talk interaction. The spec's
/// finishing/sending steps collapse into 'finishing': handing the capture to
/// the recognizer is a short await from the controller's point of view, and
/// the resulting text reports through the composer afterwards.
public enum VoiceInputPhase: Equatable {
    case idle
    case preparing
    case recording
    case cancelPending
    case finishing
}

/// Why the interaction ended without a transcript.
public enum VoiceInputError: Equatable {
    case microphoneDenied
    case startFailed
    case tooShort
    /// The finger was down long enough, but the recorder was still arming when
    /// it lifted, so there was nothing to transcribe. Distinct from
    /// `tooShort`: telling someone who held the button for two seconds that
    /// their press was too short is a lie about what went wrong.
    case captureNotReady
}

/// The press-to-talk state machine: one continuous touch drives
/// idle -> preparing -> recording <-> cancelPending -> finishing. The gesture
/// owns the finger wherever it moves; the overlay is a passive rendering of
/// this state.
///
/// Two ways to transcribe, one gesture:
///
/// * **Live** — a session opened *before* the press (the handshake costs about
///   a second, and paying it on press would delay the first words). Frames go
///   out as they are captured, partial sentences surface in
///   'partialTranscript', and release asks for the final sentence (measured
///   0.43-0.61 s after the audio ends).
/// * **Batch fallback** — when no session is open, or when the live one dies
///   without a final, the capture kept by the recorder goes to
///   'onFinalized' and the composer transcribes it the old way. A bad socket
///   costs one slow transcript, never the feature.
///
/// Release in the cancellation region discards everything: the recorder is
/// dropped and the live session is closed without asking for a final.
@MainActor
enum VoiceLog {
    static let logger = Logger(subsystem: "MobileVoice", category: "voice")

    /// print() rides stdout, which devicectl --console captures; Logger rides
    /// the unified log. Emit both so a device test is visible either way.
    static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
        print("VOICE_LOG " + message)
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        print("VOICE_LOG " + message)
    }
}

/// One value both transports and the controller watchdog use.
enum LiveRecognitionTiming {
    static let finishSendTimeout: Duration = .seconds(2)
}

private enum FrameMessage {
    case audio(Data)
    case drain
}

@MainActor
private final class StreamingOperationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var settled = false

    func install(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    @discardableResult
    func succeed() -> Bool {
        guard !settled, let continuation else { return false }
        settled = true
        self.continuation = nil
        continuation.resume()
        return true
    }

    @discardableResult
    func timeout() -> Bool {
        succeed()
    }
}

@MainActor
private final class StreamingOpenOperation {
    private let streaming: any LiveRecognitionService
    private var task: Task<Void, Never>?
    private var result: Result<any LiveRecognitionSession, Error>?
    private var finished = false

    init(streaming: any LiveRecognitionService) {
        self.streaming = streaming
    }

    func start() {
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let opened = try await streaming.openSession()
                if self.result == nil && !self.finished {
                    self.result = .success(opened)
                } else {
                    await opened.cancel()
                }
            } catch {
                if self.result == nil && !self.finished {
                    self.result = .failure(error)
                }
            }
            self.finished = true
        }
    }

    func wait(timeout: Duration) async throws -> any LiveRecognitionSession {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !finished && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard let result else {
            finished = true
            task?.cancel()
            throw ClientFailure.unavailable
        }
        return try result.get()
    }

    func cancel() {
        finished = true
        task?.cancel()
        task = nil
        if case .success(let session)? = result {
            Task { @MainActor in await session.cancel() }
        }
        result = nil
    }
}

/// A host can expose a credential provider that notices a token or account
/// change before a prewarmed socket is reused.
@MainActor
public protocol LiveRecognitionCredentialRefreshing: AnyObject {
    /// Returns true when the credential changed and the existing session is
    /// no longer valid for the next interaction.
    func refreshCredential() async -> Bool
}

@MainActor
@Observable
public final class VoiceInputController {
    public private(set) var phase: VoiceInputPhase = .idle {
        didSet {
            // Every path back to idle - release, cancel, a denied microphone,
            // a recorder that never started - takes the panel with it, and
            // cancels a feedback beat that has not landed yet.
            if phase == .idle || phase == .finishing { clearRecordingFeedback() }
        }
    }
    public private(set) var error: VoiceInputError?
    /// Waveform history, oldest first, one entry per meter tick. Bars
    /// render from this; the newest entry is the rightmost bar.
    public private(set) var levels: [Double] = []
    /// Seconds since the finger went down, not since capture started. The
    /// press clock is what the meter shows and what the ceiling reads, so a
    /// slow session start neither shortens the turn nor stretches it.
    public private(set) var elapsed: TimeInterval = 0
    /// Everything the recognizer has so far, while live recognition runs.
    /// Empty on the batch path — there is nothing to show before the end.
    public private(set) var partialTranscript = ""
    /// True while this press rides the live session rather than the fallback.
    public private(set) var usingLiveStream = false
    /// True once the press has been accepted. The panel opens immediately
    /// after the hold threshold while the audio session continues arming in
    /// the background; a slow recorder must not delay visible feedback.
    public private(set) var showsRecordingOverlay = false
    /// Default acceptance beat for direct callers. The composer overrides this
    /// per mode: text has already satisfied its 120 ms hold before calling
    /// `begin`, while voice starts capture on touch and stays silent until the
    /// same hold has elapsed.
    public var feedbackDelay: Duration = .milliseconds(150)

    /// Batch path: the finalized capture, for the POST /api/transcribe route.
    /// Direct assignment remains for tests and single-composer hosts.
    public var onFinalized: ((Data, String) -> Void)?
    /// Live path: the final sentence straight from the recognizer.
    public var onFinalizedText: ((String) -> Void)?

    /// Composer registrations. More than one composer can be mounted (the
    /// counselor tab plus a planning sheet); only the most recently registered
    /// composer receives the result, and unregistering falls back to its host.
    public struct HandlerToken: Hashable, Sendable {
        let id: UUID
        public init() { id = UUID() }
    }

    private var handlerStack: [(token: HandlerToken,
                              onFinalized: ((Data, String) -> Void)?,
                              onFinalizedText: ((String) -> Void)?,
                              onPreviewText: ((String) -> Void)?,
                              onTurnStarted: (() -> Void)?)] = []

    public func registerHandlers(
        onFinalized: ((Data, String) -> Void)?,
        onFinalizedText: ((String) -> Void)?,
        onPreviewText: ((String) -> Void)? = nil,
        onTurnStarted: (() -> Void)? = nil
    ) -> HandlerToken {
        let token = HandlerToken()
        handlerStack.append((token, onFinalized, onFinalizedText, onPreviewText,
                             onTurnStarted))
        return token
    }

    public func unregisterHandlers(_ token: HandlerToken) {
        handlerStack.removeAll { $0.token == token }
    }

    // Tunable gesture/limits. Hysteresis keeps the state from flickering
    // when the finger hovers at the cancellation boundary.
    public var cancelEnterOffset: CGFloat = -80
    public var cancelExitOffset: CGFloat = -60
    /// Both bounds are judged on the press clock (finger down to finger up),
    /// never on captured-audio time: a slow session start must not turn a
    /// long hold into an accidental tap, nor let one outlive the ceiling.
    public var minDuration: TimeInterval = 0.5
    public var maxDuration: TimeInterval = 60
    /// How long a release waits for the live final before falling back.
    public var finalTimeout: Duration = .seconds(1)
    /// How long the finish frame may take to leave. Shared with both
    /// transports so the watchdog and the session cannot drift apart.
    public var finishSendTimeout: Duration = LiveRecognitionTiming.finishSendTimeout
    /// A non-cooperative open may not hold the next press or teardown forever.
    public var openTimeout: Duration = .seconds(8)


    private let recording: any VoiceCaptureService
    private let streaming: (any LiveRecognitionService)?
    /// Where the interaction's haptics go. Silent by default: the type is the
    /// module's now, so it cannot reach one app's feedback helpers.
    private let feedback: VoiceFeedback
    /// Meter cadence; tests shrink it so state transitions need no waits.
    private let meterInterval: Duration
    private var fingerDown = false
    private var startLocation: CGPoint?
    /// True once a drag has entered the cancellation region, even if that
    /// happened before the recorder finished arming.
    private var cancelRegionDuringArming = false

    /// How long the finger has been down. The one clock the duration rules
    /// read, so they behave the same whether capture armed fast or slow.
    private var pressDuration: TimeInterval {
        pressStartedAt.map { now().timeIntervalSince($0) } ?? 0
    }
    /// When the finger went down, on this controller's own clock. The press
    /// clock, not the capture clock: the recorder can take a second to arm,
    /// and that wait belongs to the gesture. Judging the press by frames
    /// already captured would shrink every slow start below the minimum.
    private var pressStartedAt: Date?
    private var smoothedLevel: Double = 0
    private var meterTask: Task<Void, Never>?
    /// The first feedback gate: the press has been held long enough to be a
    /// recording gesture rather than a tap.
    private var feedbackPressAccepted = false
    /// The one-shot press haptic is independent from the visible panel gate.
    private var pressAcceptedFeedbackDelivered = false
    /// Guards the pair of visible panel plus haptic against every completion
    /// path delivering feedback twice.
    private var feedbackDelivered = false
    private var feedbackTask: Task<Void, Never>?
    /// Last-resort unwind for a live final that never returns. Each finishing
    /// turn owns its watchdog generation.
    private var finishWatchdog: Task<Void, Never>?
    private var session: (any LiveRecognitionSession)?
    private var sessionPump: Task<Void, Never>?
    private var sessionPumpGeneration = 0
    private var prewarmTask: Task<Void, Never>?
    /// Identifies one gesture. Async recorder and session completions carry the
    /// generation they started under, so a cancelled turn can never advance a
    /// newer one.
    private var interactionGeneration = 0
    /// Identifies one prewarm attempt independently from the interaction.
    private var prewarmGeneration = 0
    /// After a failed prewarm, stop paying the 1.2 s settle wait on every
    /// press for a short period; the batch route is already selected.
    private var prewarmBlockedUntil: Date?
    /// One serial consumer for audio frames: concurrent per-frame Tasks can
    /// interleave WebSocket sends and reorder PCM16, garbling recognition.
    private var frameContinuation: AsyncStream<FrameMessage>.Continuation?
    private var framePump: Task<Void, Never>?
    /// The final frame has been enqueued and the pump has reached that point.
    /// `stop()` must wait for this before sending `finish`; otherwise the tail
    /// and the done frame can overtake each other on the socket.
    private var frameDrain: (() -> Void)?
    private var wiredSession: (any LiveRecognitionSession)?
    /// Frames captured while the socket is still settling, replayed in order
    /// once the live session is wired.
    private var pendingFrames: [Data] = []
    /// `done` is a protocol event, not a quiet-window heuristic. The session
    /// pump yields here when the server closes the utterance stream.
    private var doneWait: (() -> Void)?
    /// Capture taken at release. The live final may fail; this keeps the batch
    /// fallback without leaving the microphone on while waiting.
    private var finishingCapture: (audio: Data, format: String)?
    /// True once the adopted session's event stream has closed. A release
    /// after that point must fall back immediately instead of waiting out
    /// finalTimeout for an answer that cannot come.
    private var streamEnded = false
    var streamEndedForTesting: Bool { streamEnded }
    /// Every completed sentence of the current turn. DashScope emits one
    /// `.final` per sentence, so keeping only the newest drops everything
    /// spoken before it.
    private var finalSegments: [String] = []
    private var currentPartial = ""
    private var voiceModeActive = false
    private var appActive = true

    /// Wall clock for the press duration. Injectable so a test can advance
    /// time instead of sleeping and hoping a real timer landed.
    public var now: () -> Date = { Date() }

    public init(recording: any VoiceCaptureService,
                streaming: (any LiveRecognitionService)? = nil,
                feedback: VoiceFeedback = .none,
                meterInterval: Duration = .milliseconds(33),
                now: @escaping () -> Date = { Date() }) {
        self.recording = recording
        self.streaming = streaming
        self.feedback = feedback
        self.meterInterval = meterInterval
        self.now = now
    }

    // MARK: Live session lifecycle

    /// The composer reports when the voice row is on screen, so a press
    /// already has a socket — and so the next turn gets a fresh one.
    public func setVoiceModeActive(_ active: Bool) {
        voiceModeActive = active
        if active {
            prewarmStreaming()
        } else {
            releaseSession()
        }
    }

    /// Opens the live session ahead of the press. Failure is silent by
    /// design: the next press simply takes the batch route.
    public func prewarmStreaming() {
        if let blocked = prewarmBlockedUntil, blocked > Date() { return }
        guard appActive, let streaming, session == nil,
              prewarmTask == nil, !usingLiveStream else {
            return
        }
        prewarmGeneration &+= 1
        let generation = prewarmGeneration
        let timeout = openTimeout
        prewarmTask = Task { [weak self] in
            do {
                let opened = try await Self.openStreamingSession(
                    streaming, timeout: timeout
                )
                guard let self else {
                    await opened.cancel()
                    return
                }
                guard !Task.isCancelled, generation == self.prewarmGeneration else {
                    // openSession is not cancellation-aware; a session that
                    // lands after teardown or an account change must be
                    // closed, never adopted.
                    await opened.cancel()
                    return
                }
                if let refreshing = streaming as? any LiveRecognitionCredentialRefreshing,
                   await refreshing.refreshCredential() {
                    await opened.cancel()
                    self.finishPrewarm(generation, failed: false)
                    return
                }
                self.finishPrewarm(generation, failed: false)
                self.prewarmBlockedUntil = nil
                VoiceLog.info("voice: live session opened")
                self.adopt(opened)
            } catch {
                guard let self else { return }
                // Cancellation is teardown, not a failed handshake. Cooling
                // down here made the next press pay batch latency for 30s.
                self.finishPrewarm(generation, failed: !Task.isCancelled)
                if !Task.isCancelled, generation == self.prewarmGeneration {
                    self.prewarmBlockedUntil = Date().addingTimeInterval(30)
                    VoiceLog.error("voice: live session failed, batch fallback for 30s: \(String(describing: error))")
                }
            }
        }
    }

    private func finishPrewarm(_ generation: Int, failed: Bool) {
        guard generation == prewarmGeneration else { return }
        prewarmTask = nil
        if !failed { prewarmBlockedUntil = nil }
    }

    /// `openSession()` is third-party I/O and cannot be assumed cooperative.
    /// The gate lets prewarm settle at the deadline while a late session is
    /// immediately cancelled instead of leaking into controller state.
    private static func openStreamingSession(
        _ streaming: any LiveRecognitionService,
        timeout: Duration
    ) async throws -> any LiveRecognitionSession {
        let operation = StreamingOpenOperation(streaming: streaming)
        operation.start()
        do {
            return try await operation.wait(timeout: timeout)
        } catch {
            operation.cancel()
            throw error
        }
    }

    /// The public session contract accepts a timeout, but test doubles and
    /// future implementations may ignore it. This controller-side race is the
    /// hard deadline: a late finish result is ignored and the transport is
    /// closed after the caller has already moved on.
    private func finishSession(
        _ session: any LiveRecognitionSession,
        timeout: Duration
    ) async {
        let gate = StreamingOperationGate()
        _ = await withCheckedContinuation { continuation in
            gate.install(continuation)
            Task { @MainActor in
                await session.finish(timeout: timeout)
                if !gate.succeed() { await session.cancel() }
            }
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                if gate.timeout() {
                    Task { @MainActor in await session.cancel() }
                }
            }
        }
    }

    /// Waits (bounded) for an in-flight pre-warm, so a press made the moment
    /// the voice row appeared is not pushed onto the slow path for no reason.
    private func settlePrewarm(timeout: Duration = .milliseconds(1200)) async {
        await refreshCredentialIfNeeded()
        guard session == nil, let prewarmTask else { return }
        let waiter = Task { await prewarmTask.value }
        let timer = Task { try? await Task.sleep(for: timeout) }
        let finished = AsyncStream<Void> { continuation in
            Task { await waiter.value; continuation.yield(); continuation.finish() }
            Task {
                await timer.value
                continuation.yield()
                continuation.finish()
            }
        }
        for await _ in finished { break }
        waiter.cancel()
        timer.cancel()
    }

    /// Poster's token can change while the live row is already open. The
    /// shared client compares generations on every event; this hook lets the
    /// host advance that generation before the next interaction and close the
    /// prewarmed session instead of using it for the new account.
    private func refreshCredentialIfNeeded() async {
        guard let refreshing = streaming as? any LiveRecognitionCredentialRefreshing,
              await refreshing.refreshCredential() else { return }
        releaseSession()
        if voiceModeActive { prewarmStreaming() }
    }

    private func adopt(_ session: any LiveRecognitionSession) {
        self.session = session
        streamEnded = false
        startSessionPump(session, generation: interactionGeneration)
    }

    private func startSessionPump(
        _ session: any LiveRecognitionSession,
        generation: Int
    ) {
        sessionPump?.cancel()
        sessionPumpGeneration = generation
        sessionPump = Task { [weak self] in
            for await event in session.events {
                guard let self,
                      self.session === session,
                      self.sessionPumpGeneration == self.interactionGeneration else { return }
                switch event {
                case .partial(let text):
                    self.currentPartial = text
                    self.updatePartialTranscript()
                    VoiceLog.info("partial shown len=\(text.count)")
                case .final(let text):
                    self.deliverFinal(text)
                }
            }
            // The socket died, or the server completed the utterance. A stale
            // pump from an older session must not touch a new turn.
            guard let self,
                  self.session === session,
                  self.sessionPumpGeneration == self.interactionGeneration else { return }
            self.streamEnded = true
            self.resumeDoneWait()
        }
    }

    private func releaseSession() {
        if let session {
            Task { await session.cancel() }
        }
        teardownSession()
    }

    private func teardownSession() {
        stopFramePump()
        // Unblock any waiter before dropping the references: a continuation
        // left suspended would leak until its timeout fires.
        resumeDoneWait()
        sessionPump?.cancel()
        sessionPump = nil
        sessionPumpGeneration = 0
        prewarmGeneration &+= 1
        prewarmTask?.cancel()
        prewarmTask = nil
        session = nil
        streamEnded = false
        pendingFrames = []
        currentPartial = ""
        partialTranscript = ""
    }

    /// Scene lifecycle: leaving the foreground discards the interaction and
    /// closes the socket; returning prewarms again when the voice row is up.
    public func setAppActive(_ active: Bool) {
        appActive = active
        if !active {
            cancel()
            prewarmTask?.cancel()
            prewarmTask = nil
            if let session { Task { await session.cancel() } }
            teardownSession()
        } else if voiceModeActive {
            prewarmStreaming()
        }
    }

    // MARK: Gesture input (the composer's hold button forwards touch)

    /// - Parameters:
    ///   - startedAt: when the finger actually went down. The composer holds a
    ///     gesture for a beat before calling begin(), and charging that beat to
    ///     the user made an ordinary press fail the minimum with "too short".
    ///     Passing the real touch time keeps the press clock honest.
    ///   - acceptanceDelay: how long the press must remain down before feedback
    ///     is owed. `nil` uses `feedbackDelay`; `.zero` means the caller has
    ///     already accepted the press (text mode's 120 ms long-press).
    public func begin(at location: CGPoint,
                      startedAt: Date? = nil,
                      acceptanceDelay: Duration? = nil,
                      hapticDelay: Duration? = nil) {
        guard appActive, phase == .idle, !fingerDown else { return }
        interactionGeneration &+= 1
        let generation = interactionGeneration
        // Keep the prewarmed event consumer alive across turns; rebinding the
        // generation makes earlier-turn events stale without cancelling the
        // single AsyncStream consumer.
        if session != nil {
            sessionPumpGeneration = generation
        }
        fingerDown = true
        startLocation = location
        error = nil
        levels = []
        elapsed = 0
        currentPartial = ""
        partialTranscript = ""
        finalSegments = []
        pendingFrames = []
        finishingCapture = nil
        usingLiveStream = false
        cancelRegionDuringArming = false
        feedbackPressAccepted = false
        feedbackDelivered = false
        pressAcceptedFeedbackDelivered = false
        pressStartedAt = startedAt ?? now()
        phase = .preparing
        handlerStack.last?.onTurnStarted?()
        feedback.prepare()
        schedulePressAcceptedFeedback(generation: generation,
                                      delay: hapticDelay ?? .zero)
        scheduleRecordingAcceptance(generation: generation,
                                    delay: acceptanceDelay ?? feedbackDelay)
        Task { [weak self] in
            guard let self else { return }
            // Capture starts immediately; the socket settles alongside it, so
            // a cold press neither delays the microphone nor falls back to the
            // batch route just because the TLS handshake outlived the wait.
            await self.refreshCredentialIfNeeded()
            guard generation == self.interactionGeneration else { return }
            if self.session == nil {
                self.prewarmStreaming()
            } else {
                self.sessionPumpGeneration = generation
            }
            async let warming: Void = self.settlePrewarm()
            do {
                try await recording.start()
                guard generation == self.interactionGeneration else { return }
                self.recorderBecameReady(generation: generation)
            } catch VoiceRecorderError.microphoneDenied {
                guard generation == self.interactionGeneration else { return }
                self.finishWithError(.microphoneDenied)
            } catch {
                guard generation == self.interactionGeneration else { return }
                self.finishWithError(.startFailed)
            }
            await warming
            guard generation == self.interactionGeneration else { return }
            self.usingLiveStream = self.session != nil
            VoiceLog.info("voice: begin usingLiveStream=\(self.usingLiveStream)")
            if self.usingLiveStream, let session = self.session,
               self.phase == .recording || self.phase == .cancelPending {
                self.wireFrames(to: session, generation: generation)
            }
        }
    }

    public func move(to location: CGPoint) {
        guard let start = startLocation else { return }
        let dy = location.y - start.y
        // Tracked even while the recorder is still arming: a finger that
        // drags up before feedback is active has still asked to cancel, and
        // the release must honour that instead of sending.
        if dy <= cancelEnterOffset {
            cancelRegionDuringArming = true
        } else if dy >= cancelExitOffset {
            cancelRegionDuringArming = false
        }
        switch phase {
        case .preparing where dy <= cancelEnterOffset && showsRecordingOverlay:
            // Audio may still be arming after the visible hold was accepted.
            // A red cancel state must not wait for the hardware callback.
            phase = .cancelPending
            feedback.cancelArmed()
        case .recording where dy <= cancelEnterOffset:
            phase = .cancelPending
            // Cancel feedback belongs to an interaction the user has already
            // seen accepted. Before both start gates open, the movement still
            // records the release-to-cancel intent but stays silent.
            if showsRecordingOverlay {
                feedback.cancelArmed()
            }
        case .cancelPending where dy >= cancelExitOffset:
            // Returning to the send region keeps the interaction. If capture
            // has not completed arming, go back to preparing so the recorder
            // callback can promote it to recording; otherwise stay recording.
            phase = recording.isRecording ? .recording : .preparing
        default:
            break
        }
    }

    public func end() {
        fingerDown = false
        switch phase {
        case .recording where cancelRegionDuringArming:
            discard()
        case .recording:
            finalize()
        case .cancelPending:
            // Release inside the cancellation region: discard, never send.
            discard()
        case .preparing:
            // The recorder did not finish arming before release. Do not leave
            // the overlay waiting forever on a callback that may never come.
            let errorKind: VoiceInputError =
                pressDuration >= minDuration ? .captureNotReady : .tooShort
            discard()
            error = errorKind
        case .idle, .finishing:
            break
        }
    }

    /// System-driven unwind (audio session interrupted, scene backgrounded):
    /// the recording and the live session are discarded either way — nothing
    /// outlives the interaction.
    public func cancel() {
        guard phase != .idle else { return }
        discard()
    }

    // MARK: Transitions

    private func recorderBecameReady(generation: Int) {
        guard generation == interactionGeneration else { return }
        guard fingerDown else {
            // The finger lifted while the recorder was still arming: there is
            // no audio to send, so discard immediately - but say which
            // problem this was. The press clock decides whether it was an
            // accidental tap or a slow start that ate a real press.
            recording.cancel()
            phase = .idle
            error = pressDuration >= minDuration ? .captureNotReady : .tooShort
            return
        }
        if phase == .preparing {
            phase = .recording
        }
        // The recorder usually arms before the socket settles. Wire frames
        // whenever the session exists at this point, and wire again once the
        // prewarm completes; otherwise the session is open but receives no
        // audio and the turn silently falls back to batch.
        if let session {
            usingLiveStream = true
            wireFrames(to: session, generation: generation)
        } else {
            recording.onFrame = { [weak self] frame in
                guard let self, generation == self.interactionGeneration else { return }
                self.pendingFrames.append(frame)
            }
        }
        startMetering(generation: generation)
    }

    private func wireFrames(to session: any LiveRecognitionSession, generation: Int) {
        if let wiredSession, wiredSession === session { return }
        stopFramePump()
        wiredSession = session
        let (frames, continuation) = AsyncStream.makeStream(of: FrameMessage.self)
        frameContinuation = continuation
        let buffered = pendingFrames
        pendingFrames = []
        for frame in buffered { continuation.yield(.audio(frame)) }
        framePump = Task { [weak self] in
            for await message in frames {
                guard let self, self.session === session,
                      generation == self.interactionGeneration,
                      self.usingLiveStream || self.phase == .finishing else { return }
                switch message {
                case .audio(let frame):
                    await session.send(audio: frame)
                case .drain:
                    self.resumeFrameDrain()
                }
            }
        }
        recording.onFrame = { [weak self] frame in
            guard let self, generation == self.interactionGeneration else { return }
            continuation.yield(.audio(frame))
        }
    }

    private func stopFramePump() {
        frameContinuation?.finish()
        frameContinuation = nil
        framePump?.cancel()
        framePump = nil
        wiredSession = nil
        resumeFrameDrain()
    }

    private func drainFrames(timeout: Duration) async {
        guard let continuation = frameContinuation else {
            resumeFrameDrain()
            return
        }
        let drained = AsyncStream<Void> { stream in
            self.frameDrain = { stream.yield(); stream.finish() }
            continuation.yield(.drain)
        }
        let timer = Task { try? await Task.sleep(for: timeout) }
        for await _ in drained { break }
        timer.cancel()
        resumeFrameDrain()
    }

    private func resumeFrameDrain() {
        guard let frameDrain else { return }
        self.frameDrain = nil
        frameDrain()
    }

    private func deliverFinalized(_ capture: (audio: Data, format: String)) {
        if let handler = handlerStack.last?.onFinalized {
            handler(capture.audio, capture.format)
        } else {
            onFinalized?(capture.audio, capture.format)
        }
    }

    private func deliverPreviewText(_ text: String) {
        if let handler = handlerStack.last?.onPreviewText {
            handler(text)
        }
    }

    private func deliverFinalizedText(_ text: String) {
        if let handler = handlerStack.last?.onFinalizedText {
            handler(text)
        } else {
            onFinalizedText?(text)
        }
    }

    private func finalize() {
        meterTask?.cancel()
        meterTask = nil
        // Reached from the meter's ceiling as well as from a release: a press
        // held in the cancellation region must be discarded, never sent just
        // because it ran out the clock.
        if phase == .cancelPending {
            discard()
            return
        }
        // The short/long call reads the press clock. Reading captured-audio
        // time instead punishes exactly the presses that needed the patience:
        // a session that armed late shortens the capture, not the gesture.
        let pressDuration = self.pressDuration
        guard pressDuration >= minDuration else {
            // Accidental tap: nothing is sent, on either path.
            discard()
            error = .tooShort
            return
        }
        let generation = interactionGeneration
        if usingLiveStream, let session {
            finalizeLive(session, generation: generation)
            return
        }
        recording.onFrame = nil
        finalizeBatch()
    }

    /// Live path: ask for the final sentence, and fall back to the capture we
    /// kept if the session cannot deliver one.
    private func finalizeLive(_ session: any LiveRecognitionSession, generation: Int) {
        // stop() emits the recorder's sub-frame tail synchronously. Keep
        // onFrame installed until after it returns so that tail enters the
        // same serialized live pump as every other audio frame.
        finishingCapture = recording.stop()
        recording.onFrame = nil
        phase = .finishing
        if !partialTranscript.isEmpty { deliverPreviewText(partialTranscript) }
        startFinishWatchdog(generation: generation)
        Task { [weak self] in
            guard let self, generation == self.interactionGeneration else { return }
            await self.drainFrames(timeout: self.finishSendTimeout)
            guard generation == self.interactionGeneration, self.phase == .finishing else {
                return
            }
            await self.finishSession(session, timeout: self.finishSendTimeout)
            guard generation == self.interactionGeneration, self.phase == .finishing else {
                return
            }
            // `finish()` may yield final and close the event stream in the
            // same turn. Let the pump consume that turn before evaluating the
            // done wait, otherwise the session looks empty.
            await Task.yield()
            await self.awaitFinalForTurn(generation: generation, timeout: self.finalTimeout)
            guard generation == self.interactionGeneration, self.phase == .finishing else {
                return
            }
            let capture = self.finishingCapture
            let transcript = self.currentFinalText()?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.finishWatchdog?.cancel()
            self.finishWatchdog = nil
            self.finishingCapture = nil
            self.phase = .idle
            self.usingLiveStream = false
            self.teardownSession()
            if !transcript.isEmpty {
                self.deliverFinalizedText(transcript)
            } else if let capture {
                self.deliverFinalized(capture)
            } else {
                self.error = .tooShort
            }
            self.prewarmStreaming()
        }
    }

    private func startFinishWatchdog(generation: Int) {
        finishWatchdog?.cancel()
        finishWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled,
                  generation == self.interactionGeneration,
                  self.phase == .finishing else { return }
            VoiceLog.info("voice: finish watchdog expired")
            self.finishWatchdog = nil
            self.teardownSession()
            self.phase = .idle
            self.usingLiveStream = false
            self.finishingCapture = nil
            self.error = .tooShort
            self.prewarmStreaming()
        }
    }

    /// Batch path: unchanged — the recorder hands over the whole capture.
    private func finalizeBatch() {
        guard let capture = recording.stop() else {
            phase = .idle
            error = .tooShort
            prewarmStreaming()
            return
        }
        phase = .finishing
        // ChatComposer registers its callback in the handler stack. Calling
        // the legacy property directly made recorder-only hosts finish with
        // no /transcribe request at all.
        deliverFinalized(capture)
        phase = .idle
        prewarmStreaming()
    }

    private func discard() {
        meterTask?.cancel()
        meterTask = nil
        recording.onFrame = nil
        stopFramePump()
        pressStartedAt = nil
        recording.cancel()
        if let session {
            Task { await session.cancel() }
        }
        finishWatchdog?.cancel()
        finishWatchdog = nil
        teardownSession()
        levels = []
        finalSegments = []
        finishingCapture = nil
        usingLiveStream = false
        fingerDown = false
        phase = .idle
        prewarmStreaming()
    }

    private func finishWithError(_ kind: VoiceInputError) {
        finishWatchdog?.cancel()
        finishWatchdog = nil
        fingerDown = false
        pressStartedAt = nil
        recording.onFrame = nil
        stopFramePump()
        recording.cancel()
        levels = []
        finalSegments = []
        pendingFrames = []
        currentPartial = ""
        partialTranscript = ""
        usingLiveStream = false
        phase = .idle
        error = kind
    }

    // MARK: Live final hand-off

    private func deliverFinal(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Providers occasionally repeat the same sentence; a duplicate would
        // double the draft.
        guard finalSegments.last != trimmed else { return }
        finalSegments.append(trimmed)
        currentPartial = ""
        updatePartialTranscript()
        // Finals do not commit until the protocol sends `done` (or the bounded
        // final timeout elapses). Do not start a quiet-window race here.
    }

    /// Wait for the stream ending or a bounded timeout. This intentionally
    /// does not look at whether a final has arrived: a 150 ms gap between
    /// sentence finals is normal provider latency, not end-of-utterance.
    private func awaitFinalForTurn(generation: Int, timeout: Duration) async {
        if !streamEnded {
            let timer = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self, generation == self.interactionGeneration else { return }
                self.resumeDoneWait()
            }
            await withCheckedContinuation { continuation in
                if self.streamEnded {
                    continuation.resume()
                } else {
                    self.doneWait = { continuation.resume() }
                }
            }
            timer.cancel()
        }
    }

    /// Everything the provider finalized for this turn. Unlike the old
    /// first-final-wins path, a late sentence still reaches the draft.
    private func currentFinalText() -> String? {
        finalSegments.isEmpty ? nil : VoiceTranscriptInserter.join(finalSegments)
    }

    private func updatePartialTranscript() {
        partialTranscript = VoiceTranscriptInserter.join(finalSegments + [currentPartial])
    }

    private func resumeDoneWait() {
        guard let doneWait else { return }
        self.doneWait = nil
        doneWait()
    }

    /// Feedback follows press acceptance, not audio-session readiness. The
    /// recorder continues arming in the background; if it later fails the
    /// state machine closes the panel and reports the error.
    private func schedulePressAcceptedFeedback(generation: Int, delay: Duration) {
        if delay <= .zero {
            deliverPressAcceptedFeedback()
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled,
                  generation == self.interactionGeneration,
                  self.fingerDown else { return }
            self.deliverPressAcceptedFeedback()
        }
    }

    private func scheduleRecordingAcceptance(generation: Int, delay: Duration) {
        feedbackTask?.cancel()
        if delay <= .zero {
            feedbackPressAccepted = true
            deliverRecordingFeedbackIfReady(generation: generation)
            return
        }
        feedbackTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled,
                  generation == self.interactionGeneration else { return }
            // A press that already ended or was cancelled does not owe
            // feedback.
            guard self.fingerDown,
                  self.phase == .preparing || self.phase == .recording
                    || self.phase == .cancelPending else {
                return
            }
            self.feedbackPressAccepted = true
            self.deliverRecordingFeedbackIfReady(generation: generation)
        }
    }

    private func deliverPressAcceptedFeedback() {
        guard !pressAcceptedFeedbackDelivered else { return }
        pressAcceptedFeedbackDelivered = true
        feedback.pressAccepted()
    }

    private func deliverRecordingFeedbackIfReady(generation: Int) {
        guard generation == interactionGeneration,
              fingerDown,
              feedbackPressAccepted,
              !feedbackDelivered,
              phase == .preparing || phase == .recording || phase == .cancelPending else { return }
        feedbackDelivered = true
        feedbackTask?.cancel()
        feedbackTask = nil
        showsRecordingOverlay = true
        feedback.recordingBegan()
    }

    private func clearRecordingFeedback() {
        feedbackTask?.cancel()
        feedbackTask = nil
        feedbackPressAccepted = false
        feedbackDelivered = false
        pressAcceptedFeedbackDelivered = false
        showsRecordingOverlay = false
    }

    private func startMetering(generation: Int) {
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, generation == self.interactionGeneration else { return }
                guard phase == .recording || phase == .cancelPending else { return }
                if let pressStartedAt {
                    elapsed = now().timeIntervalSince(pressStartedAt)
                } else {
                    elapsed = recording.elapsed
                }
                smoothedLevel = smoothedLevel * 0.55 + recording.level * 0.45
                levels.append(smoothedLevel)
                if levels.count > 28 {
                    levels.removeFirst(levels.count - 28)
                }
                // The system took the session mid-recording (phone call,
                // route change): unwind exactly like a cancellation.
                if !recording.isRecording {
                    discard()
                    return
                }
                // The ceiling finalizes the same way a finger release would.
                if elapsed >= maxDuration {
                    finalize()
                    return
                }
                try? await Task.sleep(for: meterInterval)
            }
        }
    }
}
