import Foundation

/// One event from a live recognition session, in order.
public enum LiveRecognitionEvent: Equatable, Sendable {
    case partial(String)
    case final(String)
}

/// A live (duplex) recognition session: audio frames in, transcript events
/// out. Opened before the person presses — the provider handshake costs about
/// a second, and paying it on press would delay the first words — then fed
/// ~100 ms PCM frames while they speak. 'finish' ends the utterance and asks
/// for the final sentence; 'cancel' drops everything and never asks for one.
@MainActor
public protocol LiveRecognitionSession: AnyObject {
    /// Partial and final sentences, in order. Finishes when the session ends.
    var events: AsyncStream<LiveRecognitionEvent> { get }
    func send(audio: Data) async
    /// Ends the utterance and asks for the final sentence. The timeout is
    /// supplied by the caller so the controller watchdog and the transport
    /// cannot drift apart.
    func finish(timeout: Duration) async
    /// Drops the session without asking for a final: nothing is transcribed.
    func cancel() async
}

/// Opens live recognition sessions. Throwing from 'openSession' is the
/// fallback signal: the caller transcribes that press through the batch route
/// instead, so a bad socket costs one slow transcript rather than the feature.
@MainActor
public protocol LiveRecognitionService: AnyObject {
    func openSession() async throws -> any LiveRecognitionSession
}

/// Microphone recording for press-to-talk. One session at a time: begin
/// arms the recorder (permission + audio session happen here), stop
/// finalizes and returns the encoded audio, cancel discards it. 'level' is
/// a normalized 0...1 input amplitude for waveform rendering; 'isRecording'
/// flips false when the system interrupts the session mid-recording.
///
/// 'onFrame' carries ~100 ms PCM16 frames as they are captured: the live
/// recognizer consumes them while the person speaks. The recorder keeps the
/// whole utterance as well, so a press whose live session fails can still be
/// transcribed through the batch route.
@MainActor
public protocol VoiceCaptureService: AnyObject {
    var level: Double { get }
    var elapsed: TimeInterval { get }
    var isRecording: Bool { get }
    var onFrame: ((Data) -> Void)? { get set }
    func start() async throws
    func stop() -> (audio: Data, format: String)?
    func cancel()
}
/// The haptics a press-to-talk interaction asks for, as values rather than
/// calls into one app's feedback type.
///
/// The controller used to call DashboardHaptics directly, which is the only
/// reason the recording state machine could not be shared. Each app passes its
/// own implementation; the default is silent so tests and previews need none.
public struct VoiceFeedback: Sendable {
    public var prepare: @MainActor @Sendable () -> Void
    public var pressAccepted: @MainActor @Sendable () -> Void
    public var recordingBegan: @MainActor @Sendable () -> Void
    public var cancelArmed: @MainActor @Sendable () -> Void

    public init(prepare: @escaping @MainActor @Sendable () -> Void,
                pressAccepted: @escaping @MainActor @Sendable () -> Void = {},
                recordingBegan: @escaping @MainActor @Sendable () -> Void,
                cancelArmed: @escaping @MainActor @Sendable () -> Void) {
        self.prepare = prepare
        self.pressAccepted = pressAccepted
        self.recordingBegan = recordingBegan
        self.cancelArmed = cancelArmed
    }

    public static let none = VoiceFeedback(prepare: {}, pressAccepted: {},
                                           recordingBegan: {}, cancelArmed: {})
}

/// The copy the recording panel needs, injected instead of read from one app's
/// language store.
public struct VoiceStrings: Sendable {
    public let releaseToCancel: String
    public let releaseToSendMoveUpToCancel: String

    public init(releaseToCancel: String, releaseToSendMoveUpToCancel: String) {
        self.releaseToCancel = releaseToCancel
        self.releaseToSendMoveUpToCancel = releaseToSendMoveUpToCancel
    }
}