import Foundation
import Testing
@testable import MobileChat

/// The bubble's state semantics.
///
/// `state` is the single source of truth for what the bubble shows besides
/// the text, so the mapping is pure and pinned here without a UI harness.
/// Equality is what the apps' model-mapping code leans on when it builds
/// `ChatBubbleMessage` values from richer app models.
@Suite("ChatBubbleMessage")
struct ChatBubbleMessageTests {

    private func message(state: ChatBubbleMessage.State) -> ChatBubbleMessage {
        ChatBubbleMessage(id: "m1", text: "Hello", isFromUser: false, state: state)
    }

    @Test func liveStatesShowNoFooter() {
        #expect(message(state: .sent).footer == .none)
        #expect(message(state: .streaming).footer == .none)
    }

    @Test func savedMapsToTheSavedBadge() {
        #expect(message(state: .saved).footer == .savedBadge)
    }

    @Test func interruptedKeepsItsReason() {
        #expect(message(state: .interrupted(reason: .stopped)).footer == .interrupted(reason: .stopped))
        #expect(message(state: .interrupted(reason: .connectionLost)).footer == .interrupted(reason: .connectionLost))
        #expect(message(state: .interrupted(reason: .sendFailed)).footer == .interrupted(reason: .sendFailed))
    }

    @Test func historyIncompleteMapsToTheIncompleteHint() {
        #expect(message(state: .historyIncomplete).footer == .historyIncomplete)
    }

    @Test func messagesWithTheSameFieldsAreEqual() {
        let explicit = ChatBubbleMessage(id: "m1", text: "Hi", isFromUser: true,
                                         state: .sent, images: [])
        let defaulted = ChatBubbleMessage(id: "m1", text: "Hi", isFromUser: true, state: .sent)
        #expect(explicit == defaulted)
    }

    @Test func anyDifferingFieldBreaksEquality() {
        let base = ChatBubbleMessage(id: "m1", text: "Hi", isFromUser: true, state: .sent)
        let image = URL(string: "https://example.com/a.png")!
        #expect(base != ChatBubbleMessage(id: "m2", text: "Hi", isFromUser: true, state: .sent))
        #expect(base != ChatBubbleMessage(id: "m1", text: "Hi!", isFromUser: true, state: .sent))
        #expect(base != ChatBubbleMessage(id: "m1", text: "Hi", isFromUser: false, state: .sent))
        #expect(base != ChatBubbleMessage(id: "m1", text: "Hi", isFromUser: true, state: .saved))
        #expect(base != ChatBubbleMessage(id: "m1", text: "Hi", isFromUser: true, state: .sent, images: [image]))
    }

    @Test func interruptedStatesDifferByReason() {
        let stopped = message(state: .interrupted(reason: .stopped))
        let sendFailed = message(state: .interrupted(reason: .sendFailed))
        #expect(stopped != sendFailed)
        #expect(stopped.state == .interrupted(reason: .stopped))
    }

    @Test func englishCopyCoversEveryReason() {
        let reasons: [ChatBubbleMessage.State.InterruptionReason] = [.stopped, .connectionLost, .sendFailed]
        for reason in reasons {
            #expect(!ChatBubbleStrings.english.interrupted(reason).isEmpty)
        }
    }
}
