// swift-tools-version: 6.0

// An app package: open this folder in Xcode or Swift Playgrounds and run it.

import AppleProductTypes
import PackageDescription

let package = Package(
    name: "OutboxDemo",
    platforms: [
        .iOS("17.0"),
        .macOS("14.0"),
    ],
    products: [
        .iOSApplication(
            name: "Outbox Demo",
            targets: ["AppModule"],
            bundleIdentifier: "dev.outbox.OutboxDemo",
            displayVersion: "1.0",
            bundleVersion: "1",
            accentColor: .presetColor(.blue),
            supportedDeviceFamilies: [
                .pad,
                .phone,
            ],
            supportedInterfaceOrientations: [
                .portrait,
                .landscapeRight,
                .landscapeLeft,
                .portraitUpsideDown(.when(deviceFamilies: [.pad])),
            ]
        )
    ],
    dependencies: [
        .package(path: "../..")
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            dependencies: [
                .product(name: "Outbox", package: "offline-request-queue")
            ],
            path: "Sources"
        )
    ]
)
