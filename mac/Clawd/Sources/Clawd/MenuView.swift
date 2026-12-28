import SwiftUI

/// The quick menu under the menu-bar icon: one row per service, then the dashboard and quit.
struct MenuView: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Clawd")
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 6)

            ForEach(Catalogue.services) { service in
                ServiceRow(service: service, compact: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }

            Divider().padding(.vertical, 6)

            HStack {
                Button("Дашборд…") {
                    openWindow(id: DashboardView.windowID)
                    bringToFront()
                }
                .keyboardShortcut("d")
                Spacer()
                Button("Вийти") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .frame(width: 320)
    }
}

/// A service's name and what it does. Phase 2 adds its health dot and state; phase 4 its pause switch.
struct ServiceRow: View {
    let service: ServiceInfo
    var compact = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name).font(compact ? .body : .headline)
                if !compact {
                    Text(service.role).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(service.kind.rawValue)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
