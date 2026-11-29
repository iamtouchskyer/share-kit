import SwiftUI
import Testing
@testable import MobileKit

private enum TestTab: String, ShellTab {
    case home, planner, settings, help
    var shellTitle: String { rawValue }
    var shellIcon: String { "circle" }
    var shellSection: String? {
        switch self {
        case .planner, .settings: "Manage"
        case .home, .help: nil
        }
    }
}

@MainActor
private func canRenderKit<V: View>(_ view: V) -> Bool {
    let renderer = ImageRenderer(content: view.frame(width: 390, height: 240))
    renderer.scale = 1
    renderer.proposedSize = ProposedViewSize(width: 390, height: 240)
    return renderer.cgImage != nil
}

@Suite("MobileKit views")
@MainActor
struct MobileKitViewTests {
    @Test func shellTabDefaultIdentityIsStable() {
        #expect(TestTab.home.shellID == "home")
        #expect(TestTab.planner.shellID == "planner")
    }

    @Test func appShellRendersTopLevelAndSectionedTabs() {
        var selection = TestTab.home
        let binding = Binding(get: { selection }, set: { selection = $0 })
        let shell = AppShell(
            tabs: [.home, .planner, .settings, .help],
            selection: binding,
            accent: .blue,
            customizationKey: "mobile-kit-tests"
        ) { tab in
            Text(tab.shellTitle)
        }
        #expect(canRenderKit(shell))
        #expect(selection == .home)
    }

    @Test func emptyStateAndFeedbackModifiersRender() {
        #expect(canRenderKit(NativeEmptyState(
            title: "No items",
            message: "Nothing to show",
            icon: "tray",
            accent: .orange
        )))
        #expect(canRenderKit(Text("passed").verdictFeedback(true)))
        #expect(canRenderKit(Text("failed").failureFeedback(on: "error")))
    }
}
