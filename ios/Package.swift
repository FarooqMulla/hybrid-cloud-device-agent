// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HybridCloudDeviceAgent",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "HybridCloudDeviceAgent",
            targets: ["HybridCloudDeviceAgent"]
        )
    ],
    targets: [
        .target(
            name: "HybridCloudDeviceAgent"
        ),
        .testTarget(
            name: "HybridCloudDeviceAgentTests",
            dependencies: ["HybridCloudDeviceAgent"]
        )
    ]
)
