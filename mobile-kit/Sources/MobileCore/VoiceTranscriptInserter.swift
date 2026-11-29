import Foundation

/// One insertion rule for voice transcripts, shared by every composer.
///
/// CJK text joins without a space on either side (the Chinese typographic
/// norm); two Latin tails get the separating space English needs. Keeping one
/// implementation prevents the two apps from drifting on a rule users notice.
public enum VoiceTranscriptInserter {
    public static func insert(_ transcript: String, into draft: String) -> String {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return draft }
        if draft.isEmpty { return trimmed }
        if let last = draft.last, !last.isWhitespace, !isCJK(last),
           let first = trimmed.first, !isCJK(first) {
            return draft + " " + trimmed
        }
        return draft + trimmed
    }

    /// Joins finalized sentences with the same CJK/Latin rule used when they
    /// land in a draft. Mirrors insert(_:into:) across a list.
    public static func join(_ segments: [String]) -> String {
        segments.reduce("") { insert($1, into: $0) }
    }

    public static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            (0x2E80...0x9FFF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
    }
}
