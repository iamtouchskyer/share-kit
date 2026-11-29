import SwiftUI

/// One message in a chat thread, reduced to what the bubble itself renders.
/// Apps map their richer models onto this: tool traces become the injected
/// accessory (they are presentation, not bubble state), and history rows map
/// to a state case. Images ride along as plain URLs; the bubble fetches them
/// with bare AsyncImage requests.
///
/// `state` folds the reference view's separate history-incomplete flag into
/// the enum, so a message is exactly one thing at a time. The reference could
/// show the saved badge and the incomplete hint together; a folded state
/// cannot, and that is the trade the shared shape makes on purpose.
public struct ChatBubbleMessage: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// Why a streaming turn did not complete. All three keep partial text.
        public enum InterruptionReason: Equatable, Sendable {
            case stopped        // user pressed stop
            case connectionLost // stream ended (EOF or error) before done
            case sendFailed     // the request failed outright
        }

        case sent
        case streaming
        case saved
        case interrupted(reason: InterruptionReason)
        case historyIncomplete
    }

    /// What the bubble shows besides the text. A pure mapping from `state`,
    /// so the view renders it and the tests pin it without a UI harness.
    enum Footer: Equatable, Sendable {
        case none
        case savedBadge
        case interrupted(reason: State.InterruptionReason)
        case historyIncomplete
    }

    public let id: String
    public let text: String
    public let isFromUser: Bool
    public let state: State
    public let images: [URL]

    public init(id: String, text: String, isFromUser: Bool, state: State,
                images: [URL] = []) {
        self.id = id
        self.text = text
        self.isFromUser = isFromUser
        self.state = state
        self.images = images
    }

    var footer: Footer {
        switch state {
        case .sent, .streaming: .none
        case .saved: .savedBadge
        case .interrupted(let reason): .interrupted(reason: reason)
        case .historyIncomplete: .historyIncomplete
        }
    }
}

/// Injected look. The bubble never reaches into an app's design system: a
/// host decides what a bubble is made of, and `standard` is only the
/// fallback for hosts with nothing to say.
///
/// The assistant fill approximates the system secondary background in pure
/// SwiftUI, so the package keeps building for macOS host tests without a
/// UIKit/AppKit import. Hosts that want the exact system fill inject it.
/// User text is drawn white on `userBubbleFill`, which is what the
/// reference does with its brand fill.
public struct ChatBubbleTheme: Sendable {
    public var userBubbleFill: Color
    public var assistantBubbleFill: Color
    public var cornerRadius: CGFloat
    public var textFont: Font

    public init(userBubbleFill: Color, assistantBubbleFill: Color,
                cornerRadius: CGFloat, textFont: Font) {
        self.userBubbleFill = userBubbleFill
        self.assistantBubbleFill = assistantBubbleFill
        self.cornerRadius = cornerRadius
        self.textFont = textFont
    }

    public static let standard = ChatBubbleTheme(
        userBubbleFill: .accentColor,
        assistantBubbleFill: Color.primary.opacity(0.08),
        cornerRadius: 16,
        textFont: .body
    )
}

/// Injected copy. The interrupted label is a function of the reason because
/// the three reasons read differently ("Stopped." against "Connection
/// interrupted.") - copy that took only a String could not tell them apart.
public struct ChatBubbleStrings: Sendable {
    public var savedBadge: String
    public var interrupted: @Sendable (ChatBubbleMessage.State.InterruptionReason) -> String
    public var historyIncomplete: String
    public var typingAccessibility: String

    public init(savedBadge: String,
                interrupted: @escaping @Sendable (ChatBubbleMessage.State.InterruptionReason) -> String,
                historyIncomplete: String,
                typingAccessibility: String) {
        self.savedBadge = savedBadge
        self.interrupted = interrupted
        self.historyIncomplete = historyIncomplete
        self.typingAccessibility = typingAccessibility
    }

    public static let english = ChatBubbleStrings(
        savedBadge: "Saved",
        interrupted: { reason in
            switch reason {
            case .stopped: "Stopped."
            case .connectionLost: "Connection interrupted."
            case .sendFailed: "Failed to send."
            }
        },
        historyIncomplete: "This turn did not complete",
        typingAccessibility: "Assistant is typing"
    )
}

/// One chat bubble: optional accessory above (where the app puts its tool
/// chips), images, the text, and the state footer. Layout, spacing, and the
/// accessibility strategy follow the reference view; everything app-specific
/// arrives through the four injected pieces.
public struct ChatBubble<Accessory: View>: View {
    private let message: ChatBubbleMessage
    private let theme: ChatBubbleTheme
    private let strings: ChatBubbleStrings
    /// Nil when the host has nothing to put above the bubble. Hosts building
    /// conditionally should let the closure return nil for "nothing"; a nil
    /// is what keeps the bubble combinable for VoiceOver.
    private let accessory: Accessory?

    public init(
        message: ChatBubbleMessage,
        theme: ChatBubbleTheme,
        strings: ChatBubbleStrings,
        @ViewBuilder accessory: () -> Accessory?
    ) {
        self.message = message
        self.theme = theme
        self.strings = strings
        self.accessory = accessory()
    }

    public var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if message.isFromUser { Spacer(minLength: 40) }
            content
            if !message.isFromUser { Spacer(minLength: 40) }
        }
        // Combined only when nothing inside is interactive. Combining hides
        // the children from VoiceOver, and an accessory can open a detail
        // surface - a reader using VoiceOver has to be able to reach it.
        .modifier(BubbleAccessibility(combined: accessory == nil,
                                      label: accessibilityText))
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: message.isFromUser ? .trailing : .leading, spacing: 6) {
            if let accessory {
                accessory
            }
            interruptionBanner
            if !message.images.isEmpty {
                ChatImageStrip(urls: message.images)
            }
            if !message.text.isEmpty || message.state == .streaming {
                textBubble
            }
            statusFooter
        }
    }

    @ViewBuilder
    private var interruptionBanner: some View {
        if case .interrupted(let reason) = message.footer {
            Label(strings.interrupted(reason), systemImage: reason.systemImage)
                .font(.caption)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity,
                       alignment: message.isFromUser ? .trailing : .leading)
        }
    }

    private var textBubble: some View {
        Group {
            if message.text.isEmpty && message.state == .streaming {
                ChatTypingDots()
                    .padding(.vertical, 4)
                    .accessibilityLabel(strings.typingAccessibility)
            } else if message.isFromUser {
                // A person's own words stay literal: if they typed asterisks
                // they meant asterisks.
                Text(message.text)
                    .textSelection(.enabled)
            } else {
                ChatMarkdownText(text: message.text)
                    .textSelection(.enabled)
            }
        }
        .font(theme.textFont)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .foregroundStyle(message.isFromUser ? Color.white : Color.primary)
        .background(
            message.isFromUser ? theme.userBubbleFill : theme.assistantBubbleFill,
            in: RoundedRectangle(cornerRadius: theme.cornerRadius)
        )
    }

    @ViewBuilder
    private var statusFooter: some View {
        if message.footer == .savedBadge {
            Text(strings.savedBadge)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        if message.footer == .historyIncomplete {
            Label(strings.historyIncomplete, systemImage: "exclamationmark.circle")
                .font(.caption2)
                .foregroundStyle(.orange)
        }
    }

    /// The combined element speaks the text alone; the speaker role stays with
    /// the host's string set, which this module does not know.
    private var accessibilityText: String {
        if message.text.isEmpty {
            return message.state == .streaming ? strings.typingAccessibility : ""
        }
        return message.text
    }
}

extension ChatBubble where Accessory == EmptyView {
    /// The common bubble: no accessory.
    public init(message: ChatBubbleMessage, theme: ChatBubbleTheme,
                strings: ChatBubbleStrings) {
        self.init(message: message, theme: theme, strings: strings,
                  accessory: { nil as EmptyView? })
    }
}

/// History images render through plain AsyncImage fetches: no bearer or
/// session headers are attached to external image requests.
private struct ChatImageStrip: View {
    let urls: [URL]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(urls.enumerated()), id: \.offset) { _, url in
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 240, maxHeight: 240)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .accessibilityLabel(accessibilityLabel(for: url))
                    case .failure:
                        Label(url.lastPathComponent, systemImage: "photo.badge.exclamationmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    default:
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.primary.opacity(0.06))
                            .frame(width: 160, height: 120)
                            .overlay { ProgressView() }
                    }
                }
            }
        }
    }

    private func accessibilityLabel(for url: URL) -> String {
        url.lastPathComponent.isEmpty ? "image" : url.lastPathComponent
    }
}

/// Streaming indicator. The repeat animation starts on appear because the
/// placeholder is inserted already streaming (no value ever changes).
public struct ChatTypingDots: View {
    @State private var animating = false

    public init() {}

    public var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 6, height: 6)
                    .scaleEffect(animating ? 0.6 : 1)
                    .animation(
                        .easeInOut(duration: 0.5)
                            .repeatForever(autoreverses: true)
                            .delay(Double(index) * 0.15),
                        value: animating
                    )
            }
        }
        .onAppear { animating = true }
    }
}

/// Combines a bubble's text into one spoken element, but only when the bubble
/// has nothing interactive inside it.
private struct BubbleAccessibility: ViewModifier {
    let combined: Bool
    let label: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if combined {
            content
                .accessibilityElement(children: .combine)
                .accessibilityLabel(label)
        } else {
            content
        }
    }
}

private extension ChatBubbleMessage.State.InterruptionReason {
    var systemImage: String {
        switch self {
        case .stopped: "stop.circle"
        case .connectionLost, .sendFailed: "wifi.exclamationmark"
        }
    }
}
