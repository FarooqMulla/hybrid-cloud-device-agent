// swift-tools-version: 6.0
import PackageDescription

// Root manifest so the package can be added by URL with Swift Package Manager.
// The sources live in ios/; ios/Package.swift is kept for local development there.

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
            name: "HybridCloudDeviceAgent",
            path: "ios/Sources/HybridCloudDeviceAgent"
        ),
        .testTarget(
            name: "HybridCloudDeviceAgentTests",
            dependencies: ["HybridCloudDeviceAgent"],
            path: "ios/Tests/HybridCloudDeviceAgentTests"
        )
    ]
)
