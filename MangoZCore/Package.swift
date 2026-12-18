// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MangoZ",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MangoZKit", targets: ["MangoZKit"]),
        .library(name: "MangoZCore", targets: ["MangoZCore"]),
    ],
    targets: [
        .target(name: "MangoZKit"),
        .target(name: "MangoZCore", dependencies: ["MangoZKit"]),
        .testTarget(name: "MangoZKitTests", dependencies: ["MangoZKit"]),
        .testTarget(name: "MangoZCoreTests", dependencies: ["MangoZCore", "MangoZKit"]),
    ]
)
