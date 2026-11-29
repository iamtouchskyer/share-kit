import AVFoundation
import Foundation
import Observation
import MobileCore

/// Why a recording could not even begin, or produced nothing usable.
public enum VoiceRecorderError: Error, Equatable {
    case microphoneDenied
    case cannotStart
}

/// What counts as an utterance, and how it is packed for the batch route.
///
/// Deliberately outside the platform conditional below: the recorder itself is
/// iOS-only and the host Mac builds a stub, so this rule could not be tested
/// at all where the bug actually was. stop() used to read the captured buffer
/// *after* teardown() had cleared it, which made every batch press - and every
/// live failure that fell back to the kept WAV - arrive as "too short" with no
/// audio, while the controller's tests kept passing against a fake recorder.
enum CaptureAudio {
    /// Above a WAV header's worth of frames, or there is nothing to transcribe.
    static let minimumBytes = 320

    static func wavPayload(from utterance: Data) -> Data? {
        guard utterance.count > minimumBytes else { return nil }
        return wav(from: utterance)
    }

    /// RIFF/WAVE container for 16 kHz mono PCM16 - what the batch route
    /// accepts when the live session has to be abandoned.
    static func wav(from pcm: Data) -> Data {
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 1
        let bits: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bits / 8)
        let blockAlign = channels * (bits / 8)
        var header = Data()
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
        func append(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
        header.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(pcm.count + 36))
        header.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(channels)
        append(sampleRate)
        append(byteRate)
        append(blockAlign)
        append(bits)
        header.append(contentsOf: Array("data".utf8))
        append(UInt32(pcm.count))
        var out = header
        out.append(pcm)
        return out
    }
}

struct PCMFrameChunker {
    static let frameBytes = 3200
    private var pending = Data()

    mutating func append(_ pcm: Data) -> [Data] {
        pending.append(pcm)
        var frames: [Data] = []
        while pending.count >= Self.frameBytes {
            frames.append(Data(pending.prefix(Self.frameBytes)))
            pending.removeFirst(Self.frameBytes)
        }
        return frames
    }

    /// The final sub-frame bytes. Dropping them truncates the last syllable.
    mutating func drain() -> Data? {
        guard !pending.isEmpty else { return nil }
        let tail = pending
        pending = Data()
        return tail
    }
}

#if os(iOS)
/// Press-to-talk capture. The microphone runs through AVAudioEngine so the
/// recognizer can be fed while the person is still speaking: 16 kHz mono
/// PCM16 frames of ~100 ms leave the recorder as they are captured.
///
/// The same capture is kept in memory as the whole utterance, and stop()
/// wraps it in a WAV container. That is what makes the fallback honest: a
/// press whose live session failed (or died mid-way) can still go through the
/// batch route without asking the person to speak again. Sixty seconds of
/// 16 kHz mono PCM16 is under 2 MB, so the buffer costs nothing.
///
/// Amplitude for the waveform is computed from the same frames — one capture
/// path, one meter, nothing to drift apart.
@MainActor
@Observable
public final class VoiceRecorder: VoiceCaptureService {
    /// A composer turn rarely needs more; the ceiling also bounds upload
    /// size without a second limit to reason about.
    public static let maxDuration: TimeInterval = 60
    /// One recognizer frame: 100 ms of 16 kHz mono PCM16.
    static let frameBytes = PCMFrameChunker.frameBytes

    public private(set) var isRecording = false
    /// Seconds since start; the controller renders and enforces it.
    public private(set) var elapsed: TimeInterval = 0
    /// Normalized 0...1 input amplitude, refreshed with every captured frame.
    public private(set) var level: Double = 0
    /// ~100 ms PCM16 frames, as captured.
    public var onFrame: ((Data) -> Void)?

    private let engine = AVAudioEngine()
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1,
        interleaved: true
    )
    private var converter: AVAudioConverter?
    private var forwarder: TapForwarder?
    private var tapInstalled = false
    private var captured = Data()
    private var chunker = PCMFrameChunker()
    private var startedAt: Date?
    // Tokens live in a box off the actor: deinit reads an immutable reference
    // to it instead of actor-isolated state, which is what keeps deinit free
    // of isolation checks.
    private let interruptionTokens = NotificationTokenBox()

    public init() {
        let observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            // Unpack the Notification on the queue thread: it is not Sendable,
            // and only the interruption kind crosses the actor boundary.
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init) == .began
            MainActor.assumeIsolated {
                guard began else { return }
                // A phone call or similar takes the session: discard the
                // capture rather than finalize a broken buffer. The controller
                // notices isRecording going false and unwinds its state.
                self?.cancel()
            }
        }
        interruptionTokens.append(observer)
    }

    deinit {
        interruptionTokens.removeAll()
    }

    public func start() async throws {
        guard !isRecording else { return }
        guard await Self.hasMicrophonePermission() else {
            throw VoiceRecorderError.microphoneDenied
        }
        guard let targetFormat else {
            throw VoiceRecorderError.cannotStart
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [])
        try session.setActive(true, options: [])

        captured = Data()
        chunker = PCMFrameChunker()
        level = 0
        elapsed = 0
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0 else {
            throw VoiceRecorderError.cannotStart
        }
        guard let converter = AVAudioConverter(from: inputFormat,
                                              to: targetFormat) else {
            throw VoiceRecorderError.cannotStart
        }
        self.converter = converter
        // The tap runs on an audio queue, and a closure written inside this
        // actor-isolated method would inherit that isolation — which the
        // runtime then asserts, crashing on the audio thread. So the tap is
        // handed to a deliberately nonisolated forwarder: it converts on the
        // audio queue and hops the bytes back here to be folded in.
        let forwarder = TapForwarder(converter: converter, target: targetFormat) {
            [weak self] pcm in
            Task { @MainActor in self?.ingest(pcm) }
        }
        self.forwarder = forwarder
        input.installTap(onBus: 0, bufferSize: 3200, format: inputFormat,
                         block: forwarder.handle)
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            removeTapIfInstalled()
            self.converter = nil
            throw VoiceRecorderError.cannotStart
        }
        startedAt = Date()
        isRecording = true
    }

    /// Stops and returns the whole utterance as WAV, or nil when nothing
    /// usable was captured.
    public func stop() -> (audio: Data, format: String)? {
        guard isRecording else { return nil }
        // Flush the sub-frame tail before teardown: the last syllable often
        // lives in the final <100 ms and used to be dropped.
        if let onFrame, let tail = chunker.drain() {
            onFrame(tail)
        }
        // Snapshot before teardown. teardown() clears the buffer, so reading
        // the utterance after it always saw an empty one: every press on the
        // batch route - and every live failure that falls back to the kept
        // WAV - came back as "too short" with no audio at all. The
        // controller's tests use a fake recorder, which is why nothing
        // caught it.
        let utterance = captured
        teardown()
        guard let audio = CaptureAudio.wavPayload(from: utterance) else { return nil }
        return (audio, "wav")
    }

    public func cancel() {
        guard isRecording else { return }
        teardown()
    }

    private func teardown() {
        if engine.isRunning {
            engine.stop()
        }
        removeTapIfInstalled()
        converter = nil
        forwarder = nil
        isRecording = false
        startedAt = nil
        level = 0
        captured = Data()
        chunker = PCMFrameChunker()
    }

    /// One converted frame from the audio thread, folded into the utterance,
    /// the meter and the recognizer's frame stream.
    private func ingest(_ pcm: Data) {
        guard isRecording else { return }
        captured.append(pcm)
        if let startedAt {
            elapsed = Date().timeIntervalSince(startedAt)
        }
        level = Self.amplitude(of: pcm)
        for frame in chunker.append(pcm) {
            onFrame?(frame)
        }
        // The ceiling finalizes the same way a finger release would; the
        // controller's meter loop watches elapsed for it.
    }

    /// RMS of the frame mapped to 0...1. Spoken input sits well below full
    /// scale, so the curve is deliberately generous; the waveform then has
    /// something to draw at normal speaking volume.
    static func amplitude(of pcm: Data) -> Double {
        let samples = pcm.count / 2
        guard samples > 0 else { return 0 }
        var sum = 0.0
        pcm.withUnsafeBytes { raw in
            let values = raw.bindMemory(to: Int16.self)
            for value in values {
                let normalized = Double(value) / 32768.0
                sum += normalized * normalized
            }
        }
        let rms = (sum / Double(samples)).squareRoot()
        return min(1, max(0, rms * 6))
    }

    /// Lives on the audio queue. Every member is nonisolated on purpose: the
    /// isolation check that protects actor state would otherwise trap here.
    private final class TapForwarder: @unchecked Sendable {
        private let converter: AVAudioConverter
        private let target: AVAudioFormat
        private let deliver: @Sendable (Data) -> Void

        init(converter: AVAudioConverter, target: AVAudioFormat,
             deliver: @escaping @Sendable (Data) -> Void) {
            self.converter = converter
            self.target = target
            self.deliver = deliver
        }

        func handle(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
            guard let pcm = VoiceRecorder.convert(buffer, using: converter,
                                                  to: target),
                  !pcm.isEmpty else { return }
            deliver(pcm)
        }
    }

    /// Removing a tap that was never installed traps inside AVFoundation, so
    /// the removal is tracked rather than assumed.
    private func removeTapIfInstalled() {
        guard tapInstalled else { return }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    /// Converts one tap buffer into the recognizer's format. Nonisolated and
    /// pure: it is called from the audio queue, where touching actor state
    /// would trap.
    nonisolated private static func convert(_ buffer: AVAudioPCMBuffer,
                                            using converter: AVAudioConverter,
                                            to target: AVAudioFormat) -> Data? {
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target,
                                           frameCapacity: capacity) else {
            return nil
        }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = output.int16ChannelData?[0] else {
            return nil
        }
        return Data(bytes: channel, count: Int(output.frameLength) * 2)
    }


    private static func hasMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}
#else
/// macOS stub: the package builds on the host Mac for view-model tests,
/// where recording is meaningless. The composer never reaches start() there.
@MainActor
@Observable
public final class VoiceRecorder: VoiceCaptureService {
    public static let maxDuration: TimeInterval = 60
    public private(set) var isRecording = false
    public private(set) var elapsed: TimeInterval = 0
    public private(set) var level: Double = 0
    public var onFrame: ((Data) -> Void)?
    public init() {}
    public func start() async throws { throw VoiceRecorderError.cannotStart }
    public func stop() -> (audio: Data, format: String)? { nil }
    public func cancel() {}
}
#endif