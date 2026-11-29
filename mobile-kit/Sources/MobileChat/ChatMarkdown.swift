import Foundation
import SwiftUI

/// Assistant replies arrive as Markdown. The bubble used to draw them with
/// `Text(message.text)`, and `Text` only parses Markdown when it is handed a
/// LocalizedStringKey - a String is literal, so `**bold**` reached the screen
/// with its delimiters intact.
///
/// Rendering is split in two on purpose: a small block parser here (pure, and
/// unit tested) decides headings, lists, quotes and fenced code, and each
/// block's running text goes through AttributedString's inline Markdown so
/// bold/italic/code/links keep working. Block syntax is why the parser exists
/// at all: AttributedString flattens a list into one paragraph, which would
/// fix the delimiters and lose the structure.
///
/// Streaming is the constraint everything else answers to. The parser runs on
/// every token, so an unterminated fence has to mean "code from here on" and
/// an unfinished `**` has to fall back to plain text rather than throwing or
/// flickering between shapes.
struct MarkdownDocument: Equatable {
    enum Block: Equatable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case bulletItem(String)
        case numberedItem(marker: String, text: String)
        case quote(String)
        case code(language: String?, text: String)
    }

    let blocks: [Block]

    static func parse(_ raw: String) -> MarkdownDocument {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var codeLines: [String] = []
        var fence: (marker: String, language: String?)?

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph.removeAll()
        }
        func flushCode() {
            guard let open = fence else { return }
            // An unterminated fence is normal mid-stream: everything after it
            // is code until the closing marker arrives.
            blocks.append(.code(language: open.language, text: codeLines.joined(separator: "\n")))
            codeLines.removeAll()
            fence = nil
        }

        for line in raw.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                if trimmed.hasPrefix(open.marker) { flushCode() } else { codeLines.append(line) }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph()
                let marker = String(trimmed.prefix(3))
                let language = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
                fence = (marker, language.isEmpty ? nil : language)
                continue
            }
            if trimmed.isEmpty { flushParagraph(); continue }
            if let heading = heading(from: trimmed) {
                flushParagraph()
                blocks.append(heading)
                continue
            }
            if let item = bullet(from: trimmed) {
                flushParagraph()
                blocks.append(.bulletItem(item))
                continue
            }
            if let item = numbered(from: trimmed) {
                flushParagraph()
                blocks.append(item)
                continue
            }
            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushParagraph()
                blocks.append(.quote(String(trimmed.dropFirst(1)).trimmingCharacters(in: .whitespaces)))
                continue
            }
            paragraph.append(line)
        }
        if fence != nil { flushCode() }
        flushParagraph()
        return MarkdownDocument(blocks: blocks)
    }

    private static func heading(from line: String) -> Block? {
        var level = 0
        var rest = Substring(line)
        while rest.first == "#", level < 6 { level += 1; rest = rest.dropFirst() }
        guard level > 0, rest.first == " " else { return nil }
        return .heading(level: level, text: rest.trimmingCharacters(in: .whitespaces))
    }

    private static func bullet(from line: String) -> String? {
        for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) {
            return String(line.dropFirst(marker.count))
        }
        return nil
    }

    private static func numbered(from line: String) -> Block? {
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return .numberedItem(marker: String(digits),
                             text: String(rest.dropFirst(2)))
    }
}

/// Draws a parsed document. Inline syntax is delegated to AttributedString,
/// which is the same parser the rest of the system uses - one Markdown
/// implementation, not two that drift.
public struct ChatMarkdownText: View {
    public let text: String

    /// Explicit: a public struct's memberwise initializer stays internal.
    public init(text: String) {
        self.text = text
    }

    public var body: some View {
        let document = MarkdownDocument.parse(text)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(document.blocks.enumerated()), id: \.offset) { _, block in
                self.view(for: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func view(for block: MarkdownDocument.Block) -> some View {
        switch block {
        case .heading(let level, let text):
            inline(text)
                .font(level <= 2 ? .headline : .subheadline)
                .fontWeight(.semibold)
        case .paragraph(let text):
            inline(text)
        case .bulletItem(let text):
            item(marker: "•", text: text)
        case .numberedItem(let marker, let text):
            item(marker: "\(marker).", text: text)
        case .quote(let text):
            HStack(alignment: .top, spacing: 8) {
                Rectangle()
                    .fill(.tertiary)
                    .frame(width: 3)
                inline(text)
                    .foregroundStyle(.secondary)
            }
        case .code(let language, let text):
            CodeBlock(language: language, text: text)
        }
    }

    private func item(marker: String, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(marker)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            inline(text)
        }
    }

    /// Inline-only parsing keeps the block work above authoritative, and
    /// preserves whitespace so a paragraph keeps its line breaks.
    private func inline(_ source: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: source,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                           failurePolicy: .returnPartiallyParsedIfPossible)
        ) {
            return Text(attributed)
        }
        // Half-typed syntax reaches here mid-stream; showing it verbatim beats
        // showing nothing.
        return Text(source)
    }
}

/// Fenced code: monospaced, inset, and scrollable sideways so a long line does
/// not force the bubble wider than the screen.
private struct CodeBlock: View {
    let language: String?
    public let text: String

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(text.isEmpty ? " " : text)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
        }
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .topTrailing) {
            if let language, !language.isEmpty {
                Text(language)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(6)
            }
        }
        .accessibilityLabel(text)
    }
}