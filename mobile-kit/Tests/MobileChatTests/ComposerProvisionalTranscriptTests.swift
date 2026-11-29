import Testing
@testable import MobileChat

@Suite("Editable voice preview")
struct ComposerProvisionalTranscriptTests {
    @Test func releaseInsertsIntoTheExistingDraftAndFinalReplacesOnlyThePreview() {
        var state = ComposerProvisionalTranscript()
        state.beginTurn()
        let preview = state.insertPreview("wor", into: "typed")
        #expect(preview == "typed wor")
        let result = state.finish(.transcribed("words"), currentDraft: preview!)
        #expect(result.draft == "typed words")
        #expect(result.outcome == .transcribed)
    }

    @Test func userEditPreventsLateFinalEvenAfterEditingBack() {
        var state = ComposerProvisionalTranscript()
        state.beginTurn()
        let preview = state.insertPreview("初稿", into: "原文")!
        state.noteEdit("原文初稿！")
        state.noteEdit(preview)
        #expect(state.finish(.transcribed("终稿"), currentDraft: preview).draft == nil)
    }

    @Test func sendOrLeavingTheComposerInvalidatesThePendingTurn() {
        var state = ComposerProvisionalTranscript()
        state.beginTurn()
        _ = state.insertPreview("preview", into: "")
        state.cancel()
        #expect(state.finish(.transcribed("late"), currentDraft: "").draft == nil)
    }

    @Test func noLivePreviewUsesTheFinalOrBatchText() {
        var state = ComposerProvisionalTranscript()
        state.beginTurn()
        #expect(state.finish(.transcribed("语音"), currentDraft: "手打").draft == "手打语音")
        state.beginTurn()
        #expect(state.finish(.transcribed("batch"), currentDraft: "typed").draft == "typed batch")
    }

    @Test func batchFallbackReplacesTheUntouchedLivePreview() {
        var state = ComposerProvisionalTranscript()
        state.beginTurn()
        let preview = state.insertPreview("hel", into: "typed")!
        #expect(state.finish(.transcribed("hello"), currentDraft: preview).draft == "typed hello")
    }

    @Test func failedRecognitionLeavesTheEditablePreviewInPlace() {
        var state = ComposerProvisionalTranscript()
        state.beginTurn()
        let preview = state.insertPreview("听到的字", into: "")!
        #expect(state.finish(.failed, currentDraft: preview).draft == nil)
        #expect(state.finish(.transcribed("late"), currentDraft: preview).draft == nil)
    }

    @Test func newTurnCannotReplaceAnEarlierPreview() {
        var state = ComposerProvisionalTranscript()
        state.beginTurn()
        let first = state.insertPreview("first", into: "")!
        state.beginTurn()
        let second = state.insertPreview("second", into: first)!
        #expect(state.finish(.transcribed("final"), currentDraft: second).draft == "first final")
    }
}
