import ClawdCore
import Darwin
import Foundation

/// The bridge's live state in Swift (.work/plans/clawd-hub-bridge.md step 4): Orca polled every 1.5 s through its
/// runtime socket (`worktree.ps`, the RPC behind `orca worktree ps`) — no CLI process per poll as the Lua bridge
/// spawns — worktrees normalised by `Core.worktreesOf`, done / attention events in a 100-event log, the LAN URLs.
/// While the Lua bridge still polls too, this one sends no ntfy (Lua does) and keeps no day file (Lua writes it).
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
            worktrees = fresh
            let now = Int(Date().timeIntervalSince1970 * 1000)
            var stamped: [Event] = []
            for event in newEvents { stamped.append(events.add(event, at: now)) }
            refreshLanURLs()
            await push(stamped)
            lastPoll = Date()
            lastError = nil
        } catch {
            lastError = "\(error)"
        }
    }

    private var lastPayload: String?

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
