import SwiftUI

/// The system empty state with an optional brand tint. Apps wrap their own
/// convenience initializers around this; the control itself stays native.
public struct NativeEmptyState: View {
    private let title: String
    private let message: String
    private let icon: String
    private let accent: Color?

    public init(title: String, message: String, icon: String, accent: Color? = nil) {
        self.title = title
        self.message = message
        self.icon = icon
        self.accent = accent
    }

    public var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(message)
        }
        .tint(accent)
    }
}
