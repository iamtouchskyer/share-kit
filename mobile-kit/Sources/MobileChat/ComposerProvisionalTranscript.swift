import Foundation
import MobileCore

/// Owns the editable text inserted at release until this voice turn settles.
struct ComposerProvisionalTranscript {
    private var originalDraft: String?
    private var insertedDraft: String?
    private var wasEdited = false
    private var active = false

    mutating func beginTurn() {
        originalDraft = nil
        insertedDraft = nil
        wasEdited = false
        active = true
    }

    mutating func insertPreview(_ preview: String, into draft: String) -> String? {
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !trimmed.isEmpty else { return nil }
        originalDraft = draft
        insertedDraft = VoiceTranscriptInserter.insert(trimmed, into: draft)
        return insertedDraft
    }

    mutating func noteEdit(_ text: String) {
        if let insertedDraft, text != insertedDraft { wasEdited = true }
    }

    mutating func finish(
        _ result: ChatComposerTranscriptionResult,
        currentDraft: String
    ) -> ComposerBatchTranscriptApplication {
        guard active else {
            return ComposerBatchTranscriptApplication(draft: nil, outcome: .cancelled)
        }
        active = false
        let base = originalDraft ?? currentDraft
        let application = ComposerBatchTranscriptPolicy.apply(result, to: base)
        guard insertedDraft != nil else { return application }
        guard !wasEdited, insertedDraft == currentDraft else {
            return ComposerBatchTranscriptApplication(draft: nil, outcome: application.outcome)
        }
        return application
    }

    mutating func cancel() {
        active = false
    }
}
