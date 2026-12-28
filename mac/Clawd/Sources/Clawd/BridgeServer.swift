import AsyncHTTPClient
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import NIOHTTP1

/// Phase 8.1 (.work/plans/clawd-hub-bridge.md): the hub fronts the bridge's remote port. It listens on 7353 (the LAN
/// and the tunnel) and proxies every request to the Lua bridge on 127.0.0.1:17353, byte for byte, so device-key
/// signatures still verify. Port 7352 stays with Lua until the WebSocket is ported. The switch is `behindHub` in
/// ~/.config/orca-deck/bridge.json — `Clawd --cmd front on|off`.
@MainActor
final class BridgeFront {
    static let shared = BridgeFront()
    nonisolated static let publicPort = 7353
    nonisolated static let luaPort = 17353

    private static let configURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/orca-deck/bridge.json")

    private var server: Task<Void, Never>?
    private var bonjour: NetService?
    private(set) var lastError: String?

    var isOn: Bool { Self.config()["behindHub"] as? Bool == true }
    var isServing: Bool { server != nil }

    /// On hub start: serve if the bridge is already set up behind the hub.
    func startIfConfigured() {
        if isOn { serve() }
    }

    /// Puts the hub in front: the Lua bridge moves to 17353 (reloaded), then the hub binds 7353.
    func turnOn() async {
        guard Self.write(behindHub: true) else { lastError = "cannot write bridge.json"; return }
        await Control.restart(Catalogue.services.first { $0.id == "bridge" }!)
        for _ in 0..<40 where Shell.portOpen(UInt16(Self.publicPort)) {  // Lua lets 7353 go after its reload
            try? await Task.sleep(for: .milliseconds(250))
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
        guard server == nil else { return }
        let lan = Self.config()["interface"] as? String == "lan"
        // "::" takes IPv4 too on macOS (v6only is off); the tunnel reaches it as localhost, the watch by the LAN IP.
        let host = lan ? "::" : "127.0.0.1"
        let app = Application(
            responder: LuaProxy(port: Self.luaPort),
            configuration: .init(address: .hostname(host, port: Self.publicPort), serverName: "clawd-hub")
        )
        server = Task {
            do {
                try await app.run()
            } catch {
                FileHandle.standardError.write("bridge front stopped: \(error)\n".data(using: .utf8)!)
                await MainActor.run { BridgeFront.shared.lastError = "\(error)"; BridgeFront.shared.server = nil }
            }
        }
        if lan {  // the knob finds the bridge by mDNS on any network (knob-wifi-auto § B); the record carries no secret
            let service = NetService(domain: "", type: "_clawd._tcp.", name: "clawd-bridge", port: Int32(Self.publicPort))
            service.publish()
            bonjour = service
        }
        FileHandle.standardError.write("bridge front: :\(Self.publicPort) → lua :\(Self.luaPort)\n".data(using: .utf8)!)
    }

    func stop() {
        server?.cancel()
        server = nil
        bonjour?.stop()
        bonjour = nil
    }

    // MARK: bridge.json

    static func config() -> [String: Any] {
        guard let data = try? Data(contentsOf: configURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return json
    }

    /// Sets `behindHub`, keeps every other key, and keeps the file private (it holds the bearer token).
    private static func write(behindHub: Bool) -> Bool {
        var json = config()
        guard !json.isEmpty else { return false }
        json["behindHub"] = behindHub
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
