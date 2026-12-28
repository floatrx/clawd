import Foundation
import Observation

/// Polls every service's health and the knob's status. One instance for the app; the views observe it.
@MainActor
@Observable
final class Monitor {
    static let shared = Monitor()
    static let interval: Duration = .seconds(5)

    private(set) var health: [String: Health] = [:]
    private(set) var knob: KnobStatus?
    private(set) var checkedAt: Date?
    private var loop: Task<Void, Never>?

    func health(of service: ServiceInfo) -> Health { health[service.id] ?? .unknown }

    /// The worst level across services — what the menu bar icon will show (phase 3).
    var worst: Health.Level { health.values.map(\.level).max() ?? .unknown }

    /// Services red right now, for the menu bar badge.
    var failedCount: Int { health.values.filter { $0.level == .failed }.count }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: Monitor.interval)
            }
        }
    }

    func refresh() async {
        if !Snapshot.active { await Pauses.shared.tick() }
        let knob = KnobStatus.load()
        let pauses = Pauses.shared.paused
        let supervisor = Supervisor.shared
        var children: [String: Probes.Child] = [:]
        for service in Catalogue.services where supervisor.owns(service.id) {
            children[service.id] = Probes.Child(state: supervisor.state(service.id), lastExit: supervisor.lastExit[service.id])
        }
        let results = await withTaskGroup(of: (String, Health).self) { group in
            for service in Catalogue.services {
                let pause = pauses[service.id], child = children[service.id]
                group.addTask { (service.id, await Probes.check(service, knob: knob, pause: pause, child: child)) }
            }
            var out: [String: Health] = [:]
            for await (id, health) in group { out[id] = health }
            return out
        }
        if results != health { health = results }
        if knob != self.knob { self.knob = knob }
        if !Snapshot.active { Alerts.shared.update(results) }
        checkedAt = Date()
    }
}
