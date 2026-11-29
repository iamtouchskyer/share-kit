// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "mobile-kit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // Static (automatic). The one-time symbol-drop that pushed these to
        // .dynamic was confounded: the same build also had a missing target
        // dependency in the consumer's manifest, which alone explains the
        // undefined symbols. Static needs no framework embedding, so a device
        // install can never miss a dylib.
        .library(name: "MobileKit", targets: ["MobileKit"]),
        .library(name: "MobileCore", targets: ["MobileCore"]),
        .library(name: "MobileVoice", targets: ["MobileVoice"]),
        // The chat surface both apps share: Markdown today, the bubble and the
        // composer next. Theme and copy are injected, never baked in.
        .library(name: "MobileChat", targets: ["MobileChat"])
    ],
    targets: [
        .target(name: "MobileKit", path: "Sources/MobileKit"),
        .target(name: "MobileCore", path: "Sources/MobileCore"),
        .target(name: "MobileVoice", dependencies: ["MobileCore"], path: "Sources/MobileVoice"),
        .target(name: "MobileChat", dependencies: ["MobileCore", "MobileVoice"], path: "Sources/MobileChat"),
        .testTarget(name: "MobileVoiceTests", dependencies: ["MobileVoice"], path: "Tests/MobileVoiceTests"),
        .testTarget(name: "MobileChatTests", dependencies: ["MobileChat", "MobileVoice", "MobileCore"], path: "Tests/MobileChatTests"),
        .testTarget(name: "MobileCoreTests", dependencies: ["MobileCore"], path: "Tests/MobileCoreTests"),
        .testTarget(name: "MobileKitTests", dependencies: ["MobileKit"], path: "Tests/MobileKitTests")
    ]
)
