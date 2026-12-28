import SwiftUI

/// The quick menu under the menu-bar icon: the knob in one line, one row per service, then the dashboard and quit.
struct MenuView: View {
    @Environment(\.openWindow) private var openWindow
    var monitor = Monitor.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Clawd")
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.top, 10)

            KnobLine(knob: monitor.knob)
                .padding(.horizontal, 12)
                .padding(.top, 2)
                .padding(.bottom, 8)

            ForEach(Catalogue.services) { service in
                HStack {
                    ServiceRow(service: service, health: monitor.health(of: service), compact: true)
                    ServiceActions(service: service)
                }
                .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }

            Divider().padding(.vertical, 6)

            PauseAllControls()
                .padding(.horizontal, 12)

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
        .frame(width: 340)
    }
}

/// "Шайба · BLE · 55 % · −84 dBm", or why there is nothing to say.
struct KnobLine: View {
    let knob: KnobStatus?
    /// Off where "Шайба" is already the row's title (the dashboard sidebar).
    var named = true

    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary).lineLimit(1)
    }

    private var text: String {
        var parts = named ? ["Шайба"] : []
        guard let knob, let silence = knob.silence else { return (parts + ["ще нічого не чути"]).joined(separator: " · ") }
        guard knob.isLinked else { return (parts + ["мовчить \(Format.ago(silence))"]).joined(separator: " · ") }
        parts.append(knob.link?.uppercased() ?? "?")
        if let battery = knob.battery { parts.append(battery.usb ? "USB" : "\(battery.percent ?? 0) %") }
        if let rssi = knob.ble?.rssi { parts.append("\(rssi) dBm") }
        return parts.joined(separator: " · ")
    }
}

/// A service's health dot, name and summary.
struct ServiceRow: View {
    let service: ServiceInfo
    let health: Health
    var compact = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HealthDot(level: health.level)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name).font(compact ? .body : .headline)
                Text(health.summary)
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(health.level == .failed ? .red : .secondary)
                    .lineLimit(compact ? 1 : 2)
            }
            Spacer(minLength: 0)
        }
    }
}

struct HealthDot: View {
    let level: Health.Level

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .accessibilityLabel(label)
    }

    private var color: Color {
        switch level {
        case .unknown: .secondary.opacity(0.4)
        case .ok: .green
        case .paused, .warning: .yellow
        case .failed: .red
        }
    }

    private var label: String {
        switch level {
        case .unknown: "невідомо"
        case .ok: "працює"
        case .paused: "на паузі"
        case .warning: "попередження"
        case .failed: "збій"
        }
    }
}
