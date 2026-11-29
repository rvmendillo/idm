// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ReyDLCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ReyDLCore", targets: ["ReyDLCore"]),
    ],
    targets: [
        .target(name: "ReyDLCore"),
        .testTarget(name: "ReyDLCoreTests", dependencies: ["ReyDLCore"]),
    ]
)
