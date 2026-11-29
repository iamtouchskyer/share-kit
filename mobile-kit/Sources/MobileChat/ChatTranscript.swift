import SwiftUI

/// The scrolling transcript shared by the chat screens: a lazy stack of rows,
/// an end sentinel that reports whether the reader is still at the latest
/// message, automatic settling at the bottom (including while a reply
/// streams) that never yanks a reader who scrolled up, interactive keyboard
/// dismissal, and a back-to-latest button.
///
/// The caller supplies the rows and the button's label; the transcript owns
/// the scroll behavior, so both apps behave the same way without copying it.
public struct ChatTranscript<Item: Identifiable, Row: View>: View {
    private let items: [Item]
    private let scrollToLatestLabel: String
    private let spacing: CGFloat
    private let horizontalPadding: CGFloat
    private let topPadding: CGFloat
    private let row: (Item) -> Row

    /// True while the end sentinel is materialized near the viewport bottom,
    /// i.e. the reader is looking at the latest message.
    @State private var readerAtBottom = true

    public init(
        items: [Item],
        scrollToLatestLabel: String,
        spacing: CGFloat = 14,
        horizontalPadding: CGFloat = 16,
        topPadding: CGFloat = 12,
        @ViewBuilder row: @escaping (Item) -> Row
    ) {
        self.items = items
        self.scrollToLatestLabel = scrollToLatestLabel
        self.spacing = spacing
        self.horizontalPadding = horizontalPadding
        self.topPadding = topPadding
        self.row = row
    }

    public var body: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: spacing) {
                        ForEach(items) { item in
                            row(item)
                                .id(item.id)
                        }
                        // The end sentinel reports its own position instead of
                        // its materialization: on a large viewport (iPad) a
                        // lazy stack keeps the whole thread alive, so
                        // onAppear/onDisappear cannot tell whether the reader
                        // is still at the latest message.
                        Color.clear
                            .frame(height: 1)
                            .background(
                                GeometryReader { sentinel in
                                    Color.clear.preference(
                                        key: BottomSentinelOffset.self,
                                        value: sentinel.frame(in: .named(Self.space)).minY
                                    )
                                }
                            )
                    }
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, topPadding)
                }
                .coordinateSpace(.named(Self.space))
                // Dragging the thread puts the keyboard away.
                .scrollDismissesKeyboard(.interactively)
                .onPreferenceChange(BottomSentinelOffset.self) { sentinelY in
                    readerAtBottom = sentinelY <= viewport.size.height + 24
                }
                // Keeps long threads (and growing streamed replies) at the
                // latest message without yanking a reader who scrolled up.
                .defaultScrollAnchor(.bottom)
                // The transcript keeps scrolling under the bar - that is the
                // native look - but on iOS 26 the bar is fully transparent by
                // default, so message text collided with the title. This asks
                // for the system's scroll-edge treatment at the top edge
                // instead of forcing an opaque bar.
                .modifier(TopScrollEdgeTreatment())
                .overlay(alignment: .bottom) { scrollBackButton(proxy) }
            }
        }
    }

    private static var space: String { "mobilechat.transcript" }

    @ViewBuilder
    private func scrollBackButton(_ proxy: ScrollViewProxy) -> some View {
        if !items.isEmpty, !readerAtBottom {
            Button {
                withAnimation(.snappy) {
                    proxy.scrollTo(items.last?.id, anchor: .bottom)
                }
            } label: {
                Label(scrollToLatestLabel, systemImage: "arrow.down.circle.fill")
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .padding(8)
                    .background(.regularMaterial, in: Circle())
            }
            .padding(.bottom, 8)
            .accessibilityLabel(scrollToLatestLabel)
        }
    }
}

/// Offset of the transcript's end sentinel within the scroll view; used to
/// decide whether the reader is still at the latest message.
private struct BottomSentinelOffset: PreferenceKey {
    static let defaultValue: CGFloat = .greatestFiniteMagnitude

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// The system's top scroll-edge treatment, where it exists.
///
/// iOS 26 made navigation bars fully transparent, which left message text
/// showing through the title and the bar buttons. The automatic style keeps
/// the pre-26 blur when it is available; the call is only compiled in where
/// the API exists, so the package still builds for iOS 17.
private struct TopScrollEdgeTreatment: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content
        }
    }
}
