// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KitBilling",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "KitBilling", targets: ["KitBilling"])],
    targets: [
        .target(name: "KitBilling", path: "ios/Sources/KitBilling"),
        .testTarget(name: "KitBillingTests", dependencies: ["KitBilling"], path: "ios/Tests/KitBillingTests")
    ]
)
