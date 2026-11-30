// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RealityCamEdge",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "EdgeCore", targets: ["EdgeCore"]),
        .executable(name: "edge-agent", targets: ["edge-agent"]),
    ],
    targets: [
        // Pure logic + Apple-framework adapters (camera, Vision).
        .target(name: "EdgeCore"),
        .executableTarget(name: "edge-agent", dependencies: ["EdgeCore"]),
        .testTarget(name: "EdgeCoreTests", dependencies: ["EdgeCore"]),
    ]
)
