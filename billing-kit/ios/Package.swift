// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KitBilling",
    products: [
        .library(name: "KitBilling", targets: ["KitBilling"])
    ],
    targets: [
        .target(name: "KitBilling"),
        .testTarget(name: "KitBillingTests", dependencies: ["KitBilling"])
    ]
)
