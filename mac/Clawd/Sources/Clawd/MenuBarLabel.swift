import AppKit
import SwiftUI

/// The puck in the menu bar, coloured by the worst service: green all well, yellow a warning (later: paused), red a
/// failure with the number of failed services beside it. Grey (template) until the first check.
struct MenuBarLabel: View {
    var monitor = Monitor.shared

    var body: some View {
        let failed = monitor.failedCount
        HStack(spacing: 2) {
            Image(nsImage: Self.puck(monitor.worst))
            if failed > 0 { Text("\(failed)") }
        }
        .accessibilityLabel(failed > 0 ? "Clawd: збоїв \(failed)" : "Clawd")
    }

    static func puck(_ level: Health.Level) -> NSImage {
        let base = NSImage(systemSymbolName: "hockey.puck.fill", accessibilityDescription: "Clawd") ?? NSImage()
        let color: NSColor? = switch level {
        case .unknown: nil
        case .ok: .systemGreen
        case .paused, .warning: .systemYellow
        case .failed: .systemRed
        }
        let size = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        guard let color else {
            let image = base.withSymbolConfiguration(size) ?? base
            image.isTemplate = true
            return image
        }
        let image = base.withSymbolConfiguration(size.applying(.init(paletteColors: [color]))) ?? base
        image.isTemplate = false  // a template image is drawn monochrome by the menu bar
        return image
    }
}
