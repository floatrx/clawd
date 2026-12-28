import Foundation

/// How a service runs today. Phase 5 of the plan moves relay, tunnel and renew from launchd into the hub itself.
enum ServiceKind: String {
    case launchAgent = "LaunchAgent"
    case hammerspoon = "Hammerspoon"
    /// Served by the hub itself (the bridge since step 9 of clawd-hub-bridge.md).
    case hub = "хаб Clawd"
    case onDemand = "на вимогу"
}

/// One of the knob's Mac-side services, as the hub lists it. Phase 1: a static catalogue, no health yet.
struct ServiceInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let role: String
    let kind: ServiceKind
    /// The launchd label, for the services launchd still runs.
    let label: String?
    let log: URL?
}

enum Catalogue {
    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static func userLog(_ name: String) -> URL {
        home.appendingPathComponent("Library/Logs/\(name)")
    }

    static let services: [ServiceInfo] = [
        ServiceInfo(id: "relay", name: "Релей", role: "BLE до шайби (KnobRelay + knob-bridge-relay.py)",
                    kind: .launchAgent, label: "com.floatrx.knob-relay", log: userLog("knob-relay.log")),
        ServiceInfo(id: "bridge", name: "Міст", role: "API для шайби й годинника, порти 7352 / 7353",
                    kind: .hub, label: nil, log: URL(fileURLWithPath: "/tmp/orca-deck-bridge.log")),
        ServiceInfo(id: "tunnel", name: "Тунель", role: "cloudflared: віддалений режим і годинник поза домом",
                    kind: .launchAgent, label: "com.floatrx.apex-tunnel", log: userLog("apex-tunnel.log")),
        ServiceInfo(id: "renew", name: "Підпис Apex", role: "щотижневе продовження підпису годинника",
                    kind: .launchAgent, label: "com.floatrx.apex-renew", log: userLog("apex-renew.log")),
        ServiceInfo(id: "calendar", name: "Календар", role: "Clawd Calendar: наступна зустріч для шайби",
                    kind: .onDemand, label: nil, log: nil),
        ServiceInfo(id: "wifi", name: "Wi-Fi Мака", role: "Clawd Wi-Fi: мережа Мака для шайби",
                    kind: .onDemand, label: nil, log: nil),
    ]
}
