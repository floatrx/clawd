import Darwin
import Foundation

/// Phase 5 (.work/plans/clawd-hub.md): the hub runs relay / tunnel / renew itself instead of launchd.
///
/// A service moves in with `Clawd --cmd adopt <id>`: the hub copies the LaunchAgent's program, environment, interval
/// and log, boots the agent out, waits until launchd lets it go, keeps the plist in ~/.config/orca-deck/old-agents/
/// and starts the program as its own child. `Clawd --cmd release <id>` undoes it (child stopped, plist back, loaded).
/// Children are tracked by exact PID in hub-children.json; a hub killed with SIGKILL leaves them running, so the next
/// hub stops those exact PIDs (after checking the executable path) before it starts its own — never by pattern.
@MainActor
@Observable
final class Supervisor {
    static let shared = Supervisor()

    /// What a LaunchAgent ran, kept in hub.json once the hub owns the service.
    struct Spec: Codable, Equatable {
        var program: [String]
        var env: [String: String]
        var interval: Int?  // a timer job (renew): run every N s, never two at once
        var log: String
    }

    enum State: Equatable {
        case stopped
        case running(pid: Int32, since: Date)
        case waiting(until: Date)      // a timer job between runs
        case restarting(at: Date, exit: Int32)
        case flapping(exit: Int32)     // 3 exits in 2 min: not restarted until the user does it
    }

    static let flapExits = 3
    static let flapWindow: TimeInterval = 120
    private static let backoff: [TimeInterval] = [1, 5, 30]

    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let config = home.appendingPathComponent(".config/orca-deck")
    private static let specsURL = config.appendingPathComponent("hub-owned.json")
    private static let pidsURL = config.appendingPathComponent("hub-children.json")
    private static let backupDir = config.appendingPathComponent("old-agents")

    private(set) var specs: [String: Spec] = [:]
    private(set) var states: [String: State] = [:]
    private(set) var lastExit: [String: Int32] = [:]
    private var processes: [String: Process] = [:]
    private var exits: [String: [Date]] = [:]
    private var stopping: Set<String> = []
    private var timers: [String: Task<Void, Never>] = [:]

    private init() {
        if let data = try? Data(contentsOf: Self.specsURL),
           let saved = try? JSONDecoder().decode([String: Spec].self, from: data) {
            specs = saved
        }
    }

    func owns(_ id: String) -> Bool { specs[id] != nil }
    func state(_ id: String) -> State {
        if Snapshot.active { return Self.runningHubState(id) }
        return states[id] ?? .stopped
    }

    /// A snapshot run is a separate process with no children: it reads the running hub's PIDs instead.
    private static func runningHubState(_ id: String) -> State {
        guard let data = try? Data(contentsOf: pidsURL),
              let saved = try? JSONDecoder().decode([String: [String: String]].self, from: data),
              let pid = saved[id]?["pid"].flatMap({ Int32($0) }), kill(pid, 0) == 0,
              executablePath(pid) == saved[id]?["exe"] else { return .stopped }
        return .running(pid: pid, since: Date())
    }

    // MARK: lifecycle

    /// On hub start: stop children an earlier hub left behind, then start every owned service that is not paused.
    func start(paused: Set<String>) {
        reapOrphans()
        for id in specs.keys.sorted() where !paused.contains(id) { launch(id) }
    }

    /// On quit: children go down with the hub (the relay must not outlive it, or the next hub would start a second).
    func stopAll() {
        for id in processes.keys { stop(id, wait: true) }
    }

    func launch(_ id: String) {
        guard let spec = specs[id], processes[id] == nil else { return }
        stopping.remove(id)
        if let interval = spec.interval {
            scheduleTimer(id, every: TimeInterval(interval))
        } else {
            spawn(id, spec)
        }
    }

    func stop(_ id: String, wait: Bool = false) {
        stopping.insert(id)
        timers.removeValue(forKey: id)?.cancel()
        guard let process = processes[id] else { states[id] = .stopped; return }
        process.terminate()
        if wait {
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning && Date() < deadline { usleep(50_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// One extra run of a timer job now, with extra arguments (renew `--force`: renew the signature and install on the
    /// watch even when it is not due). Ignored while a run is still going.
    func runNow(_ id: String, extra: [String] = []) {
        guard let spec = specs[id], processes[id] == nil else { return }
        stopping.remove(id)
        spawn(id, spec, extra: extra)
    }

    func isBusy(_ id: String) -> Bool { processes[id] != nil }

    func restart(_ id: String) {
        exits[id] = []
        if processes[id] != nil {
            stop(id, wait: true)
            processes[id] = nil
        }
        stopping.remove(id)
        launch(id)
    }

    // MARK: children

    private func spawn(_ id: String, _ spec: Spec, extra: [String] = []) {
        guard let program = spec.program.first else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = Array(spec.program.dropFirst()) + extra
        var env = ProcessInfo.processInfo.environment
        env.merge(spec.env) { _, new in new }
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        if let log = Self.appendHandle(spec.log) {
            process.standardOutput = log
            process.standardError = log
        }
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            Task { @MainActor in Supervisor.shared.exited(id, status: status, process: finished) }
        }
        do {
            try process.run()
        } catch {
            Self.note(spec.log, "clawd hub: cannot start \(program): \(error.localizedDescription)")
            states[id] = .flapping(exit: -1)
            return
        }
        processes[id] = process
        states[id] = .running(pid: process.processIdentifier, since: Date())
        savePids()
    }

    private func exited(_ id: String, status: Int32, process: Process) {
        guard processes[id] === process else { return }
        processes[id] = nil
        lastExit[id] = status
        savePids()
        if stopping.contains(id) { states[id] = .stopped; return }
        if let interval = specs[id]?.interval {  // a timer job's run is over: wait for the next one
            states[id] = .waiting(until: Date().addingTimeInterval(TimeInterval(interval)))
            return
        }
        let now = Date()
        var recent = (exits[id] ?? []).filter { now.timeIntervalSince($0) < Self.flapWindow }
        recent.append(now)
        exits[id] = recent
        if recent.count >= Self.flapExits {
            states[id] = .flapping(exit: status)
            if let log = specs[id]?.log { Self.note(log, "clawd hub: \(id) exited \(recent.count)× in 2 min — not restarting") }
            return
        }
        let delay = Self.backoff[min(recent.count - 1, Self.backoff.count - 1)]
        states[id] = .restarting(at: now.addingTimeInterval(delay), exit: status)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            if case .restarting = self.states[id], !self.stopping.contains(id) { self.launch(id) }
        }
    }

    /// A timer job (renew): first run now, then every interval; a run still going when the next is due is skipped.
    private func scheduleTimer(_ id: String, every interval: TimeInterval) {
        timers[id]?.cancel()
        timers[id] = Task { @MainActor in
            while !Task.isCancelled {
                if self.processes[id] == nil, let spec = self.specs[id] { self.spawn(id, spec) }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    // MARK: adopt / release

    enum MoveError: Error, CustomStringConvertible {
        case noPlist(String), stillLoaded(String), badPlist(String)
        var description: String {
            switch self {
            case .noPlist(let p): "no plist at \(p)"
            case .stillLoaded(let l): "launchd still holds \(l)"
            case .badPlist(let p): "cannot read \(p)"
            }
        }
    }

    /// The LaunchAgent → the hub. The relay's executable moves to Contents/Helpers/KnobRelay, so Bluetooth belongs to
    /// Clawd.app (its Info.plist carries the usage text).
    func adopt(_ service: ServiceInfo) async throws {
        guard let label = service.label, !owns(service.id) else { return }
        let plist = Self.home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        guard FileManager.default.fileExists(atPath: plist.path) else { throw MoveError.noPlist(plist.path) }
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              var program = dict["ProgramArguments"] as? [String] else { throw MoveError.badPlist(plist.path) }
        if service.id == "relay", program.first?.hasSuffix("/KnobRelay") == true {
            program[0] = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/KnobRelay").path
        }
        let spec = Spec(program: program,
                        env: dict["EnvironmentVariables"] as? [String: String] ?? [:],
                        interval: dict["StartInterval"] as? Int,
                        log: dict["StandardErrorPath"] as? String ?? dict["StandardOutPath"] as? String
                            ?? service.log?.path ?? "/dev/null")

        _ = await Shell.run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"], timeout: 15)
        var gone = false
        for _ in 0..<40 {  // bootout returns before the job is gone; never run the agent and the child together
            if !(await Probes.job(label)).loaded { gone = true; break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard gone else { throw MoveError.stillLoaded(label) }

        try? FileManager.default.createDirectory(at: Self.backupDir, withIntermediateDirectories: true)
        let backup = Self.backupDir.appendingPathComponent(plist.lastPathComponent)
        try? FileManager.default.removeItem(at: backup)
        try FileManager.default.copyItem(at: plist, to: backup)
        try FileManager.default.removeItem(at: plist)  // the exact file; the copy is in old-agents/

        specs[service.id] = spec
        saveSpecs()
        Self.note(spec.log, "clawd hub: took over \(label) from launchd")
        launch(service.id)
    }

    /// The hub → the LaunchAgent again (rollback).
    func release(_ service: ServiceInfo) async throws {
        guard let label = service.label, owns(service.id) else { return }
        stop(service.id, wait: true)
        processes[service.id] = nil
        let backup = Self.backupDir.appendingPathComponent("\(label).plist")
        let plist = Self.home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        guard FileManager.default.fileExists(atPath: backup.path) else { throw MoveError.noPlist(backup.path) }
        if !FileManager.default.fileExists(atPath: plist.path) { try FileManager.default.copyItem(at: backup, to: plist) }
        if let log = specs[service.id]?.log { Self.note(log, "clawd hub: gave \(label) back to launchd") }
        specs[service.id] = nil
        states[service.id] = nil
        saveSpecs()
        _ = await Shell.run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plist.path], timeout: 15)
    }

    // MARK: files

    private func saveSpecs() {
        guard let data = try? JSONEncoder().encode(specs) else { return }
        try? data.write(to: Self.specsURL, options: .atomic)
    }

    private func savePids() {
        var pids: [String: [String: String]] = [:]
        for (id, process) in processes {
            // The kernel's path, not the program we asked for: a script runs as /bin/zsh, and the orphan check compares this.
            let pid = process.processIdentifier
            pids[id] = ["pid": "\(pid)", "exe": Self.executablePath(pid) ?? process.executableURL?.path ?? ""]
        }
        guard let data = try? JSONEncoder().encode(pids) else { return }
        try? data.write(to: Self.pidsURL, options: .atomic)
    }

    /// Children of an earlier hub that died hard: stop exactly those PIDs, and only if each still runs the recorded
    /// executable (a PID can be reused by another program).
    private func reapOrphans() {
        guard let data = try? Data(contentsOf: Self.pidsURL),
              let saved = try? JSONDecoder().decode([String: [String: String]].self, from: data) else { return }
        for (id, entry) in saved {
            guard let pid = entry["pid"].flatMap({ Int32($0) }), let exe = entry["exe"], !exe.isEmpty,
                  Self.executablePath(pid) == exe else { continue }
            kill(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(5)
            while kill(pid, 0) == 0 && Date() < deadline { usleep(100_000) }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
            FileHandle.standardError.write("reaped \(id) pid \(pid) left by an earlier hub\n".data(using: .utf8)!)
        }
        try? FileManager.default.removeItem(at: Self.pidsURL)
    }

    static func executablePath(_ pid: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    private static func appendHandle(_ path: String) -> FileHandle? {
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let handle = FileHandle(forWritingAtPath: path) else { return nil }
        handle.seekToEndOfFile()
        return handle
    }

    /// One line in a service's own log, so the move shows up where its history is.
    static func note(_ path: String, _ text: String) {
        guard let handle = appendHandle(path) else { return }
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        handle.write("\(stamp) \(text)\n".data(using: .utf8)!)
        try? handle.close()
    }
}
