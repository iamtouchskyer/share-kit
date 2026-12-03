import SwiftUI

/// One destination in the app shell. Conform the app's tab enum; the shell
/// derives the native tab bar, the iOS 18 customization identity and the
/// section grouping from it.
public protocol ShellTab: Hashable {
    var shellTitle: String { get }
    var shellIcon: String { get }
    /// Tabs sharing a section render grouped in the iOS 18 sidebar;
    /// nil keeps the tab top-level.
    var shellSection: String? { get }
}

public extension ShellTab {
    /// Stable customization identity: enum cases give their case name.
    var shellID: String { String(describing: self) }
}

private enum AppShellCoding {
    static let decoder = JSONDecoder()
    static let encoder = JSONEncoder()
}

private struct ShellSection<Tab: ShellTab>: Identifiable {
    let title: String
    let tabs: [Tab]
    var id: String { title }
}

/// The native shell: a system tab bar with the iOS 18 customization fork
/// encapsulated. iOS 17 gets fixed tabs; iOS 18+ gets user-arranged tabs
/// (drag in/out of the bar, persisted under the caller's key), a
/// scroll-minimizing bar and iPad sidebars - without either app writing an
/// availability check.
public struct AppShell<Tab: ShellTab, TabContent: View>: View {
    private let tabs: [Tab]
    @Binding private var selection: Tab
    private let accent: Color
    private let customizationKey: String?
    @ViewBuilder private let content: (Tab) -> TabContent
    // The iOS 18-only TabViewCustomization rides as encoded Data so the
    // struct itself stays deployable to iOS 17.
    @State private var customizationData = Data()

    public init(
        tabs: [Tab],
        selection: Binding<Tab>,
        accent: Color,
        customizationKey: String? = nil,
        @ViewBuilder content: @escaping (Tab) -> TabContent
    ) {
        self.tabs = tabs
        self._selection = selection
        self.accent = accent
        self.customizationKey = customizationKey
        self.content = content
    }

    public var body: some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            shell18
        } else {
            shell17
        }
    }

    private var topTabs: [Tab] {
        tabs.filter { $0.shellSection == nil }
    }

    private var sections: [ShellSection<Tab>] {
        var order: [String] = []
        var grouped: [String: [Tab]] = [:]
        for tab in tabs {
            guard let section = tab.shellSection else { continue }
            if grouped[section] == nil { order.append(section) }
            grouped[section, default: []].append(tab)
        }
        return order.map { ShellSection(title: $0, tabs: grouped[$0] ?? []) }
    }

    @available(iOS 18.0, macOS 15.0, *)
    @ViewBuilder
    private var shell18: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            #if os(iOS)
            base18.tabBarMinimizeBehavior(.onScrollDown)
            #else
            base18
            #endif
        } else {
            base18
        }
    }

    @available(iOS 18.0, macOS 15.0, *)
    private var base18: some View {
        TabView(selection: $selection) {
            tabContents18
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabViewCustomization(customizationBinding)
        .tint(accent)
        .onAppear { restore() }
    }

    @available(iOS 18.0, macOS 15.0, *)
    @TabContentBuilder<Tab>
    private var tabContents18: some SwiftUI.TabContent<Tab> {
        ForEach(topTabs, id: \.shellID) { tab in
            tab18(tab)
        }
        ForEach(sections) { section in
            TabSection(section.title) {
                ForEach(section.tabs, id: \.shellID) { tab in
                    tab18(tab)
                }
            }
        }
    }

    @available(iOS 18.0, macOS 15.0, *)
    private func tab18(_ tab: Tab) -> some SwiftUI.TabContent<Tab> {
        SwiftUI.Tab(tab.shellTitle, systemImage: tab.shellIcon, value: tab) {
            content(tab)
        }
        .customizationID(tab.shellID)
    }

    @available(iOS 18.0, macOS 15.0, *)
    private var customizationBinding: Binding<TabViewCustomization> {
        Binding(
            get: {
                guard !customizationData.isEmpty else { return TabViewCustomization() }
                return (try? AppShellCoding.decoder.decode(TabViewCustomization.self, from: customizationData))
                    ?? TabViewCustomization()
            },
            set: { newValue in
                guard let encoded = try? AppShellCoding.encoder.encode(newValue) else { return }
                customizationData = encoded
                persist(encoded)
            }
        )
    }

    private var shell17: some View {
        TabView(selection: $selection) {
            ForEach(topTabs, id: \.shellID) { tab in
                content(tab)
                    .tabItem { Label(tab.shellTitle, systemImage: tab.shellIcon) }
                    .tag(tab)
            }
            ForEach(sections) { section in
                ForEach(section.tabs, id: \.shellID) { tab in
                    content(tab)
                        .tabItem { Label(tab.shellTitle, systemImage: tab.shellIcon) }
                        .tag(tab)
                }
            }
        }
        .tint(accent)
    }

    private func restore() {
        guard let key = customizationKey else { return }
        customizationData = UserDefaults.standard.data(forKey: key) ?? Data()
    }

    private func persist(_ encoded: Data) {
        guard let key = customizationKey else { return }
        UserDefaults.standard.set(encoded, forKey: key)
    }
}
