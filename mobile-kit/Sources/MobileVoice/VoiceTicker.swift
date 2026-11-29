import CoreGraphics
import Foundation

/// Keeps the live transcript bounded to the recent tail. The view then clips
/// to one line with head truncation, so growth reads as forward motion.
enum VoiceTicker {
    static func tail(of text: String, maxCharacters: Int = 160) -> String {
        guard maxCharacters > 0, text.count > maxCharacters else { return text }
        return String(text.suffix(maxCharacters))
    }
}


/// Layout state for the one-line live ticker.
struct VoiceTickerLayout {
    let containerWidth: CGFloat
    let textWidth: CGFloat

    var overflows: Bool { textWidth > containerWidth }

    /// Short text sits at the center and grows in both directions. Once it
    /// overflows, the trailing edge stays fixed and the line scrolls left.
    var textCenterX: CGFloat {
        overflows ? containerWidth - textWidth / 2 : containerWidth / 2
    }
}
