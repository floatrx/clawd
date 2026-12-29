import AsyncHTTPClient
import Foundation
import HTTPTypes
import Logging
import Hummingbird
import NIOCore
import NIOHTTP1
import HummingbirdWebSocket
import WSClient

/// Phases 8.1 + 8.4a (.work/plans/clawd-hub-bridge.md): the hub fronts both bridge ports. 7353 (the LAN and the tunnel)
/// proxies to the Lua bridge on 127.0.0.1:17353; 7352 (localhost only: the relay, the mock, /api/wifi) proxies to
/// 17352, its WebSocket /ws included. Requests go byte for byte, so device-key signatures still verify. The switch is
/// `behindHub` in ~/.config/orca-deck/bridge.json — `Clawd --cmd front on|off`.
@MainActor
final class BridgeFront {
    static let shared = BridgeFront()
    nonisolated static let publicPort = 7353
    nonisolated static let luaPort = 17353
    nonisolated static let localPort = 7352
    nonisolated static let luaLocalPort = 17352

    nonisolated private static let configURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/orca-deck/bridge.json")

    private var servers: [Task<Void, Never>] = []
    private var bonjour: NetService?
    private(set) var lastError: String?

    var isOn: Bool { Self.config()["behindHub"] as? Bool == true }
    var isServing: Bool { !servers.isEmpty }

    /// The Lua bridge is retired (step 9): the hub is in front and polls itself, so pause / resume / restart of the
    /// bridge act on the hub's own servers and poller, not on Hammerspoon.
    var ownsBridge: Bool { isOn && BridgeState.hubPolls }

    /// Pause (battery, or by hand): the ports close and the Orca poll stops; the knob and the watch go offline.
    func pauseServing() async {
        stop()
        await BridgeState.shared.stop()
    }

    /// Resume after a pause; also the second half of a restart (waits until the old servers let the ports go).
    func resumeServing() async {
        for _ in 0..<40 where Shell.portOpen(UInt16(Self.publicPort)) || Shell.portOpen(UInt16(Self.localPort)) {
            try? await Task.sleep(for: .milliseconds(250))
        }
        serve()
    }

    /// On hub start: serve if the bridge is already set up behind the hub.
    func startIfConfigured() {
        if isOn { serve() }
    }

    /// Puts the hub in front: the Lua bridge moves to 17352 / 17353 (reloaded), then the hub binds 7352 / 7353.
    func turnOn() async {
        guard Self.write(behindHub: true) else { lastError = "cannot write bridge.json"; return }
        await Control.restart(Catalogue.services.first { $0.id == "bridge" }!)
        for _ in 0..<40 where Shell.portOpen(UInt16(Self.publicPort)) || Shell.portOpen(UInt16(Self.localPort)) {
            try? await Task.sleep(for: .milliseconds(250))  // Lua lets both ports go after its reload
        }
        serve()
    }

    /// Back to Lua alone (rollback): the hub lets 7353 go, the Lua bridge takes it again.
    func turnOff() async {
        stop()
        guard Self.write(behindHub: false) else { lastError = "cannot write bridge.json"; return }
        try? await Task.sleep(for: .milliseconds(500))
        await Control.restart(Catalogue.services.first { $0.id == "bridge" }!)
    }

    private func serve() {
        guard servers.isEmpty else { return }
        let lan = Self.config()["interface"] as? String == "lan"
        // "::" takes IPv4 too on macOS (v6only is off); the tunnel reaches it as localhost, the watch by the LAN IP.
        let remote = Application(
            responder: LuaProxy(port: Self.luaPort),
            configuration: .init(address: .hostname(lan ? "::" : "127.0.0.1", port: Self.publicPort), serverName: "clawd-hub")
        )
        servers.append(run(remote, "remote :\(Self.publicPort)"))
        Task { await BridgeState.shared.start() }  // the Swift state, for the routes flagged swift
        FileHandle.standardError.write("bridge: accessibility \(Input.trusted ? "trusted" : "NOT trusted — key commands refused")\n".data(using: .utf8)!)
        // 7352 is localhost only — it serves the Wi-Fi passwords to the relay — on both loopback addresses, as Lua did
        // ("localhost": the relay asks localhost, which may resolve to ::1 first). Never "::" here.
        for host in ["127.0.0.1", "::1"] {
            let local = Application(
                responder: LuaProxy(port: Self.luaLocalPort),
                // The state message is ~30 KB; the 16 KB default frame limit closed the pipe silently on the first one.
                server: .http1WebSocketUpgrade(configuration: .init(ws: .init(maxFrameSize: WebSocketPipe.maxMessage))) { request, _, logger in
                    guard request.path == "/ws" || request.path?.hasPrefix("/ws?") == true else { return .dontUpgrade }
                    if RouteFlags.shared.isSwift("/ws") {  // step 8.8: the hub's own WebSocket
                        return .upgrade([:]) { inbound, outbound, _ in try await WebSocketHub.serve(inbound, outbound) }
                    }
                    return .upgrade([:]) { inbound, outbound, _ in
                        try await WebSocketPipe.relay(inbound, outbound, upstream: "ws://127.0.0.1:\(Self.luaLocalPort)\(request.path ?? "/ws")",
                                                      logger: logger)
                    }
                },
                configuration: .init(address: .hostname(host, port: Self.localPort), serverName: "clawd-hub")
            )
            servers.append(run(local, "local \(host):\(Self.localPort)"))
        }
        if lan {  // the knob finds the bridge by mDNS on any network (knob-wifi-auto § B); the record carries no secret
            let service = NetService(domain: "", type: "_clawd._tcp.", name: "clawd-bridge", port: Int32(Self.publicPort))
            service.publish()
            bonjour = service
        }
        FileHandle.standardError.write(
            "bridge front: :\(Self.publicPort) + :\(Self.localPort) (+ /ws) · routes not flagged swift → lua :\(Self.luaPort) / :\(Self.luaLocalPort)\n".data(using: .utf8)!)
    }

    private func run(_ app: some ApplicationProtocol & Sendable, _ name: String) -> Task<Void, Never> {
        Task {
            do {
                try await app.run()
            } catch {
                FileHandle.standardError.write("bridge front \(name) stopped: \(error)\n".data(using: .utf8)!)
                await MainActor.run { BridgeFront.shared.lastError = "\(name): \(error)" }
            }
        }
    }

    func stop() {
        servers.forEach { $0.cancel() }
        servers = []
        bonjour?.stop()
        bonjour = nil
    }

    // MARK: bridge.json

    nonisolated static func config() -> [String: Any] {
        guard let data = try? Data(contentsOf: configURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return json
    }

    /// Sets `behindHub`, keeps every other key, and keeps the file private (it holds the bearer token).
    private static func write(behindHub: Bool) -> Bool { setConfig("behindHub", behindHub) }

    /// Sets one key of bridge.json, keeps every other key, and keeps the file private (mode 600).
    nonisolated static func setConfig(_ key: String, _ value: Any) -> Bool {
        var json = config()
        guard !json.isEmpty else { return false }
        json[key] = value
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) else {
            return false
        }
        let temp = configURL.appendingPathExtension("tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { return false }
        return (try? FileManager.default.replaceItemAt(configURL, withItemAt: temp)) != nil
    }
}

/// The request context with the peer's address (the Lua bridge logs who asked).
struct PeerContext: RequestContext, RemoteAddressRequestContext {
    var coreContext: CoreRequestContextStorage
    let remoteAddress: SocketAddress?

    init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        remoteAddress = source.channel.remoteAddress
    }
}

/// Forwards a request to the Lua bridge unchanged and its answer back unchanged.
struct LuaProxy: HTTPResponder {
    typealias Context = PeerContext
    let port: Int

    /// Hop-by-hop headers and the ones the transport sets itself.
    private static let skipped: Set<String> = ["host", "connection", "keep-alive", "transfer-encoding", "content-length",
                                               "upgrade", "proxy-connection", "te", "trailer", "x-clawd-peer"]
    static let maxBody = 32 * 1024 * 1024  // a dictation upload is ~70 KB; the firmware image (GET) ~2.3 MB

    func respond(to request: Request, context: PeerContext) async throws -> Response {
        let body = try await request.body.collect(upTo: Self.maxBody)
        let path = request.uri.path
        // The mock page: local port only and without a token, as Lua's onLocalRequest served it.
        if port == BridgeFront.luaLocalPort, request.method == .get, path == "/" || path == "/index.html", RouteFlags.shared.isSwift("/") {
            guard let page = try? Data(contentsOf: MockPage.file) else {
                return Response(status: .internalServerError, body: .init(byteBuffer: ByteBuffer(string: "index.html missing")))
            }
            return Response(status: .ok, headers: [.contentType: "text/html; charset=utf-8", .cacheControl: "no-store"],
                            body: .init(byteBuffer: ByteBuffer(bytes: page)))
        }
        if RouteFlags.shared.isSwift(path) {  // ported to Swift (step 4 on): answered here, never seen by Lua
            var headers: [String: String] = [:]
            for field in request.headers { headers[field.name.rawName] = field.value }
            var peer = context.remoteAddress?.ipAddress ?? "?"
            if peer.hasPrefix("::ffff:") { peer.removeFirst(7) }
            let reply = await SwiftRoutes.handle(method: request.method.rawValue, path: path, target: request.uri.string,
                                                 query: Dictionary(request.uri.queryParameters.map { (String($0.key), String($0.value)) },
                                                                   uniquingKeysWith: { first, _ in first }),
                                                 headers: headers, body: Data(buffer: body), peer: peer,
                                                 local: port == BridgeFront.luaLocalPort)
            var fields = HTTPFields()
            for (name, value) in reply.headers { if let n = HTTPField.Name(name) { fields.append(HTTPField(name: n, value: value)) } }
            return Response(status: .init(code: reply.status), headers: fields, body: .init(byteBuffer: ByteBuffer(bytes: reply.body)))
        }
        var upstream = HTTPClientRequest(url: "http://127.0.0.1:\(port)\(request.uri.string)")
        upstream.method = HTTPMethod(rawValue: request.method.rawValue)
        for field in request.headers where !Self.skipped.contains(field.name.canonicalName) {
            upstream.headers.add(name: field.name.rawName, value: field.value)
        }
        if var peer = context.remoteAddress?.ipAddress {
            if peer.hasPrefix("::ffff:") { peer.removeFirst(7) }  // an IPv4 peer on the dual-stack socket
            upstream.headers.replaceOrAdd(name: "X-Clawd-Peer", value: peer)
        }
        if body.readableBytes > 0 { upstream.body = .bytes(body) }

        let answer: HTTPClientResponse
        let answerBody: ByteBuffer
        do {
            answer = try await HTTPClient.shared.execute(upstream, timeout: .seconds(60))
            answerBody = try await answer.body.collect(upTo: Self.maxBody)
        } catch {
            // The Lua bridge is down or reloading: say so plainly, as Hammerspoon's absence did (the tunnel's 502).
            return Response(status: .badGateway, headers: [.contentType: "application/json"],
                            body: .init(byteBuffer: ByteBuffer(string: #"{"error":"bridge unavailable"}"#)))
        }
        var headers = HTTPFields()
        for (name, value) in answer.headers where !Self.skipped.contains(name.lowercased()) {
            if let fieldName = HTTPField.Name(name) { headers.append(HTTPField(name: fieldName, value: value)) }
        }
        return Response(status: .init(code: Int(answer.status.code)), headers: headers, body: .init(byteBuffer: answerBody))
    }
}

/// One WebSocket client (the mock page) ⇄ the Lua bridge's /ws: every message both ways, until either side closes.
enum WebSocketPipe {
    static let maxMessage = 1 << 22

    static func relay(_ inbound: WebSocketInboundStream, _ outbound: WebSocketOutboundWriter, upstream: String,
                      logger: Logger) async throws {
        let log: @Sendable (String) -> Void = { text in FileHandle.standardError.write("ws pipe: \(text)\n".data(using: .utf8)!) }
        do {
        let closed = try await WebSocketClient.connect(url: upstream, configuration: .init(maxFrameSize: maxMessage),
                                                       logger: logger) { upIn, upOut, _ in
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    do {
                        for try await message in inbound.messages(maxSize: maxMessage) {
                            try await upOut.write(frame(message))
                        }
                    } catch { log("client side error: \(error)"); throw error }
                }
                group.addTask {
                    do {
                        for try await message in upIn.messages(maxSize: maxMessage) {
                            try await outbound.write(frame(message))
                        }
                    } catch { log("lua side error: \(error)"); throw error }
                }
                _ = try await group.next()  // one side closed: end the other
                group.cancelAll()
            }
        }
        _ = closed
        } catch {
            log("failed: \(error)")
            throw error
        }
    }

    private static func frame(_ message: WebSocketMessage) -> WebSocketOutboundWriter.OutboundFrame {
        switch message {
        case .text(let text): .text(text)
        case .binary(let buffer): .binary(buffer)
        }
    }
}
