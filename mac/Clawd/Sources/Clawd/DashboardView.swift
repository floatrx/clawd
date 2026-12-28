import SwiftUI

/// The dashboard window: services on the left, the selected one's details on the right.
/// Phase 2 fills in health and the knob card, phase 6 the log tail.
struct DashboardView: View {
    static let windowID = "dashboard"

    @State private var selection: ServiceInfo.ID? = Catalogue.services.first?.id

    var body: some View {
        NavigationSplitView {
            List(Catalogue.services, selection: $selection) { service in
                ServiceRow(service: service, compact: true)
                    .padding(.vertical, 2)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 240)
        } detail: {
            if let service = Catalogue.services.first(where: { $0.id == selection }) {
                ServiceDetail(service: service)
            } else {
                Text("Вибери сервіс").foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 620, minHeight: 380)
    }
}

private struct ServiceDetail: View {
    let service: ServiceInfo

    var body: some View {
        Form {
            Section {
                LabeledContent("Що робить", value: service.role)
                LabeledContent("Як запущений", value: service.kind.rawValue)
                if let label = service.label {
                    LabeledContent("launchd", value: label)
                }
                if let log = service.log {
                    LabeledContent("Лог") {
                        Text(log.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(service.name)
    }
}
