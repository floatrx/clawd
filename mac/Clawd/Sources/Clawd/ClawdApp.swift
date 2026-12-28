import AppKit
import SwiftUI

// Clawd hub: a menu-bar icon (the puck), a quick menu and a dashboard window. LSUIElement keeps it out of the Dock.
// The plan, phases and acceptance criteria: .work/plans/clawd-hub.md.
@main
struct ClawdApp: App {
    init() {
        AgentTool.runIfAsked()
        BridgeGetTool.runIfAsked()
        FeedsGetTool.runIfAsked()
        Snapshot.runIfAsked()
        CommandLineTool.runIfAsked()
        Lifecycle.begin()
        Alerts.shared.start()
        Monitor.shared.start()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView()
        } label: {
            MenuBarLabel()
        }
        .menuBarExtraStyle(.window)

        Window("Clawd", id: DashboardView.windowID) {
            DashboardView()
        }
        .defaultSize(width: 720, height: 460)
        .windowResizability(.contentMinSize)
    }
}

/// An LSUIElement app does not come to the front on its own: a window opened from the menu would sit behind others.
@MainActor
func bringToFront() {
    NSApp.activate()
}
