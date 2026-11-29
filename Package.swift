// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "share-kit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "MobileKit", targets: ["MobileKit"]),
        .library(name: "MobileCore", targets: ["MobileCore"]),
        .library(name: "MobileVoice", targets: ["MobileVoice"]),
        .library(name: "MobileChat", targets: ["MobileChat"]),
        .library(name: "KitBilling", targets: ["KitBilling"]),
    ],
    targets: [
        .target(name: "MobileKit", path: "mobile-kit/Sources/MobileKit"),
        .target(name: "MobileCore", path: "mobile-kit/Sources/MobileCore"),
        .target(name: "MobileVoice", dependencies: ["MobileCore"], path: "mobile-kit/Sources/MobileVoice"),
        .target(name: "MobileChat", dependencies: ["MobileCore", "MobileVoice"], path: "mobile-kit/Sources/MobileChat"),
        .target(
            name: "KitBilling",
            path: "billing-kit/ios/Sources/KitBilling",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "MobileKitTests", dependencies: ["MobileKit"], path: "mobile-kit/Tests/MobileKitTests"),
        .testTarget(name: "MobileCoreTests", dependencies: ["MobileCore"], path: "mobile-kit/Tests/MobileCoreTests"),
        .testTarget(name: "MobileVoiceTests", dependencies: ["MobileVoice"], path: "mobile-kit/Tests/MobileVoiceTests"),
        .testTarget(name: "MobileChatTests", dependencies: ["MobileChat", "MobileVoice", "MobileCore"], path: "mobile-kit/Tests/MobileChatTests"),
        .testTarget(
            name: "KitBillingTests",
            dependencies: ["KitBilling"],
            path: "billing-kit/ios/Tests/KitBillingTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
