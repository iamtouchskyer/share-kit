import Testing
@testable import MobileVoice

@Suite("VoiceTicker")
struct VoiceTickerTests {
    @Test func shortTextIsShownInFull() {
        #expect(VoiceTicker.tail(of: "二次函数", maxCharacters: 160) == "二次函数")
    }

    @Test func onlyTheRecentTailIsKept() {
        let text = String(repeating: "数学", count: 100)
        let tail = VoiceTicker.tail(of: text, maxCharacters: 12)
        #expect(tail.count == 12)
        #expect(text.hasSuffix(tail), "the ticker must show the newest characters")
    }
}
    @Test func tailNeverSplitsGraphemes() {
        let text = "a👨‍👩‍👧‍👦b中"
        let tail = VoiceTicker.tail(of: text, maxCharacters: 2)
        #expect(tail == "b中")
    }


    @Test func shortTextStartsAtTheCenter() {
        let layout = VoiceTickerLayout(containerWidth: 300, textWidth: 80)
        #expect(!layout.overflows)
        #expect(layout.textCenterX == 150)
    }

    @Test func longTextKeepsItsTrailingEdgeFixed() {
        let layout = VoiceTickerLayout(containerWidth: 300, textWidth: 500)
        #expect(layout.overflows)
        #expect(layout.textCenterX == 50)
    }
