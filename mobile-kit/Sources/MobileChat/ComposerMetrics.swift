import Foundation

enum ComposerMode { case voice, text }

/// Pure layout policy for the multiline composer field, pinned by tests.
/// Placeholder visibility must use UIKit's immediate text presence while
/// editing. The binding is intentionally debounced and can still be empty after
/// the first visible character.
enum ComposerPlaceholderPolicy {
    static func shouldShow(hasVisibleText: Bool, draftIsEmpty: Bool) -> Bool {
        !hasVisibleText && draftIsEmpty
    }
}

/// Send availability and submission must use the text UIKit currently shows,
/// not only the debounced SwiftUI binding. Otherwise a visible prompt can have
/// a disabled Send button or a no-op Return for up to 200 ms.
enum ComposerSubmitPolicy {
    static func effectiveText(binding: String, liveText: String?) -> String {
        liveText ?? binding
    }

    static func submittedText(bindingText: String, liveText: String?) -> String? {
        let text = effectiveText(binding: bindingText, liveText: liveText)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return text
    }

    static func canSubmit(text: String,
                          bindingText: String,
                          liveText: String?,
                          hostCanSend: Bool,
                          isStreaming: Bool,
                          isBlocked: Bool = false) -> Bool {
        guard !isBlocked, !isStreaming,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        // Only override the host when its false value is explainable by the
        // known debounce race: UIKit has text while the binding is still empty.
        if hostCanSend { return true }
        return bindingText.isEmpty && !(liveText ?? "").isEmpty
    }
}

/// A focused UITextView owns the visible text, so a host write must arrive as an
/// explicit revision. Ordinary renders do not advance the revision and cannot
/// clobber the caret or an in-flight debounce.
enum ComposerExternalDraftPolicy {
    static func shouldPushExternalText(
        isFirstResponder: Bool,
        coordinatorRevision: Int,
        externalRevision: Int,
        text: String
    ) -> Bool {
        isFirstResponder && coordinatorRevision < externalRevision
    }

    static func cancelsPendingWrite(
        isFirstResponder: Bool,
        coordinatorRevision: Int,
        externalRevision: Int
    ) -> Bool {
        isFirstResponder && coordinatorRevision < externalRevision
    }
}

enum ComposerDraftRevisionPolicy {
    /// The binding change came from the host when it differs from the text
    /// UIKit already shows. The debounced binding write has the same value and
    /// therefore does not look external.
    static func isExternal(bindingText: String, liveText: String?) -> Bool {
        bindingText != liveText
    }
}

/// The batch path is the only batch draft writer. A completion applies only
/// while its generation is current; a stale completion cannot settle a newer
/// in-flight transcription or alter its draft.
struct BatchTranscriptionState: Equatable {
    private(set) var gate = TranscriptionGate()
    private(set) var isTranscribing = false

    mutating func begin() -> Int {
        isTranscribing = true
        return gate.begin()
    }

    mutating func finish(
        generation: Int,
        with result: ChatComposerTranscriptionResult
    ) -> ChatComposerTranscriptionResult? {
        guard gate.accepts(generation) else { return nil }
        isTranscribing = false
        return result
    }

    mutating func cancelAll() {
        gate.cancelAll()
        isTranscribing = false
    }
}

struct ComposerBatchTranscriptApplication: Equatable {
    let draft: String?
    let outcome: ChatComposerOutcome
}

enum ComposerBatchTranscriptPolicy {
    static func apply(
        _ result: ChatComposerTranscriptionResult,
        to draft: String
    ) -> ComposerBatchTranscriptApplication {
        switch result {
        case .transcribed(let transcript):
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return ComposerBatchTranscriptApplication(draft: nil, outcome: .empty)
            }
            return ComposerBatchTranscriptApplication(
                draft: VoiceTranscriptInserter.insert(trimmed, into: draft),
                outcome: .transcribed
            )
        case .empty:
            return ComposerBatchTranscriptApplication(draft: nil, outcome: .empty)
        case .failed:
            return ComposerBatchTranscriptApplication(draft: nil, outcome: .failed)
        case .cancelled:
            return ComposerBatchTranscriptApplication(draft: nil, outcome: .cancelled)
        }
    }
}

public enum ComposerFieldMetrics {
    public static let maxVisibleLines = 5

    public static func shouldScroll(fittingHeight: CGFloat, lineHeight: CGFloat) -> Bool {
        guard lineHeight > 0 else { return false }
        return fittingHeight > lineHeight * CGFloat(maxVisibleLines)
    }

    public static func maxVisibleHeight(lineHeight: CGFloat) -> CGFloat {
        lineHeight * CGFloat(maxVisibleLines)
    }
}

/// The mode a composer lands in after a voice outcome.
enum ComposerModeDecision {
    static func mode(after outcome: ChatComposerOutcome,
                     current: ComposerMode) -> ComposerMode {
        switch outcome {
        case .transcribed: return .text
        case .empty, .failed, .cancelled: return current
        }
    }
}

/// Whether a press on the composer field should give it keyboard focus.
///
/// Extracted from ChatComposer so the rule is testable. The SwiftUI drag
/// gesture that implements press-to-talk sits above the UIKit text view, so the
/// text view never sees a tap itself - this decision is the only thing that
/// focuses it, and if it is wrong the user cannot type at all.
public enum ComposerFocusPolicy {
    public static func shouldFocus(pressIsRecording: Bool, pressDuration: TimeInterval) -> Bool {
        !pressIsRecording && pressDuration < 0.5
    }
}
