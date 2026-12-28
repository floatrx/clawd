import Foundation

/// HTTP helpers, the bearer token and signed knob requests (.work/plans/knob-device-key.md).
extension Core {
    /// Seconds a signed request's time may differ from the Mac's.
    public static let SIGNED_WINDOW: Double = 120

    /// `+` becomes a space, then every %XX becomes its byte (so "%2B" stays "+").
    static func unescape(_ text: String) -> String {
        let bytes = text.utf8.map { $0 == 43 ? 32 : $0 }
        var out = [UInt8]()
        var i = 0
        while i < bytes.count {
            if bytes[i] == 37, i + 2 < bytes.count, Lua.isHex(bytes[i + 1]), Lua.isHex(bytes[i + 2]),
                let byte = UInt8(Lua.string(bytes[(i + 1)...(i + 2)]), radix: 16)
            {
                out.append(byte)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        // A decoded byte sequence that is not UTF-8 gets replacement characters (Lua keeps the raw bytes).
        return Lua.string(out)
    }

    /// "/api/state?since=12" → ("/api/state", ["since": "12"]). A repeated key keeps its last value.
    public static func parseTarget(_ target: String?) -> (route: String, query: [String: String]) {
        let bytes = Array((target ?? "").utf8)
        let mark = bytes.firstIndex(of: 63)  // "?"
        let route = Lua.string(bytes[..<(mark ?? bytes.count)])
        var query = [String: String]()
        if let mark {
            for pair in bytes[(mark + 1)...].split(separator: 38) {  // "&", empty pieces skipped
                let eq = pair.firstIndex(of: 61)  // "="
                let key = Lua.string(pair[..<(eq ?? pair.endIndex)])
                let value = eq.map { Lua.string(pair[($0 + 1)...]) } ?? ""
                query[unescape(key)] = unescape(value)
            }
        }
        return (route, query)
    }

    /// True when `headers` carry `Authorization: Bearer <token>`. An empty token never matches. Only the first
    /// Authorization header found is checked, as the Lua loop returns on it.
    public static func authorized(_ headers: [String: String]?, _ token: String?) -> Bool {
        guard let token, token != "" else { return false }
        for (name, value) in headers ?? [:] where Lua.lower(name) == "authorization" {
            // value:match("^(%S+)%s+(%S+)$")
            let parts = value.utf8.split(omittingEmptySubsequences: true, whereSeparator: Lua.isSpace)
            let onlyTwo = parts.count == 2 && !Lua.isSpace(value.utf8.first ?? 32) && !Lua.isSpace(value.utf8.last ?? 32)
            guard onlyTwo else { return false }
            // Byte comparison, as Lua compares strings (Swift `==` would treat canonically equivalent Unicode as equal).
            return Lua.lower(Lua.string(parts[0])) == "bearer" && parts[1].elementsEqual(token.utf8)
        }
        return false
    }

    /// A header's value by case-insensitive name, or nil.
    public static func header(_ headers: [String: String]?, _ name: String) -> String? {
        let name = Lua.lower(name)
        for (key, value) in headers ?? [:] where Lua.lower(key) == name { return value }
        return nil
    }

    /// The string a knob signs: method, target, time, nonce and the body's SHA-256, one per line.
    public static func signedText(_ method: String, _ target: String, _ time: String, _ nonce: String, _ bodyHash: String)
        -> String
    {
        [method, target, time, nonce, bodyHash].joined(separator: "\n")
    }

    /// Checks a request signed by an enrolled knob: X-Clawd-Device / -Time / -Nonce / -Sig. Returns the device id,
    /// or nil and a reason. `devices` maps id → key (hex text, also the HMAC key); `seen` remembers nonces
    /// (id + nonce → expiry). The bridge token never travels.
    public static func signedBy(_ req: SignedRequest, _ devices: [String: String]?, _ now: Double,
                                _ seen: inout [String: Double]) -> (id: String?, reason: String?)
    {
        let h = req.headers
        guard let id = header(h, "X-Clawd-Device"), let time = header(h, "X-Clawd-Time"),
            let nonce = header(h, "X-Clawd-Nonce"), let sig = header(h, "X-Clawd-Sig")
        else { return (nil, "unsigned") }
        guard let key = devices?[id], key != "" else { return (nil, "unknown device") }
        guard let t = Lua.toNumber(time), abs(t - now) <= SIGNED_WINDOW else { return (nil, "stale time") }
        let n = nonce.utf8
        guard n.count >= 16, n.count <= 64, n.allSatisfy(Lua.isHex) else { return (nil, "bad nonce") }
        if seen[id + nonce] != nil { return (nil, "replayed") }
        let want = Hash.hmacSHA256Hex(key: key, signedText(req.method, req.target, time, nonce, Hash.sha256Hex(req.body)))
        guard want.utf8.elementsEqual(Lua.lower(sig).utf8) else { return (nil, "bad signature") }
        seen[id + nonce] = now + 2 * SIGNED_WINDOW
        return (id, nil)
    }

    /// Drops expired nonces from `seen`.
    public static func pruneNonces(_ seen: inout [String: Double], _ now: Double) {
        seen = seen.filter { $0.value >= now }
    }

    /// A knob's enrolment {id, key}: the key is 64 hex, the id the first 8 hex of its SHA-256. Returns a problem or nil.
    public static func enrolProblem(_ message: JSON?) -> String? {
        guard let key = message?["key"]?.string, key.utf8.count == 64, key.utf8.allSatisfy(Lua.isHex) else {
            return "the key must be 64 hex characters"
        }
        if message?["id"]?.string != String(Hash.sha256Hex(key).prefix(8)) { return "the id does not match the key" }
        return nil
    }
}

/// A request as `signedBy` checks it: the body as raw bytes, because the signature covers them.
public struct SignedRequest: Sendable {
    public var method: String
    public var target: String
    public var headers: [String: String]
    public var body: Data

    public init(method: String, target: String, headers: [String: String], body: Data = Data()) {
        self.method = method
        self.target = target
        self.headers = headers
        self.body = body
    }

    public init(method: String, target: String, headers: [String: String], body: String) {
        self.init(method: method, target: target, headers: headers, body: Data(body.utf8))
    }
}
