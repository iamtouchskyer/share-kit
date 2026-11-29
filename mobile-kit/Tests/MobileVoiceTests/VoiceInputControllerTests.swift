import Foundation
import Testing
import MobileCore
@testable import MobileVoice

/// Scripted recorder: controllable start latency, elapsed time, level and
/// interruption state, with counters the assertions read.
@MainActor
final class FixtureRecording: VoiceCaptureService, @unchecked Sendable {
    var startDelay: Duration = .zero
    var startError: Error?
    /// Deterministic recorder arming: tests can hold `start()` in flight,
    /// assert that no feedback escaped, then let it succeed or fail.
    var waitsForManualStart = false
    private var manualStartWaiters: [CheckedContinuation<Void, Never>] = []
    /// Settable so tests can freeze or advance time.
    var elapsedValue: TimeInterval = 0
    var levelValue: Double = 0.5
    var recordingValue = false
    var stopResult: (Data, String)? = (Data([0x61]), "m4a")
    private(set) var startCount = 0
    private(set) var cancelCount = 0
    private(set) var stopCount = 0
    var stopTail: Data?

    var level: Double { levelValue }
    var elapsed: TimeInterval { elapsedValue }
    var isRecording: Bool { recordingValue }
    var onFrame: ((Data) -> Void)?
    /// Frames the test can push through the recorder's streaming hook.
    func emit(_ frame: Data) { onFrame?(frame) }

    func finishManualStart() {
        let waiters = manualStartWaiters
        manualStartWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func start() async throws {
        startCount += 1
        if waitsForManualStart {
            await withCheckedContinuation { continuation in
                manualStartWaiters.append(continuation)
            }
        }
        if startDelay > .zero { try? await Task.sleep(for: startDelay) }
        if let startError { throw startError }
        recordingValue = true
    }

    func stop() -> (audio: Data, format: String)? {
        stopCount += 1
        if let stopTail { onFrame?(stopTail) }
        recordingValue = false
        return stopResult
    }

    func cancel() {
        cancelCount += 1
        recordingValue = false
    }
}

/// Scripted live session: the test decides when partials and the final
/// arrive, and asserts what the controller asked the session to do.
@MainActor
final class FixtureStreamingSession: LiveRecognitionSession {
    private var queuedEvents: [LiveRecognitionEvent] = []
    private var streamClosed = false
    private var eventWaiter: CheckedContinuation<LiveRecognitionEvent?, Never>?

    private var eventStream: AsyncStream<LiveRecognitionEvent>!
    var events: AsyncStream<LiveRecognitionEvent> { eventStream }

    init() {
        eventStream = AsyncStream { continuation in
            Task { @MainActor [weak self] in
                while let self, let event = await self.nextEvent() {
                    continuation.yield(event)
                }
                continuation.finish()
            }
        }
    }

    private(set) var sentFrames: [Data] = []
    private(set) var finished = false
    private(set) var cancelled = false
    private(set) var finishObservedFrames: [Data] = []
    /// Optional per-send latency: lets a test prove send order.
    var sendDelay: Duration = .zero
    /// When true, finish() never returns: the dead-socket case.
    var finishHangs = false
    /// Server-side events released by finish(), in order. A real socket sends
    /// its final(s) and done only after the finish request.
    var eventsOnFinish: [LiveRecognitionEvent] = []
    var endAfterFinish = false

    func send(audio: Data) async {
        if sendDelay > .zero { try? await Task.sleep(for: sendDelay) }
        sentFrames.append(audio)
    }

    func finish(timeout: Duration = .seconds(2)) async {
        finishObservedFrames = sentFrames
        if finishHangs {
            try? await Task.sleep(for: .seconds(60))
        }
        finished = true
        for event in eventsOnFinish { enqueue(event) }
        eventsOnFinish = []
        if endAfterFinish { closeEvents() }
    }

    func cancel() async {
        cancelled = true
        closeEvents()
    }

    func emit(_ event: LiveRecognitionEvent) {
        enqueue(event)
    }

    func endStream() {
        closeEvents()
    }

    private func enqueue(_ event: LiveRecognitionEvent) {
        guard !streamClosed else { return }
        if let waiter = eventWaiter {
            eventWaiter = nil
            waiter.resume(returning: event)
        } else {
            queuedEvents.append(event)
        }
    }

    private func nextEvent() async -> LiveRecognitionEvent? {
        if !queuedEvents.isEmpty { return queuedEvents.removeFirst() }
        if streamClosed { return nil }
        return await withCheckedContinuation { continuation in
            eventWaiter = continuation
        }
    }

    private func closeEvents() {
        streamClosed = true
        if let waiter = eventWaiter {
            eventWaiter = nil
            waiter.resume(returning: nil)
        }
    }
}

@MainActor
final class FixtureStreamingService: LiveRecognitionService {
    private(set) var sessions: [FixtureStreamingSession] = []
    private(set) var openCount = 0
    var openError: Error?
    var openDelay: Duration = .zero
    var sessionNeverFinishes = false

    func openSession() async throws -> any LiveRecognitionSession {
        openCount += 1
        if openDelay > .zero { try? await Task.sleep(for: openDelay) }
        if let openError { throw openError }
        let session = FixtureStreamingSession()
        session.finishHangs = sessionNeverFinishes
        sessions.append(session)
        return session
    }
}

@Suite("VoiceInputController")
@MainActor
struct VoiceInputControllerTests {
    private func makeController(_ recorder: FixtureRecording) -> VoiceInputController {
        VoiceInputController(recording: recorder, meterInterval: .milliseconds(5))
    }

    /// A controller whose press clock the test advances explicitly, so ceiling
    /// behaviour is asserted without waiting on real time.
    private func makeClockedController(
        _ recorder: FixtureRecording,
        clock: ClockBox
    ) -> VoiceInputController {
        VoiceInputController(
            recording: recorder,
            meterInterval: .milliseconds(5),
            now: { clock.now }
        )
    }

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

    @Test func touchDownPreparesThenRecords() async {
        let recorder = FixtureRecording()
        let controller = makeController(recorder)
        controller.begin(at: CGPoint(x: 200, y: 800))
        #expect(controller.phase == .preparing)
        await waitUntil(controller.phase == .recording)
        #expect(recorder.startCount == 1)
    }

    @Test func dragUpArmsCancelAndDragDownDisarms() async {
        let recorder = FixtureRecording()
        let controller = makeController(recorder)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)

        controller.move(to: CGPoint(x: 200, y: 700)) // -100: past -80
        #expect(controller.phase == .cancelPending)
        controller.move(to: CGPoint(x: 200, y: 750)) // -50: back inside -60
        #expect(controller.phase == .recording)
    }

    @Test func releaseInCancelRegionDiscardsNeverFinalizes() async {
        let recorder = FixtureRecording()
        let controller = makeController(recorder)
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)

        controller.move(to: CGPoint(x: 200, y: 700))
        controller.end()

        #expect(controller.phase == .idle)
        #expect(recorder.cancelCount == 1)
        #expect(finalized == nil)
        #expect(controller.levels.isEmpty)
    }

    @Test func releaseInRecordingRegionFinalizes() async {
        let recorder = FixtureRecording()
        let controller = makeController(recorder)
        // Duration is the controller's own wall clock now; this case is about
        // which path a release takes, not how long the press lasted.
        controller.minDuration = 0
        recorder.elapsedValue = 2.0
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)

        controller.end()

        #expect(finalized != nil && finalized?.1 == "m4a")
        #expect(controller.phase == .idle)
    }

    @Test func accidentalShortTapIsDiscarded() async {
        let recorder = FixtureRecording()
        let controller = makeController(recorder)
        recorder.elapsedValue = 0.2
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)

        controller.end()

        #expect(controller.phase == .idle)
        #expect(controller.error == .tooShort)
        #expect(finalized == nil)
    }

    /// A session that arms late shortens the capture, not the gesture: the
    /// short/long call is made on the press clock, so this press is sent
    /// even though the captured audio sits far below the minimum.
    @Test func aSlowStartDoesNotShortenALongPress() async {
        let recorder = FixtureRecording()
        recorder.startDelay = .milliseconds(350)
        let controller = makeController(recorder)
        controller.minDuration = 0.2
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }

        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)
        controller.end()

        #expect(finalized != nil, "the press clock, not the capture clock, decides")
        #expect(controller.error == nil)
        #expect(controller.phase == .idle)
    }

    @Test func releaseBeforeRecorderReadyDiscards() async {
        let recorder = FixtureRecording()
        recorder.startDelay = .milliseconds(300)
        let controller = makeController(recorder)
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }

        controller.begin(at: CGPoint(x: 200, y: 800))
        controller.end() // finger lifts while start() is still in flight

        #expect(controller.phase == .idle,
                "release must close the overlay immediately, not wait for recorder readiness")
        #expect(controller.error == .tooShort)
        #expect(recorder.cancelCount == 1)
        #expect(finalized == nil)
    }

    /// Holding long enough for a real turn, then lifting while the recorder is
    /// still arming, is not an accidental tap. The old code called it
    /// .tooShort, which is how a real press could be described as a tap.
    @Test func aLateStartOnALongPressSaysNotReadyNotTooShort() async {
        let recorder = FixtureRecording()
        recorder.startDelay = .milliseconds(600)
        let controller = makeController(recorder)
        controller.minDuration = 0.2
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }

        controller.begin(at: CGPoint(x: 200, y: 800))
        try? await Task.sleep(for: .milliseconds(350))
        controller.end() // finger up while start() is still in flight
        await waitUntil(controller.phase == .idle && controller.error != nil)

        #expect(controller.error == .captureNotReady)
        #expect(finalized == nil, "no audio was captured, so nothing is sent")
    }

    /// A drag that enters the cancellation region before capture starts has
    /// still asked to cancel; the release must not send the turn.
    @Test func dragUpWhileArmingCancelsInsteadOfSending() async {
        let recorder = FixtureRecording()
        recorder.startDelay = .milliseconds(120)
        let controller = makeController(recorder)
        controller.minDuration = 0.05
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }

        controller.begin(at: CGPoint(x: 200, y: 800))
        controller.move(to: CGPoint(x: 200, y: 700))
        await waitUntil(controller.phase == .recording)
        controller.end()

        #expect(finalized == nil)
        #expect(controller.phase == .idle)
    }

    /// The ceiling finalizes like a release, so a press parked in the
    /// cancellation region must be discarded when the clock runs out.
    @Test func theCeilingNeverSendsAPressHeldInTheCancelRegion() async {
        let recorder = FixtureRecording()
        let clock = ClockBox()
        let controller = makeClockedController(recorder, clock: clock)
        controller.minDuration = 0
        controller.maxDuration = 5
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }

        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)
        controller.move(to: CGPoint(x: 200, y: 700))
        // Advance past the ceiling deterministically.
        clock.advance(seconds: 10)
        await waitUntil(controller.phase == .idle, timeout: 3)

        #expect(finalized == nil, "the ceiling must not override a cancel")
    }

    @Test func microphoneDenialSurfacesAndUnwinds() async {
        let recorder = FixtureRecording()
        recorder.startError = VoiceRecorderError.microphoneDenied
        let controller = makeController(recorder)

        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .idle && controller.error != nil)

        #expect(controller.error == .microphoneDenied)
    }

    @Test func systemInterruptionUnwindsAndDiscards() async {
        let recorder = FixtureRecording()
        let controller = makeController(recorder)
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)

        // The session was taken away (phone call): isRecording flips false
        // under the controller's feet, and the meter loop must unwind.
        recorder.recordingValue = false
        await waitUntil(controller.phase == .idle)

        #expect(finalized == nil)
        #expect(controller.levels.isEmpty)
    }

    @Test func maxDurationCeilingFinalizes() async {
        let recorder = FixtureRecording()
        let clock = ClockBox()
        let controller = makeClockedController(recorder, clock: clock)
        controller.maxDuration = 5
        controller.minDuration = 0.5
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)

        // Past the ceiling: the meter loop must finalize on its next tick.
        clock.advance(seconds: 10)
        await waitUntil(finalized != nil, timeout: 3)

        #expect(finalized != nil)
    }

    @Test func waveformHistoryFollowsLevels() async {
        let recorder = FixtureRecording()
        let controller = makeController(recorder)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)

        recorder.levelValue = 0.8
        await waitUntil(!controller.levels.isEmpty && (controller.levels.last ?? 0) > 0.3,
                        timeout: 3)
    }

    // MARK: Live streaming path

    /// The dead-socket case: the session accepts the release and never answers
    /// it. The panel must still close and the kept capture must still reach the
    /// batch route — "no stuck overlay" is an acceptance criterion, so it gets
    /// a test rather than a hope.
    @Test func aReleaseTheSessionNeverAnswersStillUnwinds() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        streaming.sessionNeverFinishes = true
        let controller = VoiceInputController(recording: recorder,
                                              streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.finalTimeout = .milliseconds(50)
        controller.finishSendTimeout = .milliseconds(50)
        var live: String?
        var batch: Data?
        controller.onFinalizedText = { live = $0 }
        controller.onFinalized = { data, _ in batch = data }

        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)

        controller.end()

        await waitUntil(controller.phase == .idle, timeout: 3)
        #expect(batch != nil, "the kept capture still reaches the batch route")
        #expect(live == nil)
    }

    /// One press on the live route: frames leave the recorder as they are
    /// captured, partials surface while the finger is down, and the final
    /// sentence arrives from the recognizer instead of the batch route.
    @Test func livePressStreamsFramesAndDeliversTheFinal() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder,
                                              streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var live: String?
        var batch: Data?
        controller.onFinalizedText = { live = $0 }
        controller.onFinalized = { data, _ in batch = data }

        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        await waitUntil(controller.phase == .idle)

        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(controller.usingLiveStream, "a pre-warmed session carries the press")

        let session = streaming.sessions[0]
        recorder.emit(Data("frame-1".utf8))
        await waitUntil(session.sentFrames.count == 1)
        #expect(session.sentFrames == [Data("frame-1".utf8)])

        session.emit(.partial("我想"))
        await waitUntil(controller.partialTranscript == "我想")

        session.eventsOnFinish = [.final("我想申请计算机科学")]
        session.endAfterFinish = true
        controller.end()

        await waitUntil(live == "我想申请计算机科学")
        #expect(batch == nil, "the live final means no batch round trip")
        #expect(session.finished)
    }

    /// Releasing in the cancellation region closes the live session without
    /// ever asking it to finalize.
    @Test func cancellingClosesTheLiveSessionWithoutAFinal() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder,
                                              streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var live: String?
        var batch: Data?
        controller.onFinalizedText = { live = $0 }
        controller.onFinalized = { data, _ in batch = data }

        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)

        controller.move(to: CGPoint(x: 200, y: 700))
        #expect(controller.phase == .cancelPending)
        controller.end()

        let session = streaming.sessions[0]
        await waitUntil(session.cancelled)
        #expect(!session.finished, "cancellation must not ask for a final")
        #expect(live == nil)
        #expect(batch == nil)
        #expect(controller.partialTranscript.isEmpty)
    }

    /// When no session could be opened, the press takes the batch route: the
    /// slow transcript is the price, not a broken feature.
    @Test func aFailedOpenFallsBackToTheBatchRoute() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        streaming.openError = ClientFailure.unavailable
        let controller = VoiceInputController(recording: recorder,
                                              streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var live: String?
        var batch: (Data, String)?
        controller.onFinalizedText = { live = $0 }
        controller.onFinalized = { data, format in batch = (data, format) }

        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        await waitUntil(controller.phase == .idle)

        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)
        #expect(!controller.usingLiveStream, "no session means the batch path")
        controller.end()

        await waitUntil(batch != nil)
        #expect(batch?.1 == "m4a")
        #expect(live == nil)
    }

    /// Recorder-only hosts register through ChatComposer's handler stack.
    /// The batch path must deliver there, not through the legacy property.
    @Test func theTopmostComposerOwnsTheBatchCapture() async {
        let recorder = FixtureRecording()
        let controller = VoiceInputController(recording: recorder,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var lower: Data?
        var upper: Data?
        let lowerToken = controller.registerHandlers(
            onFinalized: { data, _ in lower = data },
            onFinalizedText: nil)
        let upperToken = controller.registerHandlers(
            onFinalized: { data, _ in upper = data },
            onFinalizedText: nil)

        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)
        controller.end()
        await waitUntil(upper != nil)
        #expect(lower == nil)
        #expect(upper != nil, "the topmost recorder-only composer owns the batch")

        controller.unregisterHandlers(upperToken)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)
        controller.end()
        await waitUntil(lower != nil)
        #expect(lower != nil, "after the top composer closes, the host receives again")
        controller.unregisterHandlers(lowerToken)
    }

    /// A session that dies before the final must not eat the turn: the
    /// recorder kept the capture, so it goes to the batch route.
    @Test func aSilentLiveSessionFallsBackToTheKeptCapture() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder,
                                              streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.finalTimeout = .milliseconds(80)
        controller.minDuration = 0
        var live: String?
        var batch: Data?
        controller.onFinalizedText = { live = $0 }
        controller.onFinalized = { data, _ in batch = data }

        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)

        streaming.sessions[0].endStream()
        controller.end()

        await waitUntil(batch != nil, timeout: 3)
        #expect(live == nil, "a dead session produces no transcript")
    }

    @Test func releaseHidesThePanelBeforeTheFinalLands() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.feedbackDelay = .milliseconds(10)
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        await waitUntil(controller.showsRecordingOverlay)
        controller.end()
        #expect(controller.phase == .finishing)
        #expect(!controller.showsRecordingOverlay,
                "the blue panel must collapse at release; the draft owns the text")
    }

    @Test func aDisplayOnlyPartialIsNeverAppendedToTheFinal() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.finalTimeout = .milliseconds(60)
        var accepted: String?
        controller.onFinalizedText = { accepted = $0 }
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        streaming.sessions[0].emit(.partial("尾"))
        await waitUntil(controller.partialTranscript == "尾")
        streaming.sessions[0].eventsOnFinish = [.final("第一句.")]
        streaming.sessions[0].endAfterFinish = true
        controller.end()
        await waitUntil(accepted != nil, timeout: 1)
        #expect(accepted == "第一句.",
                "the panel partial is display-only and must not be appended to the final")
    }

    @Test func releasePublishesTheCurrentPreviewBeforeTheFinal() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var previews: [String] = []
        var accepted: [String] = []
        _ = controller.registerHandlers(
            onFinalized: nil,
            onFinalizedText: { accepted.append($0) },
            onPreviewText: { previews.append($0) })
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        streaming.sessions[0].emit(.partial("二次函数"))
        await waitUntil(controller.partialTranscript == "二次函数")
        streaming.sessions[0].eventsOnFinish = [.final("二次函数是抛物线")]
        streaming.sessions[0].endAfterFinish = true
        controller.end()
        #expect(previews == ["二次函数"])
        await waitUntil(!accepted.isEmpty)
        #expect(accepted == ["二次函数是抛物线"])
    }

    @Test func sentenceFinalsJoinAndExactDuplicatesAreIgnored() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var accepted: String?
        var previews: [String] = []
        controller.onFinalizedText = { accepted = $0 }
        _ = controller.registerHandlers(
            onFinalized: nil,
            onFinalizedText: { accepted = $0 },
            onPreviewText: { previews.append($0) })
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        streaming.sessions[0].emit(.final("第一句"))
        streaming.sessions[0].emit(.partial("sec"))
        await waitUntil(controller.partialTranscript == "第一句sec")
        streaming.sessions[0].eventsOnFinish = [
            .final("第一句"), .final("second"),
        ]
        streaming.sessions[0].endAfterFinish = true
        controller.end()

        await waitUntil(accepted != nil)
        #expect(previews == ["第一句sec"])
        #expect(accepted == "第一句second",
                "two sentences survive in order; an exact repeat is ignored")
    }

    @Test func beginningWhileFinishingCannotDiscardTheTurn() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var accepted: String?
        controller.onFinalizedText = { accepted = $0 }
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        controller.end()
        #expect(controller.phase == .finishing)

        controller.begin(at: CGPoint(x: 200, y: 800))
        #expect(controller.phase == .finishing, "a second press is ignored while finishing")

        streaming.sessions[0].eventsOnFinish = [.final("kept")]
        streaming.sessions[0].endAfterFinish = true
        await waitUntil(accepted == "kept")
    }

    @Test func aHangingFinishIsBoundedByTheControllerTimeout() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        streaming.sessionNeverFinishes = true
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.finishSendTimeout = .milliseconds(40)
        controller.finalTimeout = .milliseconds(40)
        var batch: Data?
        controller.onFinalized = { data, _ in batch = data }
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        let started = Date()
        controller.end()
        await waitUntil(batch != nil, timeout: 0.7)
        #expect(Date().timeIntervalSince(started) < 0.7)
    }

    @Test func aFailedPrewarmCoolsDownInsteadOfWaitingEveryPress() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        streaming.openError = ClientFailure.unavailable
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.prewarmStreaming()
        await waitUntil(streaming.openCount == 1)
        controller.prewarmStreaming()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(streaming.openCount == 1, "a failed prewarm backs off instead of retrying every press")
    }

    @Test func theTopmostComposerOwnsTheTranscript() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var lower: String?
        var upper: String?
        let lowerToken = controller.registerHandlers(
            onFinalized: nil,
            onFinalizedText: { lower = $0 })
        let upperToken = controller.registerHandlers(
            onFinalized: nil,
            onFinalizedText: { upper = $0 })
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        streaming.sessions[0].eventsOnFinish = [.final("hello")]
        streaming.sessions[0].endAfterFinish = true
        controller.end()
        await waitUntil(upper == "hello")
        #expect(lower == nil, "the sheet on top owns the transcript")

        controller.unregisterHandlers(upperToken)
        await waitUntil(streaming.openCount == 2, timeout: 3)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        streaming.sessions[1].eventsOnFinish = [.final("again")]
        streaming.sessions[1].endAfterFinish = true
        controller.end()
        await waitUntil(lower != nil)
        #expect(lower?.contains("again") == true,
                "after the sheet closes, the host composer receives again")
        controller.unregisterHandlers(lowerToken)
    }

    @Test func releaseStopsTheMicrophoneBeforeTheFinalArrives() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var accepted: String?
        controller.onFinalizedText = { accepted = $0 }
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        streaming.sessions[0].eventsOnFinish = [.final("done")]
        streaming.sessions[0].endAfterFinish = true
        controller.end()
        #expect(recorder.stopCount == 1,
                "the microphone must stop at release, not after the provider final")

        await waitUntil(accepted == "done")
    }

    @Test func backgroundingCancelsRecordingAndTheLiveSession() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)

        controller.setAppActive(false)
        #expect(controller.phase == .idle)
        #expect(recorder.cancelCount >= 1)
        await waitUntil(streaming.sessions[0].cancelled)
        #expect(streaming.sessions[0].cancelled, "the socket must close in the background")

        controller.setAppActive(true)
        await waitUntil(streaming.openCount == 2, timeout: 3)
    }

    @Test func aStartFailureCancelsTheRecorderAndClearsTheTurn() async {
        let recorder = FixtureRecording()
        recorder.startError = VoiceRecorderError.microphoneDenied
        let controller = makeController(recorder)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.error == .microphoneDenied)
        #expect(controller.phase == .idle)
        #expect(recorder.cancelCount == 1, "a failed start must be cancelled, not leaked")
        #expect(controller.partialTranscript.isEmpty)
    }

    @Test func framesCapturedBeforeTheSocketSettlesReplayInOrder() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        streaming.openDelay = .milliseconds(120)
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.setVoiceModeActive(true)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)
        recorder.emit(Data([0x01]))
        recorder.emit(Data([0x02]))
        await waitUntil(controller.usingLiveStream)
        recorder.emit(Data([0x03]))

        guard let session = streaming.sessions.first else {
            Issue.record("no live session")
            return
        }
        session.sendDelay = .milliseconds(20)
        await waitUntil(session.sentFrames.count == 3)
        #expect(session.sentFrames == [Data([0x01]), Data([0x02]), Data([0x03])],
                "buffered frames flush before later frames, in capture order")
    }

    @Test func aLatePrewarmIsCancelledAfterTeardown() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        streaming.openDelay = .milliseconds(100)
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.setVoiceModeActive(true)
        try? await Task.sleep(for: .milliseconds(20))
        controller.setVoiceModeActive(false)

        await waitUntil(streaming.sessions.count == 1)
        await waitUntil(streaming.sessions[0].cancelled)
        #expect(streaming.sessions[0].cancelled,
                "a session that lands after teardown must be closed, never adopted")
        #expect(!controller.usingLiveStream)
    }

    @Test func aFinalArrivingBeforeThePressCannotLeakIntoTheTurn() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.finalTimeout = .milliseconds(50)
        var live: String?
        var batch: Data?
        controller.onFinalizedText = { live = $0 }
        controller.onFinalized = { data, _ in batch = data }

        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        streaming.sessions[0].emit(.final("stale turn"))
        try? await Task.sleep(for: .milliseconds(30))

        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)
        controller.end()

        await waitUntil(batch != nil, timeout: 1)
        #expect(live == nil, "a pre-press final must not become this turn's transcript")
    }

    @Test func aClosedStreamFallsBackWithoutWaitingTheFinalTimeout() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var batch: Data?
        controller.onFinalized = { data, _ in batch = data }

        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        streaming.sessions[0].endStream()
        await waitUntil(controller.streamEndedForTesting)
        let started = Date()
        controller.end()
        await waitUntil(batch != nil, timeout: 0.8)
        #expect(Date().timeIntervalSince(started) < 0.8,
                "a closed stream must not wait out finalTimeout")
    }

    @Test func aPartialThatBecomesAFinalIsAcceptedOnce() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        var accepted: [String] = []
        controller.onFinalizedText = { accepted.append($0) }

        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.usingLiveStream)
        let session = streaming.sessions[0]
        session.emit(.partial("二次函数"))
        await waitUntil(controller.partialTranscript == "二次函数")
        session.eventsOnFinish = [.final("二次函数是抛物线")]
        session.endAfterFinish = true
        controller.end()

        await waitUntil(!accepted.isEmpty)
        #expect(accepted == ["二次函数是抛物线"],
                "the partial is feedback only; the final is accepted exactly once")
    }

    @Test func liveFramesAreWiredWhenTheSessionSettlesAfterCaptureStarts() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.prewarmStreaming()
        controller.begin(at: CGPoint(x: 200, y: 800))
        await waitUntil(controller.phase == .recording)
        await waitUntil(controller.usingLiveStream)
        guard let session = streaming.sessions.first else {
            Issue.record("no live session")
            return
        }
        recorder.emit(Data([0x01, 0x02]))
        await waitUntil(session.sentFrames.count == 1)
        #expect(session.sentFrames == [Data([0x01, 0x02])],
                "frames must reach the live session even when capture armed first")
    }
}
/// Counts the feedback the controller asks for, so the delay is observable
/// without haptics hardware.
@MainActor
final class FeedbackSpy {
    var accepted = 0
    var began = 0
    var cancels = 0

    var feedback: VoiceFeedback {
        VoiceFeedback(prepare: {},
                      pressAccepted: { [self] in accepted += 1 },
                      recordingBegan: { [self] in began += 1 },
                      cancelArmed: { [self] in cancels += 1 })
    }

}

@Suite("VoiceInputController feedback delay")
@MainActor
struct VoiceFeedbackDelayTests {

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

    /// A finger that lands and lifts straight away must not flash the panel or
    /// buzz: the recorder still ran, the feedback simply never lands.
    @Test func anAccidentalTapStaysSilent() async {
        let recorder = FixtureRecording()
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))
        controller.feedbackDelay = .milliseconds(40)
        controller.minDuration = 0

        controller.begin(at: CGPoint(x: 200, y: 700))
        #expect(controller.showsRecordingOverlay == false)
        controller.end()
        try? await Task.sleep(for: .milliseconds(80))

        #expect(controller.showsRecordingOverlay == false)
        #expect(spy.began == 0)
    }

    @Test func immediateHapticDoesNotWaitForThePanel() async {
        let recorder = FixtureRecording()
        recorder.waitsForManualStart = true
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))
        controller.feedbackDelay = .milliseconds(80)
        controller.minDuration = 0

        controller.begin(at: CGPoint(x: 200, y: 700),
                         acceptanceDelay: .milliseconds(80),
                         hapticDelay: .zero)

        #expect(spy.accepted == 1, "press haptic must land on touch")
        #expect(spy.began == 0)
        #expect(controller.showsRecordingOverlay == false)

        await pollUntil { controller.showsRecordingOverlay }
        #expect(spy.began == 1)
        #expect(spy.accepted == 1, "panel delivery must not pulse a second time")

        controller.end()
    }

    @Test func voicePressShowsPanelAndFeedbackOnTouchDown() async {
        let recorder = FixtureRecording()
        recorder.waitsForManualStart = true
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))

        controller.begin(at: CGPoint(x: 200, y: 700),
                         acceptanceDelay: .zero,
                         hapticDelay: .zero)

        #expect(controller.showsRecordingOverlay)
        #expect(spy.accepted == 1)
        #expect(spy.began == 1)
        await waitUntil(recorder.startCount == 1)
        recorder.finishManualStart()
        await waitUntil(controller.phase == .recording)
        #expect(spy.began == 1)

        controller.end()
        #expect(!controller.showsRecordingOverlay)
    }

    @Test func fiveVoicePressesKeepHapticBeforePanelAndAlwaysUnwind() async {
        let recorder = FixtureRecording()
        recorder.waitsForManualStart = true
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0

        for turn in 1...5 {
            controller.begin(at: CGPoint(x: 200, y: 700),
                             acceptanceDelay: .milliseconds(20),
                             hapticDelay: .zero)
            #expect(spy.accepted == turn,
                    "turn \(turn): press haptic must fire on touch-down")
            #expect(spy.began == turn - 1,
                    "turn \(turn): panel must not gate the press haptic")

            await pollUntil { controller.showsRecordingOverlay }
            #expect(spy.began == turn,
                    "turn \(turn): panel callback must follow haptic exactly once")

            controller.end()
            #expect(!controller.showsRecordingOverlay,
                    "turn \(turn): release must close the panel")
            #expect(controller.phase == .idle,
                    "turn \(turn): release must leave the controller reusable")
        }
    }

    @Test func aHeldPressShowsThePanelOnce() async {
        let recorder = FixtureRecording()
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))
        controller.feedbackDelay = .milliseconds(40)
        controller.minDuration = 0

        controller.begin(at: CGPoint(x: 200, y: 700))
        // Poll instead of sleeping a fixed 90ms: on a loaded CI machine the
        // 40ms feedback timer can land late and the old assertion flaked.
        await pollUntil { controller.showsRecordingOverlay }
        #expect(controller.showsRecordingOverlay)
        #expect(spy.began == 1)

        controller.end()
        #expect(controller.showsRecordingOverlay == false, "the release takes it away")
    }

    /// Text has already passed ChatComposer's 120 ms hold before `begin`, so
    /// the panel and haptic appear immediately while the audio session keeps
    /// arming in the background.
    @Test func acceptedTextPressDoesNotWaitForAudioSessionReadiness() async {
        let recorder = FixtureRecording()
        recorder.waitsForManualStart = true
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))

        controller.begin(at: CGPoint(x: 200, y: 700),
                         acceptanceDelay: .zero)
        await waitUntil(recorder.startCount == 1)

        #expect(controller.phase == .preparing)
        #expect(controller.showsRecordingOverlay,
                "visible feedback must not wait for a slow audio session")
        #expect(spy.began == 1)

        recorder.finishManualStart()
        await waitUntil(controller.phase == .recording)
        #expect(controller.showsRecordingOverlay)
        #expect(spy.began == 1, "recorder readiness must not repeat the haptic")

        controller.end()
        #expect(!controller.showsRecordingOverlay)
        #expect(spy.began == 1)
    }

    /// Capture readiness alone is not enough for voice feedback; the voice
    /// button's hold window must also elapse. A long injected window makes
    /// this independent of scheduler timing.
    @Test func recorderReadinessAloneDoesNotBypassVoiceAcceptance() async {
        let recorder = FixtureRecording()
        recorder.waitsForManualStart = true
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))

        controller.begin(at: CGPoint(x: 200, y: 700),
                         acceptanceDelay: .seconds(5))
        await waitUntil(recorder.startCount == 1)
        recorder.finishManualStart()
        await waitUntil(controller.phase == .recording)

        #expect(!controller.showsRecordingOverlay,
                "capture alone must not bypass the voice acceptance hold")
        #expect(spy.began == 0)

        controller.end()
        #expect(!controller.showsRecordingOverlay)
        #expect(spy.began == 0)
    }

    /// A successful voice press still gets the panel and exactly one haptic
    /// once both the hold and recorder gates pass.
    @Test func successfulVoicePressShowsPanelAndOneHaptic() async {
        let recorder = FixtureRecording()
        recorder.waitsForManualStart = true
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))

        controller.begin(at: CGPoint(x: 200, y: 700),
                         acceptanceDelay: .milliseconds(40))
        await waitUntil(recorder.startCount == 1)
        recorder.finishManualStart()
        await waitUntil(controller.showsRecordingOverlay)

        #expect(controller.phase == .recording)
        #expect(spy.began == 1)

        controller.move(to: CGPoint(x: 200, y: 705))
        controller.end()
        #expect(!controller.showsRecordingOverlay)
        #expect(spy.began == 1, "one start haptic for one voice press")
    }

    /// Once the accepted press shows feedback, a later recorder failure must
    /// close the panel rather than leaving a false recording state visible.
    @Test func aFailedRecorderStartClosesVisibleFeedback() async {
        let recorder = FixtureRecording()
        recorder.waitsForManualStart = true
        recorder.startError = VoiceRecorderError.microphoneDenied
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))

        controller.begin(at: CGPoint(x: 200, y: 700),
                         acceptanceDelay: .zero)
        await waitUntil(recorder.startCount == 1)
        #expect(controller.showsRecordingOverlay)
        #expect(spy.began == 1)

        recorder.finishManualStart()
        await waitUntil(controller.error == .microphoneDenied)
        #expect(!controller.showsRecordingOverlay,
                "a failed recorder must retract the visible panel")
        #expect(spy.began == 1,
                "the accepted press has one start haptic; failure must not add another")
    }

    /// A slow audio start must not postpone feedback.
    @Test func aSlowStartDoesNotDelayFeedback() async {
        let recorder = FixtureRecording()
        recorder.startDelay = .milliseconds(150)
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))
        controller.feedbackDelay = .milliseconds(40)

        controller.begin(at: CGPoint(x: 200, y: 700))
        await waitUntil(controller.showsRecordingOverlay)
        #expect(controller.phase == .preparing)
        #expect(controller.showsRecordingOverlay,
                "the panel opens after acceptance, while audio is still arming")
        #expect(spy.accepted == 1)
        #expect(spy.began == 1)

        await waitUntil(controller.phase == .recording)
        #expect(controller.showsRecordingOverlay)
        #expect(spy.began == 1)
        controller.end()
    }

    /// The cancel cue waits for the recording feedback to be active. Returning
    /// to the send region does not replay the start haptic.
    @Test func cancelArmedRequiresActiveFeedbackAndDoesNotRepeatStartHaptic() async {
        let recorder = FixtureRecording()
        recorder.waitsForManualStart = true
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))

        controller.begin(at: CGPoint(x: 200, y: 700),
                         acceptanceDelay: .zero)
        await waitUntil(recorder.startCount == 1)
        recorder.finishManualStart()
        await waitUntil(controller.showsRecordingOverlay)
        await waitUntil(controller.phase == .recording)
        #expect(spy.began == 1)

        controller.move(to: CGPoint(x: 200, y: 590))
        #expect(controller.phase == .cancelPending)
        #expect(spy.cancels == 1, "entering the cancel region keeps its haptic")

        controller.move(to: CGPoint(x: 200, y: 650))
        #expect(controller.phase == .recording)
        #expect(spy.began == 1,
                "leaving the cancel region must not replay recordingBegan")
        #expect(spy.cancels == 1)
    }

    /// The two gates can open in either order, but the panel and haptic are
    /// one delivery: acceptance after a ready recorder and readiness after an
    /// accepted press both produce exactly one start haptic.
    @Test func exactlyOneStartHapticWhenBothFeedbackGatesOpen() async {
        let recorder = FixtureRecording()
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))

        controller.begin(at: CGPoint(x: 200, y: 700),
                         acceptanceDelay: .milliseconds(40))
        await waitUntil(controller.showsRecordingOverlay)
        #expect(spy.began == 1)

        // More drag activity in the start region cannot duplicate feedback.
        controller.move(to: CGPoint(x: 200, y: 705))
        #expect(spy.began == 1)
        controller.end()
        #expect(spy.began == 1)
    }

    /// A drag before the acceptance/recorder gates open records the cancel
    /// intent but does not add a cancel haptic to an interaction with no
    /// visible recording feedback yet.
    @Test func cancelRegionIsSilentBeforeFeedbackIsActive() async {
        let recorder = FixtureRecording()
        recorder.waitsForManualStart = true
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0

        controller.begin(at: CGPoint(x: 200, y: 700),
                         acceptanceDelay: .seconds(5))
        await waitUntil(recorder.startCount == 1)
        recorder.finishManualStart()
        await waitUntil(controller.phase == .recording)
        controller.move(to: CGPoint(x: 200, y: 590))

        #expect(controller.phase == .cancelPending)
        #expect(!controller.showsRecordingOverlay)
        #expect(spy.began == 0)
        #expect(spy.cancels == 0,
                "cancel feedback requires the recording panel to be active")
        controller.end()
        #expect(controller.phase == .idle)
    }

    @Test func aQuickTapIsSilentAndStillTooShort() async {
        let recorder = FixtureRecording()
        let spy = FeedbackSpy()
        let controller = VoiceInputController(recording: recorder,
                                              feedback: spy.feedback,
                                              meterInterval: .milliseconds(5))
        controller.feedbackDelay = .milliseconds(40)
        var finalized: (Data, String)?
        controller.onFinalized = { data, _ in finalized = (data, "m4a") }

        controller.begin(at: CGPoint(x: 200, y: 700))
        controller.end()
        try? await Task.sleep(for: .milliseconds(80))

        #expect(controller.showsRecordingOverlay == false)
        #expect(spy.began == 0)
        #expect(controller.error == .tooShort)
        #expect(finalized == nil)
    }
}
/// Poll a main-actor condition for up to ~1s instead of one fixed sleep.
/// Named `pollUntil` to avoid colliding with Swift Testing's `wait(for:)`.
@MainActor
private func pollUntil(timeout: Duration = .seconds(1), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Mutable wall clock the tests advance by hand.
@MainActor
final class ClockBox {
    private(set) var now = Date(timeIntervalSince1970: 1_700_000_000)
    func advance(seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}

@Suite("Press clock and hold threshold")
@MainActor
struct PressClockTests {
    /// The composer waits ~200ms before calling begin(), then a 500ms minimum
    /// was judged from begin() — so an ordinary 600ms press was reported as
    /// "too short". Passing the real touch time fixes it.
    @Test func aRealPressIsNotShortenedByTheHoldThreshold() async {
        let recorder = FixtureRecording()
        let clock = ClockBox()
        let controller = VoiceInputController(
            recording: recorder,
            meterInterval: .milliseconds(5),
            now: { clock.now }
        )
        controller.minDuration = 0.5
        var finalized = false
        controller.onFinalized = { _, _ in finalized = true }

        let fingerDown = clock.now
        clock.advance(seconds: 0.2)          // the composer's hold threshold
        controller.begin(at: CGPoint(x: 10, y: 10), startedAt: fingerDown)
        await pollUntil { controller.phase == .recording }
        clock.advance(seconds: 0.4)          // total press = 0.6s
        controller.end()

        #expect(finalized, "0.6s of real press must pass a 0.5s minimum")
        #expect(controller.error == nil)
    }

    @Test func aGenuineTapIsStillTooShort() async {
        let recorder = FixtureRecording()
        let clock = ClockBox()
        let controller = VoiceInputController(
            recording: recorder,
            meterInterval: .milliseconds(5),
            now: { clock.now }
        )
        controller.minDuration = 0.5
        var finalized = false
        controller.onFinalized = { _, _ in finalized = true }

        let fingerDown = clock.now
        clock.advance(seconds: 0.1)
        controller.begin(at: CGPoint(x: 10, y: 10), startedAt: fingerDown)
        await pollUntil { controller.phase == .recording }
        clock.advance(seconds: 0.1)          // total press = 0.2s
        controller.end()

        #expect(!finalized)
        #expect(controller.error == .tooShort)
    }
}

/// Acceptance-focused regressions for the live turn boundary.
@Suite("Voice live finish semantics")
@MainActor
struct VoiceLiveFinishSemanticsTests {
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

    @Test func recorderTailReachesTheLiveSessionBeforeFinish() async {
        let recorder = FixtureRecording()
        recorder.stopTail = Data("tail".utf8)
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.setVoiceModeActive(true)
        await waitUntil(controller.usingLiveStream || streaming.sessions.count == 1)

        controller.begin(at: .zero)
        await waitUntil(controller.usingLiveStream)
        let session = streaming.sessions[0]
        session.eventsOnFinish = [.final("tail reached")]
        session.endAfterFinish = true
        controller.end()

        await waitUntil(session.sentFrames == [Data("tail".utf8)])
        #expect(session.finishObservedFrames == [Data("tail".utf8)],
                "recorder.stop() tail must be sent before the finish frame")
    }

    @Test func finalWaitsForDoneInsteadOfCommittingAfter150Milliseconds() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.finalTimeout = .milliseconds(450)
        var accepted: [String] = []
        controller.onFinalizedText = { accepted.append($0) }
        controller.setVoiceModeActive(true)
        await waitUntil(controller.usingLiveStream || streaming.sessions.count == 1)
        controller.begin(at: .zero)
        await waitUntil(controller.usingLiveStream)

        let session = streaming.sessions[0]
        session.eventsOnFinish = [.final("first")]
        controller.end()
        try? await Task.sleep(for: .milliseconds(250))
        #expect(accepted.isEmpty, "a final alone must not commit after the old quiet window")

        session.emit(.final("second"))
        session.endStream()
        await waitUntil(!accepted.isEmpty)
        #expect(accepted == ["first second"])
    }

    @Test func staleRecorderStartCannotAdvanceACancelledThenRestartedTurn() async {
        let recorder = FixtureRecording()
        recorder.startDelay = .milliseconds(160)
        let controller = VoiceInputController(recording: recorder,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.begin(at: .zero)
        try? await Task.sleep(for: .milliseconds(20))
        controller.cancel()
        try? await Task.sleep(for: .milliseconds(10))
        recorder.startDelay = .zero
        controller.begin(at: .zero)
        await waitUntil(controller.phase == .recording)
        #expect(controller.error == nil)
        #expect(recorder.startCount == 2)
        #expect(recorder.cancelCount >= 1)
    }

    @Test func nonCooperativeOpenSettlesWithinTimeoutAndLateSessionIsClosed() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        streaming.openDelay = .milliseconds(250)
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.openTimeout = .milliseconds(40)
        controller.minDuration = 0
        controller.setVoiceModeActive(true)
        await waitUntil(controller.phase == .idle)
        await waitUntil(streaming.sessions.count == 1)
        await waitUntil(streaming.sessions[0].cancelled)
        #expect(streaming.sessions[0].cancelled)
    }

    @Test func cancelledPrewarmDoesNotApplyTheThirtySecondCooldown() async {
        let recorder = FixtureRecording()
        let streaming = FixtureStreamingService()
        streaming.openDelay = .milliseconds(80)
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.setVoiceModeActive(true)
        try? await Task.sleep(for: .milliseconds(10))
        controller.setVoiceModeActive(false)
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 2)
        #expect(streaming.openCount == 2,
                "teardown cancellation must not enter the failed-prewarm cooldown")
    }
}

@MainActor
private final class FixtureCredentialRefreshingService: LiveRecognitionService,
    LiveRecognitionCredentialRefreshing
{
    private(set) var sessions: [FixtureStreamingSession] = []
    private(set) var openCount = 0
    var credentialChanged = false

    func openSession() async throws -> any LiveRecognitionSession {
        openCount += 1
        let session = FixtureStreamingSession()
        sessions.append(session)
        return session
    }

    func refreshCredential() async -> Bool {
        let changed = credentialChanged
        credentialChanged = false
        return changed
    }
}

@Suite("Live credential invalidation")
@MainActor
struct LiveCredentialInvalidationTests {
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

    @Test func accountOrTokenSwitchInvalidatesThePrewarmedSession() async {
        let recorder = FixtureRecording()
        let streaming = FixtureCredentialRefreshingService()
        let controller = VoiceInputController(recording: recorder, streaming: streaming,
                                              meterInterval: .milliseconds(5))
        controller.minDuration = 0
        controller.setVoiceModeActive(true)
        await waitUntil(streaming.openCount == 1)
        await waitUntil(controller.phase == .idle)

        streaming.credentialChanged = true
        controller.begin(at: .zero)
        await waitUntil(streaming.openCount == 2)
        await waitUntil(controller.usingLiveStream)
        #expect(streaming.sessions[0].cancelled,
                "a socket opened for the old credential must not serve the new account")
        #expect(controller.usingLiveStream)
    }
}
