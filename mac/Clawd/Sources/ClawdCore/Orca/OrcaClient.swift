import Darwin
import Foundation

/// A client of Orca's local runtime socket — the path the `orca` CLI takes (Orca 1.4.321,
/// out/cli/runtime/connection/transport.js): the metadata file names a unix socket and an auth token; a request is one
/// JSON line `{id, authToken, method, params}`, the answer is the line with the same id (keepalive frames skipped).
/// It calls as the local CLI does — never as a desktop or mobile client (CLAUDE.md § Bridge). The token is never logged.
public struct OrcaClient: Sendable {
    public enum Failure: Error, CustomStringConvertible, Equatable {
        case unavailable(String)
        case rpc(code: String, message: String)
        case badResponse(String)
        case timeout

        public var description: String {
            switch self {
            case .unavailable(let why): "Orca runtime unavailable: \(why)"
            case .rpc(_, let message): message
            case .badResponse(let why): "invalid Orca runtime response: \(why)"
            case .timeout: "Timed out waiting for the Orca runtime to respond."
            }
        }
    }

    public static let defaultMetadata = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/orca/orca-runtime.json")
    static let maxMessageBytes = 1024 * 1024  // MAX_LOCAL_RUNTIME_RPC_MESSAGE_BYTES

    public let metadataURL: URL
    public let timeout: TimeInterval

    public init(metadataURL: URL = OrcaClient.defaultMetadata, timeout: TimeInterval = 15) {
        self.metadataURL = metadataURL
        self.timeout = timeout
    }

    /// Calls one RPC and returns its `result`. An `ok: false` answer throws `.rpc` with Orca's own message.
    public func call(_ method: String, _ params: JSON) async throws -> JSON {
        let metadata = try readMetadata()
        let client = self
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try client.exchange(metadata, method, params) })
            }
        }
    }

    struct Metadata { let socket: String; let token: String; let runtimeId: String? }

    /// Read on every call: an Orca restart moves the socket and changes the token.
    func readMetadata() throws -> Metadata {
        guard let data = try? Data(contentsOf: metadataURL),
              let doc = try? JSONDecoder().decode(JSON.self, from: data) else {
            throw Failure.unavailable("cannot read \(metadataURL.lastPathComponent)")
        }
        guard let token = doc["authToken"]?.string else { throw Failure.unavailable("no auth token in the metadata") }
        let unix = doc["transports"]?.luaItems.first { $0["kind"]?.string == "unix" }
        guard let socket = unix?["endpoint"]?.string else { throw Failure.unavailable("no unix transport") }
        // As the CLI does (daemonSocketDirIsTrusted): the socket's folder must be this user's and not writable by others.
        var info = stat()
        let folder = (socket as NSString).deletingLastPathComponent
        guard stat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw Failure.unavailable("the runtime socket folder is not private to this user")
        }
        return Metadata(socket: socket, token: token, runtimeId: doc["runtimeId"]?.string)
    }

    private func exchange(_ metadata: Metadata, _ method: String, _ params: JSON) throws -> JSON {
        let id = UUID().uuidString.lowercased()
        var request: JSON = ["id": .string(id), "authToken": .string(metadata.token), "method": .string(method), "params": params]
        // `agent.send` is a durable mutation (orchestration-rpc-contract.js isDurableMutation): Orca refuses it without
        // a request id — «sent `agent send` without a request ID … Nothing was sent». The CLI adds a fresh UUID; so do we.
        if method == "agent.send", case .object(var fields) = request {
            fields["orchestrationRequestId"] = .string(UUID().uuidString.lowercased())
            request = .object(fields)
        }
        var line = try JSONEncoder().encode(request)
        line.append(0x0A)
        guard line.count <= Self.maxMessageBytes else { throw Failure.badResponse("request over the 1 MB local limit") }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable("socket() failed") }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(metadata.socket.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.unavailable("socket path too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in path.enumerated() { buffer[index] = byte }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw Failure.unavailable("cannot connect (errno \(errno))") }

        var wait = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        try line.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let n = write(fd, bytes.baseAddress! + sent, bytes.count - sent)
                guard n > 0 else { throw Failure.unavailable("write failed (errno \(errno))") }
                sent += n
            }
        }

        let deadline = Date().addingTimeInterval(timeout)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while Date() < deadline {
            while let newline = buffer.firstIndex(of: 0x0A) {
                let frameData = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let frame = try? JSONDecoder().decode(JSON.self, from: Data(frameData)) else {
                    throw Failure.badResponse("not JSON")
                }
                if frame["_keepalive"].isTrue { continue }
                guard frame["id"]?.string == id else { throw Failure.badResponse("mismatched response id") }
                if let runtime = frame["_meta"]?["runtimeId"]?.string, let expected = metadata.runtimeId, runtime != expected {
                    throw Failure.unavailable("the Orca runtime changed while the request was in flight")
                }
                if frame["ok"] == .bool(false) {
                    throw Failure.rpc(code: frame["error"]?["code"]?.string ?? "error",
                                      message: frame["error"]?["message"]?.string ?? "Orca refused the request")
                }
                return frame["result"] ?? .null
            }
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
            } else if n == 0 {
                throw Failure.unavailable("Orca closed the connection before responding")
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else {
                throw Failure.unavailable("read failed (errno \(errno))")
            }
        }
        throw Failure.timeout
    }
}

/// Orca's canonical JSON (out/shared/json/canonical-json.js): keys sorted by UTF-16 code units, undefined (absent)
/// entries dropped, primitives as JavaScript's JSON.stringify writes them. The payload fingerprint hashes this text,
/// so it must match byte for byte.
public enum CanonicalJSON {
    public static func text(_ value: JSON) -> String {
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let n): return number(n)
        case .string(let s): return string(s)
        case .array(let items): return "[" + items.map(text).joined(separator: ",") + "]"
        case .object(let entries):
            let keys = entries.keys.sorted { Array($0.utf16).lexicographicallyPrecedes(Array($1.utf16)) }
            return "{" + keys.map { string($0) + ":" + text(entries[$0]!) }.joined(separator: ",") + "}"
        }
    }

    /// JavaScript's number text for the values the fingerprint sees (revisions, fences): integers without a fraction.
    static func number(_ n: Double) -> String {
        if n.isFinite, n == n.rounded(), abs(n) < 1e21 { return String(Int64(n)) }
        return n.isFinite ? "\(n)" : "null"
    }

    /// JSON.stringify's escaping: `"` `\` and the control characters; everything else, non-ASCII included, as is.
    static func string(_ s: String) -> String {
        var out = "\""
        for unit in s.unicodeScalars {
            switch unit {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if unit.value < 0x20 {
                    out += String(format: "\\u%04x", unit.value)
                } else {
                    out.unicodeScalars.append(unit)
                }
            }
        }
        return out + "\""
    }

    /// structuredAgentSessionPayloadFingerprint: sha256 hex of the canonical {method, sessionId, fields}.
    public static func fingerprint(method: String, sessionId: String, fields: JSON) -> String {
        Hash.sha256Hex(text(["method": .string(method), "sessionId": .string(sessionId), "fields": fields]))
    }
}
