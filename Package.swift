// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Outbox",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
        .tvOS(.v15),
        .watchOS(.v8),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "Outbox", targets: ["Outbox"])
    ],
    targets: [
        .target(name: "Outbox"),
        .testTarget(name: "OutboxTests", dependencies: ["Outbox"]),
    ],
    swiftLanguageModes: [.v6]
)
