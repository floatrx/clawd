// swift-tools-version: 6.0
// Clawd hub — the menu-bar app that runs and watches the knob's Mac services (.work/plans/clawd-hub.md).
// Built into an app bundle by build.sh; `swift build` alone is enough to type-check.
import PackageDescription

let package = Package(
    name: "Clawd",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "Clawd", path: "Sources/Clawd")
    ]
)
