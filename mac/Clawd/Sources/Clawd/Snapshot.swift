import AppKit
import SwiftUI

/// `Clawd --snapshot <dir>`: renders the menu and the dashboard into PNGs off screen and exits. Visual checks without
/// clicking the menu bar or opening a window over the user's work (the CLAUDE.md rule: verify layouts on a real shot).
@MainActor
enum Snapshot {
    /// A snapshot run renders and exits; it must not send alerts (the running hub owns them).
    static let active = CommandLine.arguments.contains("--snapshot")

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--snapshot"), args.indices.contains(flag + 1) else { return }
        let dir = URL(fileURLWithPath: args[flag + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The first health check, so the shots show real states (the main run loop drives the main-actor task).
        var checked = false
        Task { await Monitor.shared.refresh(); checked = true }
        let deadline = Date().addingTimeInterval(10)
        while !checked && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let suffix = appearance == .aqua ? "light" : "dark"
            render(MenuView(), size: NSSize(width: 340, height: 0), appearance: appearance,
                   to: dir.appendingPathComponent("menu-\(suffix).png"))
            render(DashboardView(), size: NSSize(width: 760, height: 520), appearance: appearance,
                   to: dir.appendingPathComponent("dashboard-\(suffix).png"))
            render(DashboardView(selection: "relay", tab: .log), size: NSSize(width: 900, height: 520), appearance: appearance,
                   to: dir.appendingPathComponent("log-\(suffix).png"), settle: 2.5)
            render(DashboardView(selection: "renew"), size: NSSize(width: 900, height: 560), appearance: appearance,
                   to: dir.appendingPathComponent("renew-\(suffix).png"))
            render(DashboardView(selection: "bridge"), size: NSSize(width: 900, height: 560), appearance: appearance,
                   to: dir.appendingPathComponent("bridge-\(suffix).png"))
            render(PuckStates(), size: NSSize(width: 300, height: 44), appearance: appearance,
                   to: dir.appendingPathComponent("puck-\(suffix).png"))
        }
        exit(0)
    }

    private static func render<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name, to url: URL,
                                        settle: TimeInterval = 0.3) {
        // Height 0 = as tall as the content (the menu); the window background stands in for the menu's material.
        let framed = view.frame(width: size.width, height: size.height > 0 ? size.height : nil)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: framed)
        let height = size.height > 0 ? size.height : host.fittingSize.height
        host.frame = NSRect(x: 0, y: 0, width: size.width, height: height)
        // An off-screen window gives AppKit-backed controls (List, Form, buttons) a real backing to draw into.
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.backgroundColor = .windowBackgroundColor
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(settle))  // a log tail reads its file asynchronously
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        print("snapshot \(url.path)")
    }
}

/// The menu bar icon in each state, side by side (snapshots only).
private struct PuckStates: View {
    var body: some View {
        HStack(spacing: 18) {
            ForEach([Health.Level.unknown, .ok, .warning, .failed], id: \.self) { level in
                HStack(spacing: 2) {
                    Image(nsImage: MenuBarLabel.puck(level))
                    if level == .failed { Text("1") }
                }
            }
        }
        .padding(.horizontal, 12)
    }
}
