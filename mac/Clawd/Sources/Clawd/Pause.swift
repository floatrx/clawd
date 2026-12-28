import Foundation
import IOKit.ps

/// Pausing and restarting services (.work/plans/clawd-hub.md § Pause). Phase 4 drives what runs them today — launchd
/// for relay / tunnel / renew, Hammerspoon for the bridge; phase 5 moves the first three into the hub.
/// State: ~/.config/orca-deck/hub.json, so a pause survives a hub restart and a Mac reboot.
@MainActor
@Observable
final class Pauses {
    static let shared = Pauses()

    enum Reason: String, Codable { case user, all, battery }

    struct Entry: Codable, Equatable {
        var until: Date?  // nil = until resumed by hand (or, for battery, until the Mac is on power again)
        var reason: Reason
    }

    struct Saved: Codable {
        var paused: [String: Entry] = [:]
        var pauseOnBattery = false
    }

    enum Duration: CaseIterable, Identifiable {
        case hour, morning, forever
        var id: Self { self }
        var title: String {
            switch self {
            case .hour: "на 1 годину"
            case .morning: "до ранку (08:00)"
            case .forever: "поки не відновлю"
            }
        }
        var until: Date? {
            switch self {
            case .hour: return Date().addingTimeInterval(3600)
            case .morning:
                let calendar = Calendar.current
                let eight = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: Date()) ?? Date()
                return eight > Date() ? eight : calendar.date(byAdding: .day, value: 1, to: eight)
            case .forever: return nil
            }
        }
    }

    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/orca-deck/hub.json")

    private(set) var paused: [String: Entry] = [:]
    /// The user resumed by hand while on battery: do not pause again until the Mac has been on power.
    private var batteryDismissed = false
    var pauseOnBattery = false { didSet { if pauseOnBattery != oldValue { save() } } }

    private init() {
        if let data = try? Data(contentsOf: Self.url), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            paused = saved.paused
            pauseOnBattery = saved.pauseOnBattery
        }
    }

    static let pausable: [ServiceInfo] = Catalogue.services.filter { $0.kind != .onDemand }

    func entry(_ service: ServiceInfo) -> Entry? { paused[service.id] }
    var allPaused: Bool { Self.pausable.allSatisfy { paused[$0.id] != nil } }
    var anyPaused: Bool { !paused.isEmpty }

    // MARK: actions

    func pause(_ service: ServiceInfo, until: Date?, reason: Reason = .user) async {
        paused[service.id] = Entry(until: until, reason: reason)
        save()
        await Control.stop(service)
    }

    func resume(_ service: ServiceInfo, automatic: Bool = false) async {
        guard let entry = paused.removeValue(forKey: service.id) else { return }
        if entry.reason == .battery && !automatic { batteryDismissed = true }
        save()
        await Control.start(service)
    }

    func pauseAll(until: Date?, reason: Reason = .all) async {
        for service in Self.pausable where paused[service.id] == nil {
            await pause(service, until: until, reason: reason)
        }
    }

    /// Resumes what "all" (or the battery) paused; a service paused on its own stays paused, unless `everything`.
    func resumeAll(everything: Bool = true, reason: Reason? = nil) async {
        for service in Self.pausable {
            guard let entry = paused[service.id] else { continue }
            if let reason, entry.reason != reason { continue }
            if !everything && entry.reason == .user { continue }
            await resume(service)
        }
    }

    func restart(_ service: ServiceInfo) async {
        guard paused[service.id] == nil else { return }
        await Control.restart(service)
    }

    /// Called on each monitor tick: ends expired pauses, follows the power source, and keeps paused services stopped
    /// (launchd starts them at login, Hammerspoon's autoload starts the bridge).
    func tick() async {
        await runCommand()
        for (id, entry) in paused {
            if let until = entry.until, until <= Date(), let service = Catalogue.services.first(where: { $0.id == id }) {
                await resume(service, automatic: true)
            }
        }
        let onBattery = Power.onBattery
        if !onBattery { batteryDismissed = false }
        let batteryPaused = paused.values.contains { $0.reason == .battery }
        if pauseOnBattery && onBattery && !batteryPaused && !allPaused && !batteryDismissed {
            await pauseAll(until: nil, reason: .battery)
        } else if batteryPaused && (!onBattery || !pauseOnBattery) {
            for service in Self.pausable where paused[service.id]?.reason == .battery {
                await resume(service, automatic: true)
            }
        }
        for service in Self.pausable where paused[service.id] != nil {
            if await Control.isRunning(service) { await Control.stop(service) }
        }
    }

    /// `Clawd --cmd <verb> <service|all> [minutes]` drops a command file; the running hub takes it on its next tick.
    /// Verbs: pause, resume, restart. For tests and scripts (e.g. pause the relay before flashing over USB).
    static let commandURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/orca-deck/hub-command.json")

    struct Command: Codable { var verb: String; var target: String; var minutes: Double? }

    private func runCommand() async {
        guard let data = try? Data(contentsOf: Self.commandURL) else { return }
        try? FileManager.default.removeItem(at: Self.commandURL)
        guard let command = try? JSONDecoder().decode(Command.self, from: data) else { return }
        let until = command.minutes.map { Date().addingTimeInterval($0 * 60) }
        let service = Catalogue.services.first { $0.id == command.target }
        FileHandle.standardError.write("command: \(command.verb) \(command.target)\n".data(using: .utf8)!)
        switch (command.verb, command.target) {
        case ("pause", "all"): await pauseAll(until: until)
        case ("resume", "all"): await resumeAll()
        case ("pause", _): if let service, service.kind != .onDemand { await pause(service, until: until) }
        case ("resume", _): if let service { await resume(service) }
        case ("restart", _): if let service { await restart(service) }
        case ("renew-now", _): Supervisor.shared.runNow("renew", extra: ["--force"])
        case ("route", _):
            if let path = command.target.split(separator: " ").first, let value = command.target.split(separator: " ").last {
                RouteFlags.shared.set(String(path), String(value))
                FileHandle.standardError.write("route \(path) → \(value)\n".data(using: .utf8)!)
            }
        case ("front", "on"): await BridgeFront.shared.turnOn()
        case ("front", "off"): await BridgeFront.shared.turnOff()
        case ("poller", "hub"), ("poller", "lua"):
            // Who polls for ntfy and the day file: the Lua bridge reads the key on its next poll, the hub on its own.
            let ok = BridgeFront.setConfig("hubPolls", command.target == "hub")
            FileHandle.standardError.write("poller → \(command.target)\(ok ? "" : " failed: cannot write bridge.json")\n".data(using: .utf8)!)
        case ("test-event", _): await BridgeState.shared.testEvent(command.target)
        case ("adopt", _), ("release", _):
            guard let service else { break }
            do {
                if command.verb == "adopt" { try await Supervisor.shared.adopt(service) }
                else { try await Supervisor.shared.release(service) }
                FileHandle.standardError.write("\(command.verb) \(service.id): done\n".data(using: .utf8)!)
            } catch {
                FileHandle.standardError.write("\(command.verb) \(service.id) failed: \(error)\n".data(using: .utf8)!)
            }
        default: break
        }
    }

    private func save() {
        let saved = Saved(paused: paused, pauseOnBattery: pauseOnBattery)
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? data.write(to: Self.url, options: .atomic)
    }
}

enum Power {
    /// True while the Mac draws from its battery.
    static var onBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
    }
}

/// Start / stop / restart for each service by how it runs today. Exact labels and paths only — never by pattern.
@MainActor
enum Control {
    private static let uid = getuid()
    private static let hs = "/opt/homebrew/bin/hs"
    private static let bridgeFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Projects/Floatrx/clawd/bridge/bridge.lua").path

    static func stop(_ service: ServiceInfo) async {
        if Supervisor.shared.owns(service.id) {
            Supervisor.shared.stop(service.id, wait: true)
        } else if let label = service.label {
            _ = await Shell.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"], timeout: 15)
        } else if service.id == "bridge", BridgeFront.shared.ownsBridge {
            await BridgeFront.shared.pauseServing()
        } else if service.id == "bridge" {
            _ = await hammerspoon("pcall(function() orcaDeck.stop() end); if deckBridge then deckBridge.stop() end; return 'stopped'")
        }
    }

    static func start(_ service: ServiceInfo) async {
        if Supervisor.shared.owns(service.id) {
            Supervisor.shared.launch(service.id)
        } else if let label = service.label {
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/LaunchAgents/\(label).plist").path
            _ = await Shell.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plist], timeout: 15)
        } else if service.id == "bridge", BridgeFront.shared.ownsBridge {
            await BridgeFront.shared.resumeServing()
        } else if service.id == "bridge" {
            _ = await hammerspoon("return dofile('\(bridgeFile)')")
        }
    }

    static func restart(_ service: ServiceInfo) async {
        if Supervisor.shared.owns(service.id) {
            Supervisor.shared.restart(service.id)
        } else if let label = service.label {
            _ = await Shell.run("/bin/launchctl", ["kickstart", "-k", "gui/\(uid)/\(label)"], timeout: 15)
        } else if service.id == "bridge", BridgeFront.shared.ownsBridge {
            await BridgeFront.shared.pauseServing()
            await BridgeFront.shared.resumeServing()
        } else if service.id == "bridge" {
            // The safe reload (CLAUDE.md § Bridge): the spike bridge first, or bridge.lua refuses to load.
            _ = await hammerspoon("pcall(function() orcaDeck.stop() end); if deckBridge then deckBridge.stop() end; return dofile('\(bridgeFile)')")
        }
    }

    static func isRunning(_ service: ServiceInfo) async -> Bool {
        if Supervisor.shared.owns(service.id) {
            switch Supervisor.shared.state(service.id) {
            case .stopped, .flapping: return false
            default: return true
            }
        }
        if let label = service.label {
            let job = await Probes.job(label)
            // renew is a timer job: loaded is what matters (it is "running" only for its few seconds).
            return service.id == "renew" ? job.loaded : (job.loaded && job.running)
        }
        if service.id == "bridge" { return BridgeFront.shared.ownsBridge ? BridgeFront.shared.isServing : Shell.portOpen(7352) }
        return false
    }

    /// `hs -c` with stdin closed and a time limit (CLAUDE.md: without </dev/null the hs CLI can wait forever).
    private static func hammerspoon(_ lua: String) async -> String {
        guard FileManager.default.isExecutableFile(atPath: hs) else { return "" }
        return await Shell.run(hs, ["-c", lua], timeout: 10).1
    }
}
