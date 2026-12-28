// swift-tools-version: 6.0
// Clawd hub — the menu-bar app that runs and watches the knob's Mac services (.work/plans/clawd-hub.md).
// Built into an app bundle by build.sh; `swift build` alone is enough to type-check.
import PackageDescription

let package = Package(
    name: "Clawd",
    platforms: [.macOS(.v15)],
    dependencies: [
        // Audited 2026-12-28 (.work/plans/clawd-hub-bridge.md § 8.1): pinned exactly, updated deliberately.
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.30.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.37.1"),
        // Audited 2026-12-28 (step 8.4a), with swift-websocket 1.6.2 and compress-nio 1.5.0 under it.
        .package(url: "https://github.com/hummingbird-project/hummingbird-websocket.git", exact: "2.8.2"),
        .package(url: "https://github.com/hummingbird-project/swift-websocket.git", exact: "1.6.2"),
    ],
    targets: [
        .executableTarget(
            name: "Clawd",
            dependencies: [
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
                .product(name: "WSClient", package: "swift-websocket"),
                "ClawdCore",
            ],
            path: "Sources/Clawd"
        ),
        // The bridge's pure logic (bridge/core.lua ported 1:1, phase 8.2): Foundation + CryptoKit only.
        .target(name: "ClawdCore", path: "Sources/ClawdCore"),
        .testTarget(name: "ClawdCoreTests", dependencies: ["ClawdCore"], path: "Tests/ClawdCoreTests"),
    ]
)
