import SwiftUI

/// Launch-argument-gated debug overlay showing the live purchase state.
///
/// Gated behind the ``IAPDebugOverlay.launchArgument`` launch argument so it
/// stays inert in the App Store build but is active in TestFlight when the
/// tester sets it. Not `#if DEBUG`-gated: TestFlight builds are release
/// builds, and the tester needs to capture state transitions on-device.
public struct IAPDebugOverlay: View {
    public static let launchArgument = "-IAPDebugOverlay"

    private let state: IAPPurchaseState

    public init(state: IAPPurchaseState) {
        self.state = state
    }

    public static func isEnabled() -> Bool {
        ProcessInfo.processInfo.arguments.contains(launchArgument)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("IAP")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
            Text(state.rawValue)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(tint)
        }
        .padding(8)
        .background(Color(hex: 0x0F172A).opacity(0.92))
        .cornerRadius(6)
        .accessibilityIdentifier("iap-debug-overlay")
    }

    private var tint: Color {
        switch state {
        case .succeeded: return Color(hex: 0x22C55E)
        case .pending, .verifying, .idle: return Color(hex: 0xF59E0B)
        case .failed, .cancelled, .revoked, .refunded: return Color(hex: 0xEF4444)
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
