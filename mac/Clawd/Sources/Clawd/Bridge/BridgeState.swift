import AsyncHTTPClient
import ClawdCore
import Darwin
import Foundation

/// The bridge's live state in Swift (.work/plans/clawd-hub-bridge.md step 4): Orca polled every 1.5 s through its
/// runtime socket (`worktree.ps`, the RPC behind `orca worktree ps`) — no CLI process per poll as the Lua bridge
/// spawns — worktrees normalised by `Core.worktreesOf`, done / attention events in a 100-event log, the LAN URLs.
/// ntfy and the day file come from here once bridge.json `hubPolls` is true (step 9); the Lua bridge reads the same key
/// on every poll and stops polling, so exactly one side publishes. `Clawd --cmd poller hub|lua` flips it.
actor BridgeState {
    static let shared = BridgeState()
    static let pollSeconds = 1.5
    static let eventCapacity = 100
    static let lanRefreshSeconds = 10.0
    static let remotePort = 7353

    private(set) var worktrees: [Worktree] = []
    /// paneKey → Orca's own 200-character cut of the last assistant message (the agent detail's fallback).
    private(set) var rawLast: [String: String] = [:]
    private var buckets: [String: String] = [:]
    private var activeId: String?
    private let events = Core.newEventLog(Int(Date().timeIntervalSince1970 * 1000), BridgeState.eventCapacity)
    private var lanURLs: [String] = []
    private var lanAt: Date = .distantPast
    private(set) var lastPoll: Date?
    private(set) var lastError: String?
    private var loop: Task<Void, Never>?
    private let orca = OrcaClient(timeout: 10)

    func start() {
        guard loop == nil else { return }
        loop = Task {
            while !Task.isCancelled {
                await poll()
                try? await Task.sleep(for: .seconds(BridgeState.pollSeconds))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// One poll: worktrees, transitions → events, LAN URLs. A failed poll keeps the last state (as Lua does).
    func poll() async {
        do {
            let result = try await orca.call("worktree.ps", [:])
            let fresh = Core.worktreesOf(["result": result])
            var last: [String: String] = [:]
            for worktree in result["worktrees"]?.luaItems ?? [] {
                for agent in worktree["agents"]?.luaItems ?? [] {
                    if let key = agent["paneKey"]?.string, let text = agent["lastAssistantMessage"]?.string { last[key] = text }
                }
            }
            rawLast = last
            let (newEvents, seen) = Core.transitions(buckets, fresh)
            buckets = seen
            for worktree in fresh where worktree.active && worktree.id != activeId {
                activeId = worktree.id
                SwiftRoutes.trail("orca active → \(worktree.name ?? "?") (\(worktree.repo ?? "")) [swift]")
            }
            worktrees = fresh
            let now = Int(Date().timeIntervalSince1970 * 1000)
            var stamped: [Event] = []
            for event in newEvents { stamped.append(events.add(event, at: now)) }
            let owns = Self.hubPolls
            if owns {
                trackDay(fresh)
                for event in stamped { announce(event) }
            }
            refreshLanURLs()
            await push(stamped)
            lastPoll = Date()
            lastError = nil
        } catch {
            lastError = "\(error)"
        }
    }

    private var lastPayload: String?

    // MARK: ntfy and the day file (Lua's announce / trackDay)

    static let ntfyURL = "https://ntfy.sh/"
    static let dayDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/orca-deck/day")
    private var day: Day?
    private var dayMinute: Int?

    /// bridge.json `hubPolls`: the hub, not the Lua bridge, publishes ntfy and writes the day file.
    nonisolated static var hubPolls: Bool { BridgeFront.config()["hubPolls"] as? Bool == true }

    /// Trails the event and publishes it to ntfy (only the worktree name and the kind; the topic is never logged).
    private func announce(_ event: Event) {
        let raw = Core.agentById(worktrees, event.agentId)?.agent.state ?? "?"
        SwiftRoutes.trail("event \(event.kind) (orca state \(raw)) · \(event.worktree ?? "?") · seq \(event.seq ?? 0) [swift]")
        let config = BridgeFront.config()
        guard config["ntfy"] as? Bool != false, let topic = config["ntfyTopic"] as? String, !topic.isEmpty else { return }
        let repo = worktrees.first { $0.id == event.worktreeId }?.repo
        guard let body = try? JSONEncoder().encode(Core.ntfyMessage(event, repo, topic)) else { return }
        Task.detached {
            var request = HTTPClientRequest(url: Self.ntfyURL)
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            request.body = .bytes(body)
            do {
                let answer = try await HTTPClient.shared.execute(request, timeout: .seconds(15))
                let text = String(buffer: try await answer.body.collect(upTo: 4096))
                if answer.status.code != 200 { SwiftRoutes.trail("ntfy failed: \(answer.status.code) \(text.prefix(120)) [swift]") }
            } catch {
                SwiftRoutes.trail("ntfy failed: \(String(describing: error).prefix(120)) [swift]")
            }
        }
    }

    /// The local date and the minute of the day.
    nonisolated static func today(_ now: Date = Date()) -> (date: String, minute: Int) {
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        let date = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        return (date, (parts.hour ?? 0) * 60 + (parts.minute ?? 0))
    }

    /// Once a minute: this minute's state into the day, saved to day/<date>.json (the file Lua kept, read on a new
    /// day or the first minute, so the switch from Lua keeps the day).
    private func trackDay(_ worktrees: [Worktree]) {
        let (date, minute) = Self.today()
        if dayMinute == minute, day?.date == date { return }
        if day?.date != date {
            try? FileManager.default.createDirectory(at: Self.dayDir, withIntermediateDirectories: true)
            let file = Self.dayDir.appendingPathComponent("\(date).json")
            var loaded = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Day.self, from: $0) } ?? Day(date: date)
            if loaded.date == nil { loaded.date = date }
            day = loaded
        }
        dayMinute = minute
        guard var current = day else { return }
        Core.dayUpdate(&current, worktrees, minute)
        day = current
        if let data = try? JSONEncoder().encode(current) {
            try? data.write(to: Self.dayDir.appendingPathComponent("\(date).json"), options: .atomic)
        }
    }

    /// `Clawd --cmd test-event attention|done`: a synthetic event for the active worktree, to check ntfy and the
    /// clients' haptics (Lua's deckBridge.testEvent).
    func testEvent(_ kind: String) async {
        let kind = kind == "done" ? "done" : "attention"
        let target = worktrees.first { $0.active } ?? worktrees.first
        let event = events.add(Event(kind: kind, worktreeId: target?.id ?? "test", worktree: target?.name ?? "test", agentId: "test"),
                               at: Int(Date().timeIntervalSince1970 * 1000))
        announce(event)
        if let data = try? JSONEncoder().encode(event) { await WebSocketHub.shared.broadcast(String(decoding: data, as: UTF8.self)) }
    }

    /// The WebSocket's state message (Lua's `payload`): {type: "state", v, seq, worktrees, lan?}.
    private func payload() -> String {
        struct Payload: Encodable { let type = "state"; let v: Int; let seq: Int; let worktrees: [Worktree]; let lan: [String]? }
        let data = (try? JSONEncoder().encode(Payload(v: Core.PROTOCOL, seq: events.seq, worktrees: worktrees,
                                                       lan: lanURLs.isEmpty ? nil : lanURLs))) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// hello {since}: no since → the current payload; with since → the state with the events after it.
    func stateMessage(since: JSON?) -> String {
        guard let since, since != .null else { return lastPayload ?? payload() }
        struct State: Encodable { let type = "state"; let v: Int; let seq: Int; let worktrees: [Worktree]; let events: [Event]; let lan: [String]? }
        let data = (try? JSONEncoder().encode(State(v: Core.PROTOCOL, seq: events.seq, worktrees: worktrees, events: events.after(since),
                                                     lan: lanURLs.isEmpty ? nil : lanURLs))) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Each new event, then the state when it changed, to the WebSocket clients.
    private func push(_ newEvents: [Event]) async {
        for event in newEvents {
            if let data = try? JSONEncoder().encode(event) { await WebSocketHub.shared.broadcast(String(decoding: data, as: UTF8.self)) }
        }
        let current = payload()
        if current != lastPayload {
            lastPayload = current
            await WebSocketHub.shared.broadcast(current)
        }
    }

    /// The LAN URLs the state carries ([] when there are none — /api/wifi sends the list as is).
    func lanList() -> [String] { lanURLs }

    /// GET /api/state: {v, seq, worktrees, events (after `since`), lan?}.
    func stateJSON(since: String?) throws -> Data {
        struct State: Encodable {
            let v: Int
            let seq: Int
            let worktrees: [Worktree]
            let events: [Event]
            let lan: [String]?
        }
        let state = State(v: Core.PROTOCOL, seq: events.seq, worktrees: worktrees,
                          events: events.after(since.map { JSON.string($0) }), lan: lanURLs.isEmpty ? nil : lanURLs)
        return try JSONEncoder().encode(state)
    }

    private func refreshLanURLs() {
        guard BridgeFront.config()["interface"] as? String == "lan",
              Date().timeIntervalSince(lanAt) >= Self.lanRefreshSeconds else { return }
        lanAt = Date()
        lanURLs = Core.lanURLs(Self.interfaceAddresses(), Self.primaryInterface(), Self.remotePort)
    }

    /// interface name → its addresses as text, what hs.network.addresses gives Lua (IPv4 and IPv6).
    static func interfaceAddresses() -> [String: [String]] {
        var out: [String: [String]] = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return out }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            out[name, default: []].append(text)
        }
        return out
    }

    /// The interface of the default IPv4 route (hs.network.primaryInterfaces' first value).
    static func primaryInterface() -> String? {
        // `route -n get default` is what Lua's hs.network ultimately reflects; it is cheap and runs every 10 s at most.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/route")
        process.arguments = ["-n", "get", "default"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return out.split(separator: "\n").first { $0.contains("interface:") }?
            .split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
