// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RealityCamEdge",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "EdgeCore", targets: ["EdgeCore"]),
        .executable(name: "edge-agent", targets: ["edge-agent"]),
        .executable(name: "pocket-probe", targets: ["pocket-probe"]),
    ],
    targets: [
        // Raw USB control transfers via IOKit (C, since IOKit's USB plug-in
        // interfaces are C macros that don't import into Swift).
        .target(
            name: "CUVC",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
        ),
        // Pure logic + Apple-framework adapters (camera, Vision, UVC gimbal).
        .target(name: "EdgeCore", dependencies: ["CUVC"]),
        .executableTarget(name: "edge-agent", dependencies: ["EdgeCore"]),
        .executableTarget(name: "pocket-probe", dependencies: ["EdgeCore"]),
        .testTarget(name: "EdgeCoreTests", dependencies: ["EdgeCore"]),
    ]
)
