import SwiftUI

/// The dashboard window: the knob and the services on the left, the selected one's details on the right.
/// Each detail has two tabs: its state and its log (phase 6).
struct DashboardView: View {
    static let windowID = "dashboard"
    static let knobID = "knob"

    enum Tab: String, CaseIterable, Identifiable {
        case state = "Стан", log = "Лог"
        var id: Self { self }
    }

    var monitor = Monitor.shared
    @State private var selection: String?
    @State private var tab: Tab

    init(selection: String = DashboardView.knobID, tab: Tab = .state) {
        _selection = State(initialValue: selection)
        _tab = State(initialValue: tab)
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Пристрій") {
                    HStack(spacing: 8) {
                        HealthDot(level: (monitor.knob?.isLinked ?? false) ? .ok : .warning)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Шайба")
                            KnobLine(knob: monitor.knob, named: false).font(.caption)
                        }
                    }
                    .tag(DashboardView.knobID)
                }
                Section("Сервіси") {
                    ForEach(Catalogue.services) { service in
                        ServiceRow(service: service, health: monitor.health(of: service), compact: true)
                            .padding(.vertical, 2)
                            .tag(service.id)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 250, ideal: 270)
        } detail: {
            detail
                .toolbar {
                    if logURL != nil {
                        Picker("Вкладка", selection: $tab) {
                            ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 140)
                    }
                }
        }
        .frame(minWidth: 680, minHeight: 420)
    }

    private var relayLog: URL? { Catalogue.services.first { $0.id == "relay" }?.log }

    /// The knob's log is the relay log's own knob lines.
    private var logURL: URL? {
        selection == DashboardView.knobID ? relayLog : Catalogue.services.first { $0.id == selection }?.log
    }

    @ViewBuilder private var detail: some View {
        if tab == .log, let url = logURL {
            LogPanel(url: url, only: selection == DashboardView.knobID ? "knob (" : nil)
                .navigationTitle(selection == DashboardView.knobID ? "Шайба · лог" : "\(name) · лог")
        } else if selection == DashboardView.knobID {
            KnobCard(knob: monitor.knob)
        } else if let service = Catalogue.services.first(where: { $0.id == selection }) {
            ServiceDetail(service: service, health: monitor.health(of: service))
        } else {
            Text("Вибери сервіс").foregroundStyle(.secondary)
        }
    }

    private var name: String { Catalogue.services.first { $0.id == selection }?.name ?? "" }
}

private struct ServiceDetail: View {
    let service: ServiceInfo
    let health: Health

    var body: some View {
        Form {
            Section {
                LabeledContent("Стан") {
                    HStack(spacing: 6) {
                        HealthDot(level: health.level)
                        Text(health.summary).multilineTextAlignment(.trailing)
                    }
                }
                ForEach(Array(health.facts.enumerated()), id: \.offset) { _, fact in
                    LabeledContent(fact.0) { Text(fact.1).textSelection(.enabled).multilineTextAlignment(.trailing) }
                }
            }
            if service.kind != .onDemand {
                Section {
                    LabeledContent("Керування") { ServiceActions(service: service) }
                    if service.id == "renew" { RenewNowRow() }
                }
            }
            Section {
                LabeledContent("Що робить", value: service.role)
                LabeledContent("Як запущений", value: Supervisor.shared.owns(service.id) ? "хабом" : service.kind.rawValue)
                if let log = service.log {
                    LabeledContent("Лог") {
                        Text(log.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(service.name)
    }
}

/// The knob's own state, from knob-status.json.
struct KnobCard: View {
    let knob: KnobStatus?

    var body: some View {
        Form {
            if let knob {
                Section("Зв'язок") {
                    LabeledContent("Канал", value: knob.isLinked ? (knob.link?.uppercased() ?? "?") : "нема")
                    if let silence = knob.silence { LabeledContent("Останній рядок", value: Format.ago(silence)) }
                    if let ble = knob.ble {
                        if let rssi = ble.rssi { LabeledContent("Сигнал BLE", value: "\(rssi) dBm") }
                        if let drops = ble.drops {
                            LabeledContent("Обриви BLE", value: "\(drops)" + (ble.lastDrop.map { " · остання причина \($0.replacingOccurrences(of: "last ", with: ""))" } ?? ""))
                        }
                    }
                }
                Section("Живлення") {
                    if let battery = knob.battery {
                        LabeledContent("Батарея", value: battery.usb ? "від USB (заряджається)" : "\(battery.percent ?? 0) %")
                        LabeledContent("Напруга", value: String(format: "%.2f В", Double(battery.mv) / 1000))
                    }
                    if let uptime = knob.uptime { LabeledContent("Працює", value: Format.duration(uptime)) }
                }
                Section("Прошивка") {
                    if let fw = knob.fw {
                        LabeledContent("Збірка", value: "\(fw.sha) · \(fw.slot)")
                    } else {
                        LabeledContent("Збірка", value: "з'явиться після наступного старту шайби")
                    }
                    if let boot = knob.boot {
                        LabeledContent("Старт #\(boot.n)", value: "\(boot.reason) · \(Format.date(boot.at))")
                    }
                    if let crash = knob.crash {
                        LabeledContent("Останній краш", value: Format.date(crash.at))
                        Text(([crash.note] + crash.symbols).joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else {
                        LabeledContent("Останній краш", value: "не зафіксовано")
                    }
                }
            } else {
                Text("Релей ще не записав knob-status.json").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Шайба")
    }
}
