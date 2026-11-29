import CoreGraphics
import Testing
@testable import MobileChat

@Suite("ComposerFieldMetrics")
struct ComposerFieldMetricsTests {
    @Test func fiveLinesFitWithoutScrolling() {
        #expect(!ComposerFieldMetrics.shouldScroll(fittingHeight: 100, lineHeight: 20))
    }

    @Test func longerDraftsScrollInsteadOfClipping() {
        #expect(ComposerFieldMetrics.shouldScroll(fittingHeight: 101, lineHeight: 20))
        #expect(ComposerFieldMetrics.maxVisibleHeight(lineHeight: 20) == 100)
    }
}

@Suite("Composer placeholder policy")
struct ComposerPlaceholderPolicyTests {
    @Test func placeholderCannotRenderWhileVisibleTextExists() {
        #expect(!ComposerPlaceholderPolicy.shouldShow(hasVisibleText: true, draftIsEmpty: true))
        #expect(!ComposerPlaceholderPolicy.shouldShow(hasVisibleText: false, draftIsEmpty: false))
        #expect(ComposerPlaceholderPolicy.shouldShow(hasVisibleText: false, draftIsEmpty: true))
    }
}

@Suite("Composer external draft revision")
struct ComposerExternalDraftPolicyTests {
    @Test func aFocusedExternalUpdatePushesOnceAndCancelsThePendingWrite() {
        #expect(ComposerExternalDraftPolicy.shouldPushExternalText(
            isFirstResponder: true,
            coordinatorRevision: 3,
            externalRevision: 4,
            text: "host update"))
        #expect(ComposerExternalDraftPolicy.cancelsPendingWrite(
            isFirstResponder: true,
            coordinatorRevision: 3,
            externalRevision: 4))
        #expect(!ComposerExternalDraftPolicy.shouldPushExternalText(
            isFirstResponder: true,
            coordinatorRevision: 4,
            externalRevision: 4,
            text: "host update"))
    }

    @Test func anUnfocusedUpdateUsesTheNormalBindingPath() {
        #expect(!ComposerExternalDraftPolicy.shouldPushExternalText(
            isFirstResponder: false,
            coordinatorRevision: 3,
            externalRevision: 4,
            text: "host update"))
    }

    @Test func onlyAValueDifferentFromUIKitLiveTextIsExternal() {
        #expect(ComposerDraftRevisionPolicy.isExternal(bindingText: "host update",
                                                      liveText: "typed"))
        #expect(!ComposerDraftRevisionPolicy.isExternal(bindingText: "typed",
                                                       liveText: "typed"))
        #expect(ComposerDraftRevisionPolicy.isExternal(bindingText: "", liveText: nil))
    }
}

@Suite("Composer submit freshness")
struct ComposerSubmitPolicyTests {
    @Test func anExplicitBlockWinsOverTheLiveTextDebounceException() {
        for binding in ["", "hello"] {
            for hostCanSend in [false, true] {
                #expect(!ComposerSubmitPolicy.canSubmit(
                    text: "hello", bindingText: binding, liveText: "hello",
                    hostCanSend: hostCanSend, isStreaming: false, isBlocked: true))
            }
        }
    }

    @Test func visibleLiveTextWinsOverADelayedEmptyBinding() {
        #expect(ComposerSubmitPolicy.effectiveText(binding: "", liveText: "hello") == "hello")
        #expect(ComposerSubmitPolicy.canSubmit(
            text: "hello", bindingText: "", liveText: "hello",
            hostCanSend: false, isStreaming: false))
    }

    @Test func whitespaceAndStreamingCannotSubmit() {
        #expect(!ComposerSubmitPolicy.canSubmit(
            text: " \n", bindingText: " \n", liveText: " \n",
            hostCanSend: true, isStreaming: false))
        #expect(!ComposerSubmitPolicy.canSubmit(
            text: "hello", bindingText: "hello", liveText: "hello",
            hostCanSend: false, isStreaming: false))
        #expect(!ComposerSubmitPolicy.canSubmit(
            text: "hello", bindingText: "hello", liveText: "hello",
            hostCanSend: true, isStreaming: true))
    }

    @Test func fastReturnCapturesTheExactVisibleText() {
        #expect(ComposerSubmitPolicy.submittedText(bindingText: "", liveText: "fast return")
                == "fast return")
        #expect(ComposerSubmitPolicy.submittedText(bindingText: "older", liveText: "")
                == nil)
        #expect(ComposerSubmitPolicy.submittedText(bindingText: "", liveText: "  \n") == nil)
        #expect(ComposerSubmitPolicy.submittedText(bindingText: "", liveText: "  exact  ")
                == "  exact  ")
    }

    @Test func rapidTypingUsesTheLatestUIKitSnapshotVerbatim() {
        let typed = "The quick brown fox jumps."
        #expect(ComposerSubmitPolicy.submittedText(bindingText: "The quick", liveText: typed)
                == typed)

        var visible = ""
        for character in typed {
            visible.append(character)
            #expect(ComposerSubmitPolicy.submittedText(
                bindingText: "",
                liveText: visible
            ) == visible)
        }
    }
}

@Suite("Batch transcription contract")
struct BatchTranscriptionContractTests {
    @Test func aDelayedOlderBatchResultCannotClearTheNewerRequest() {
        var state = BatchTranscriptionState()
        let firstGeneration = state.begin()
        let secondGeneration = state.begin()

        #expect(firstGeneration != secondGeneration)
        let staleResult = state.finish(
            generation: firstGeneration,
            with: .transcribed("stale")
        )
        #expect(staleResult == nil)
        #expect(state.isTranscribing)
        #expect(state.finish(generation: secondGeneration, with: .transcribed("fresh"))
                == .transcribed("fresh"))
        #expect(!state.isTranscribing)
    }

    @Test func cancelledBatchIsNotAppliedWhenItEventuallyReturns() {
        var state = BatchTranscriptionState()
        let generation = state.begin()
        state.cancelAll()
        #expect(state.finish(generation: generation, with: .transcribed("late")) == nil)
        #expect(!state.isTranscribing)
    }

    @Test func acceptedTranscriptAppendsWithTheExistingInsertionRule() {
        let result = ComposerBatchTranscriptPolicy.apply(.transcribed("spoken"), to: "typed")
        #expect(result.draft == "typed spoken")
        #expect(result.outcome == .transcribed)
    }

    @Test func emptyAndFailedResultsNeverWriteADraft() {
        #expect(ComposerBatchTranscriptPolicy.apply(.empty, to: "typed").draft == nil)
        #expect(ComposerBatchTranscriptPolicy.apply(.failed, to: "typed").draft == nil)
        #expect(ComposerBatchTranscriptPolicy.apply(.cancelled, to: "typed").draft == nil)
        #expect(ComposerBatchTranscriptPolicy.apply(.transcribed("  \n"), to: "typed").outcome
                == .empty)
    }
}

@Suite("ComposerModeDecision")
struct ComposerModeDecisionTests {
    @Test func aTranscriptLandsInTextMode() {
        #expect(ComposerModeDecision.mode(after: .transcribed, current: .voice) == .text)
    }

    @Test func failuresKeepTheCurrentMode() {
        #expect(ComposerModeDecision.mode(after: .failed, current: .voice) == .voice)
        #expect(ComposerModeDecision.mode(after: .cancelled, current: .voice) == .voice)
    }
}

@Suite("ChatComposerTheme defaults")
struct ChatComposerThemeDefaultsTests {
    @Test func unsetOverridesKeepTheOriginalLook() {
        // Hosts that do not opt in must see exactly the previous values.
        let theme = ChatComposerTheme.standard
        #expect(theme.cornerRadius == nil)
        #expect(theme.font == nil)
        #expect(theme.circleSize == nil)
        #expect(theme.resolvedCornerRadius == 24)
        #expect(theme.resolvedCircleSize == 44)
    }

    @Test func aHostCanOverrideShapeAndTypeface() {
        let theme = ChatComposerTheme(
            accent: .red,
            background: .white,
            secondaryBackground: .gray,
            cornerRadius: 18,
            font: { size, weight in .system(size: size, weight: weight, design: .serif) },
            circleSize: 40
        )
        #expect(theme.resolvedCornerRadius == 18)
        #expect(theme.resolvedCircleSize == 40)
    }

    @Test func textFallsBackToSystemWhenNoFontSupplied() {
        // Exercising text() must not crash without a font provider.
        _ = ChatComposerTheme.standard.text(15, .regular)
    }
}

@Suite("ChatComposerTheme container band")
struct ChatComposerContainerTests {
    @Test func hostsKeepTheirBandByDefault() {
        // Lodestar and PiMath never opt in, so their composer must keep the
        // full-width fill it has always had.
        #expect(ChatComposerTheme.standard.hidesContainerBackground == false)
    }

    @Test func aHostCanAskForNoBand() {
        // Poster It floats its composer over the conversation; a second fill
        // behind it read as a separate tray.
        let theme = ChatComposerTheme(
            accent: .red, background: .white, secondaryBackground: .gray,
            hidesContainerBackground: true
        )
        #expect(theme.hidesContainerBackground == true)
    }
}

@Suite("Composer hold policy")
struct ComposerHoldPolicyTests {
    @Test func textWaitsTheFullHoldBeforeStartingVoice() {
        #expect(ComposerHoldPolicy.threshold == .milliseconds(60))
        #expect(ComposerHoldPolicy.startDelay(for: .text) == .milliseconds(60))
    }

    @Test func voiceStartsCaptureAndFeedbackImmediately() {
        #expect(ComposerHoldPolicy.startDelay(for: .voice) == .zero)
        #expect(ComposerHoldPolicy.acceptanceDelay(for: .voice) == .zero)
    }

    @Test func textHasAlreadyAcceptedThePressWhenBeginIsCalled() {
        #expect(ComposerHoldPolicy.acceptanceDelay(for: .text) == .zero)
    }
}

@Suite("Composer focus policy")
struct ComposerFocusPolicyTests {
    /// A short press on the field must hand focus to it. The SwiftUI gesture
    /// that implements press-to-talk sits above the UIKit text view, so the
    /// text view never receives the touch itself and this rule is the only
    /// thing that focuses it.
    @Test func aShortPressFocusesTheField() {
        #expect(ComposerFocusPolicy.shouldFocus(
            pressIsRecording: false, pressDuration: 0.1
        ))
    }

    @Test func aLongPressDoesNotFocusTheField() {
        #expect(!ComposerFocusPolicy.shouldFocus(
            pressIsRecording: false, pressDuration: 0.8
        ))
    }

    @Test func aRecordingPressDoesNotFocusTheField() {
        #expect(!ComposerFocusPolicy.shouldFocus(
            pressIsRecording: true, pressDuration: 0.1
        ))
    }
}
