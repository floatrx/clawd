import ClawdCore
import Foundation
import Synchronization

/// Which bridge routes Swift answers (.work/plans/clawd-hub-bridge.md § Design): ~/.config/orca-deck/hub-routes.json,
/// `{"/api/state": "swift"}`; anything else — and any route with no Swift handler — is proxied to the Lua bridge.
/// `Clawd --cmd route <path> swift|lua` flips one; the file is the switch, so a rollback is one command.
final class RouteFlags: Sendable {
    static let shared = RouteFlags()
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/orca-deck/hub-routes.json")
    private let flags = Mutex<[String: String]>([:])

    private init() {
        if let data = try? Data(contentsOf: Self.url),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            flags.withLock { $0 = saved }
        }
    }

    func isSwift(_ path: String) -> Bool { flags.withLock { $0[path] == "swift" } && SwiftRoutes.handles(path) }
    var all: [String: String] { flags.withLock { $0 } }

    func set(_ path: String, _ value: String) {
        let saved = flags.withLock { state -> [String: String] in
            state[path] = value == "swift" ? "swift" : nil
            return state
        }
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: Self.url, options: .atomic) }
    }
}

/// The bridge routes ported to Swift, behind the same auth as Lua's `onApi` (bridge.lua:1195).
enum SwiftRoutes {
    static let ported: Set<String> = ["/api/ping", "/api/state", "/api/prompts", "/api/log", "/api/day", "/api/mac", "/api/prs",
                                     "/api/cmd", "/api/agent", "/api/meetings", "/api/wifi", "/api/enrol",
                                     "/api/feeds", "/api/voice", "/api/firmware",
                                     "/ws", "/"]  // "/ws" and "/" (the mock page) are answered in BridgeServer
    /// Served on 7352 only and with the bearer token only (no device signature): Wi-Fi passwords and device keys never
    /// travel over the LAN or the tunnel (Lua routes them in onLocalRequest, not onApi).
    static let localOnly: Set<String> = ["/api/wifi", "/api/enrol"]
    static func handles(_ path: String) -> Bool { ported.contains(path) }

    struct Reply {
        var status: Int
        var body: Data
        var headers: [String: String] = ["Content-Type": "application/json", "Cache-Control": "no-store"]
    }

    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let config = home.appendingPathComponent(".config/orca-deck")
    private static let auth = Mutex(AuthState())

    struct AuthState {
        var nonces: [String: Double] = [:]
        var rates: [String: (start: Double, n: Int)] = [:]
        var remoteAt: [String: Double] = [:]
    }

    /// Answers a request for a ported route: auth first (bearer token or a knob's device signature), then the handler,
    /// then the response signature for a signed knob.
    static func handle(method: String, path: String, target: String, query: [String: String], headers: [String: String],
                       body: Data, peer: String, local: Bool = true) async -> Reply {
        let token = BridgeFront.config()["token"] as? String
        if localOnly.contains(path) {
            guard local else { return json(404, ["error": "not found"]) }
            guard Core.authorized(headers, token) else { return json(401, ["error": "unauthorized"]) }
            return await route(method: method, path: path, query: query, body: body, peer: peer, headers: headers)
        }
        var device: (id: String, key: String)?
        if !Core.authorized(headers, token) {
            let devices = knobDevices()
            let now = Date().timeIntervalSince1970
            let request = SignedRequest(method: method, target: target, headers: headers, body: body)  // raw bytes: signed
            let (id, why) = auth.withLock { state in Core.signedBy(request, devices, now, &state.nonces) }
            guard let id, let key = devices[id] else {
                trail("401 \(method) \(path) from \(peer) (\(why ?? "?")) [swift]")
                return json(401, ["error": "unauthorized"])
            }
            let limited = auth.withLock { state -> Bool in
                if Int.random(in: 1...50) == 1 { Core.pruneNonces(&state.nonces, now) }
                var rate = state.rates[id] ?? (now, 0)
                if now - rate.start >= 60 { rate = (now, 0) }
                rate.n += 1
                state.rates[id] = rate
                return rate.n > 300  // a runaway or a stolen key cannot flood Orca
            }
            if limited { return json(429, ["error": "too many requests"]) }
            if let country = Core.header(headers, "Cf-Ray").map({ _ in Core.header(headers, "Cf-Ipcountry") ?? "?" }) {
                let tell = auth.withLock { state -> Bool in
                    defer { state.remoteAt[id] = now }
                    return now - (state.remoteAt[id] ?? 0) > 1800
                }
                if tell {  // a stranger's use of the tunnel shows up (once per remote session)
                    telegram("🛰 <b>Clawd</b>: шайба \(id) на зв’язку віддалено (\(country))")
                    trail("knob \(id) remote session from \(country) [swift]")
                }
            }
            device = (id, key)
        }
        var reply = await route(method: method, path: path, query: query, body: body, peer: peer, headers: headers)
        if let device, path != "/api/firmware", let nonce = Core.header(headers, "X-Clawd-Nonce") {
            reply.headers["X-Clawd-Sig"] = Hash.hmacSHA256Hex(key: device.key, nonce + "\n" + Hash.sha256Hex(reply.body))
        }
        return reply
    }

    /// A ported GET route's answer without auth, for `Clawd --bridge-get` (in-process, no server).
    static func get(_ path: String, query: [String: String] = [:]) async -> Reply {
        await route(method: "GET", path: path, query: query, body: Data(), peer: "cli")
    }

    private static func route(method: String, path: String, query: [String: String], body: Data, peer: String,
                              headers: [String: String] = [:]) async -> Reply {
        switch (method, path) {
        case ("POST", "/api/cmd"):
            // As Lua: a table with a string `cmd`, and not `hello` (that one is the WebSocket's).
            guard let message = try? JSONDecoder().decode(JSON.self, from: body), message.isTable,
                  let cmd = message["cmd"]?.string, cmd != "hello" else {
                return json(400, ["error": "bad command"])
            }
            if let ack = await CommandCenter.shared.run(message, via: "http \(peer)") { return json(200, ack) }
            return await LuaCommand.forward(headers: headers, body: body)  // not ported yet: Lua runs it
        case ("POST", "/api/voice"):
            let (id, problem) = await VoiceCenter.shared.start(body)
            guard let id else { return json(400, ["error": .string(problem ?? "bad recording")]) }
            return json(202, ["id": .string(id)])
        case ("GET", "/api/voice"):
            let (status, answer) = await VoiceCenter.shared.fetch(query["id"])
            return json(status, answer)
        case ("GET", "/api/firmware"):  // the staged OTA image (build.sh ota); its md5 came over BLE, so it is not signed
            let file = config.appendingPathComponent("firmware/deck.bin")
            guard let bytes = try? Data(contentsOf: file) else { return json(404, ["error": "no firmware staged"]) }
            trail("firmware \(bytes.count) bytes to \(peer) [swift]")
            return Reply(status: 200, body: bytes, headers: ["Content-Type": "application/octet-stream", "Cache-Control": "no-store"])
        case ("GET", "/api/feeds"):
            return json(200, await FeedsCenter.shared.status())
        case ("GET", "/api/meetings"):
            return json(200, await LocalRoutes.shared.meetingsStatus())
        case ("GET", "/api/wifi"):
            return json(200, await LocalRoutes.shared.wifiStatus())
        case ("POST", "/api/enrol"):
            let message = try? JSONDecoder().decode(JSON.self, from: body)
            let problem = await LocalRoutes.shared.enrol(message)
            var out: [String: JSON] = ["ok": .bool(problem == nil)]
            if let problem { out["error"] = .string(problem) }
            return json(problem == nil ? 200 : 400, .object(out))
        case ("GET", "/api/agent"):
            guard let detail = await CommandCenter.shared.detail(query["id"]) else { return json(404, ["error": "unknown agent"]) }
            return json(200, detail)
        case ("GET", "/api/ping"):
            return json(200, ["v": .number(Double(Core.PROTOCOL)), "ok": true, "at": .number(nowMs())])
        case ("GET", "/api/state"):
            guard let data = try? await BridgeState.shared.stateJSON(since: query["since"]) else { return json(500, ["error": "state"]) }
            return Reply(status: 200, body: data)
        case ("GET", "/api/prompts"):
            let doc = (try? Data(contentsOf: config.appendingPathComponent("prompts.json")))
                .flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
            struct Prompts: Encodable { let v: Int; let groups: [PromptGroup] }
            return encode(200, Prompts(v: Core.PROTOCOL, groups: Core.promptsOf(doc)))
        case ("POST", "/api/log"):
            guard let message = try? JSONDecoder().decode(JSON.self, from: body), let text = message["text"]?.string else {
                return json(400, ["error": "bad log"])
            }
            trail("client log from \(peer): \(String(text.unicodeScalars.prefix(4000)))")
            return json(200, ["v": .number(Double(Core.PROTOCOL)), "ok": true])
        case ("GET", "/api/day"):
            let now = Date(), calendar = Calendar.current
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            let date = formatter.string(from: now)
            let minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
            // The Lua bridge writes the day file every minute while it polls (trackDay); Swift reads it.
            let day = (try? Data(contentsOf: config.appendingPathComponent("day/\(date).json")))
                .flatMap { try? JSONDecoder().decode(Day.self, from: $0) } ?? Day(date: date)
            return encode(200, Core.dayView(day, minute, 6))
        case ("GET", "/api/mac"):
            return encode(200, await MacStatus.shared.status())
        case ("GET", "/api/prs"):
            return encode(200, await PRRadar.shared.status())
        default:
            return json(404, ["error": "not found"])
        }
    }

    // MARK: helpers

    static func nowMs() -> Double { (Date().timeIntervalSince1970 * 1000).rounded(.down) }

    static func json(_ status: Int, _ value: JSON) -> Reply {
        Reply(status: status, body: (try? JSONEncoder().encode(value)) ?? Data("{}".utf8))
    }

    static func encode(_ status: Int, _ value: some Encodable) -> Reply {
        Reply(status: status, body: (try? JSONEncoder().encode(value)) ?? Data("{}".utf8))
    }

    static func knobDevices() -> [String: String] {
        guard let data = try? Data(contentsOf: config.appendingPathComponent("devices.json")),
              let doc = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return doc
    }

    /// A line in the bridge trail (/tmp/orca-deck-bridge.log), in Lua's format; `[swift]` marks the hub's lines.
    static func trail(_ message: String) {
        let path = "/tmp/orca-deck-bridge.log"
        let now = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        guard let handle = FileHandle(forWritingAtPath: path) ?? {
            FileManager.default.createFile(atPath: path, contents: nil)
            return FileHandle(forWritingAtPath: path)
        }() else { return }
        handle.seekToEndOfFile()
        handle.write("\(formatter.string(from: now)) \(message)\n".data(using: .utf8)!)
        try? handle.close()
    }

    static func telegram(_ html: String) {
        let script = home.appendingPathComponent(".claude/tg-send.sh").path
        guard FileManager.default.isExecutableFile(atPath: script) else { return }
        Task.detached {
            let path = home.appendingPathComponent("Library/pnpm/bin").path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            _ = await Shell.run("/usr/bin/env", ["PATH=\(path)", script, html], timeout: 30)
        }
    }
}
