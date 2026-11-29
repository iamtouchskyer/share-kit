import Foundation
import Testing
@testable import MobileChat

/// The block parser behind assistant bubbles.
///
/// It exists because `AttributedString(markdown:)` flattens block syntax: it
/// would fix `**bold**` and lose the list. These tests pin the structure the
/// view depends on, including the two streaming shapes - an unterminated fence
/// and a half-typed emphasis marker.
@Suite("MarkdownDocument")
struct MarkdownDocumentTests {

    @Test func headingsCarryTheirLevel() {
        let document = MarkdownDocument.parse("# 标题\n## 小节\n正文")
        #expect(document.blocks == [
            .heading(level: 1, text: "标题"),
            .heading(level: 2, text: "小节"),
            .paragraph("正文"),
        ])
    }

    @Test func listsKeepTheirKind() {
        let document = MarkdownDocument.parse("- 学分\n- HL\n1. 第一步\n2) 第二步")
        #expect(document.blocks == [
            .bulletItem("学分"),
            .bulletItem("HL"),
            .numberedItem(marker: "1", text: "第一步"),
            .numberedItem(marker: "2", text: "第二步"),
        ])
    }

    @Test func fencedCodeKeepsItsBodyAndLanguage() {
        let document = MarkdownDocument.parse("```swift\nlet x = 1\nlet y = 2\n```")
        #expect(document.blocks == [.code(language: "swift", text: "let x = 1\nlet y = 2")])
    }

    @Test func anUnterminatedFenceIsCodeUntilTheStreamFinishesIt() {
        // Mid-stream this is the normal shape; it must not throw or drop text.
        let streaming = MarkdownDocument.parse("说明\n```swift\nlet x =")
        #expect(streaming.blocks == [.paragraph("说明"), .code(language: "swift", text: "let x =")])
        let finished = MarkdownDocument.parse("说明\n```swift\nlet x = 1\n```")
        #expect(finished.blocks.last == .code(language: "swift", text: "let x = 1"))
    }

    @Test func quotesAndBlankLinesSeparateParagraphs() {
        let document = MarkdownDocument.parse("第一段\n\n> 引用\n\n第二段")
        #expect(document.blocks == [
            .paragraph("第一段"),
            .quote("引用"),
            .paragraph("第二段"),
        ])
    }

    @Test func aHalfTypedEmphasisMarkerStaysInTheParagraph() {
        // The parser leaves inline syntax alone - AttributedString handles it,
        // and its failure policy shows a half-typed marker verbatim instead of
        // swallowing the text.
        let document = MarkdownDocument.parse("**重点")
        #expect(document.blocks == [.paragraph("**重点")])
    }
}