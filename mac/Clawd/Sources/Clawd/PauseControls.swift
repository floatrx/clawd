import SwiftUI

/// Runs a pause action, then checks again at once so the row changes without waiting for the next 5 s tick.
@MainActor
func act(_ action: @escaping @MainActor () async -> Void) {
    Task {
        await action()
        await Monitor.shared.refresh()
    }
}

/// The trailing control of a service row: ▶ resume when paused, else a ⏸ menu (durations + restart).
struct ServiceActions: View {
    let service: ServiceInfo
    var pauses = Pauses.shared

    var body: some View {
        if service.kind == .onDemand {
            EmptyView()
        } else if pauses.entry(service) != nil {
            Button { act { await pauses.resume(service) } } label: { Image(systemName: "play.fill") }
                .buttonStyle(.borderless)
                .help("Відновити")
                .accessibilityLabel("Відновити \(service.name)")
        } else {
            Menu {
                Section("Пауза") {
                    ForEach(Pauses.Duration.allCases) { duration in
                        Button(duration.title) { act { await pauses.pause(service, until: duration.until) } }
                    }
                }
                if service.id == "renew" {
                    Button("Продовжити підпис і поставити на годинник") { act { Supervisor.shared.runNow("renew", extra: ["--force"]) } }
                } else {
                    Button("Перезапустити") { act { await pauses.restart(service) } }
                }
            } label: {
                Image(systemName: "pause.fill")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Пауза або перезапуск")
            .accessibilityLabel("Пауза \(service.name)")
        }
    }
}

/// «Пауза всього» with durations, or «Відновити все»; and the battery switch.
struct PauseAllControls: View {
    var pauses = Pauses.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if pauses.anyPaused {
                Button {
                    act { await pauses.resumeAll() }
                } label: {
                    Label("Відновити все", systemImage: "play.fill")
                }
            } else {
                Menu {
                    ForEach(Pauses.Duration.allCases) { duration in
                        Button(duration.title) { act { await pauses.pauseAll(until: duration.until) } }
                    }
                } label: {
                    Label("Пауза всього", systemImage: "pause.fill")
                }
                .fixedSize()
            }
            Toggle("Пауза, коли Мак на батареї", isOn: Binding(
                get: { pauses.pauseOnBattery },
                set: { value in act { pauses.pauseOnBattery = value } }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
        }
    }
}

/// The Apex row's main action: renew the watch signature and install the app now (`renew-apex-watch-signing.sh
/// --force`). The watch must be awake and unlocked; the script retries while it sleeps. Progress is in the log tab.
struct RenewNowRow: View {
    var supervisor = Supervisor.shared

    var body: some View {
        let busy = supervisor.isBusy("renew")
        HStack {
            Button {
                act { supervisor.runNow("renew", extra: ["--force"]) }
            } label: {
                Label("Продовжити підпис і поставити на годинник", systemImage: "applewatch")
            }
            .disabled(busy || !supervisor.owns("renew"))
            if busy {
                ProgressView().controlSize(.small)
                Text("триває… підніми зап'ястя й розблокуй годинник").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
