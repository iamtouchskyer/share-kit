import Testing
@testable import MobileChat

@Suite("VoiceTranscriptInserter")
struct VoiceTranscriptInserterTests {
    @Test func latinTailsGetASpace() {
        #expect(VoiceTranscriptInserter.insert("function", into: "quadratic") == "quadratic function")
    }

    @Test func cjkJoinsWithoutSpaces() {
        #expect(VoiceTranscriptInserter.insert("二次函数", into: "学习") == "学习二次函数")
    }

    @Test func emptyTranscriptLeavesTheDraftAlone() {
        #expect(VoiceTranscriptInserter.insert("   ", into: "kept") == "kept")
    }
}
    @Test func joinsASentenceListWithTheSameRule() {
        #expect(VoiceTranscriptInserter.join(["二次函数", "is", "parabolic"])
                == "二次函数is parabolic")
    }
