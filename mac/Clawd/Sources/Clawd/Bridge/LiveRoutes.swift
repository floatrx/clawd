import ClawdCore
import Foundation
import HummingbirdWebSocket
import Logging

/// Step 8.8 (.work/plans/clawd-hub-bridge.md): the remote dictation (/api/voice), the staged OTA image (/api/firmware),
/// the mock page and the WebSocket — the last routes the Lua bridge answered.
actor VoiceCenter {
    static let shared = VoiceCenter()
    private static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/orca-deck/voice")
    static let dictationScript = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Projects/Floatrx/clawd/knob/knob_dictation.py")

    struct Voice { var at: Date; var done = false; var text: String?; var error: String? }
    private var voices: [String: Voice] = [:]
    private var seq = 0

    /// POST /api/voice: the knob's whole ADPCM recording → id; knob/knob_dictation.py transcribes it with the relay's code.
    /// The text is never logged.
    func start(_ audio: Data) -> (id: String?, problem: String?) {
        guard audio.count >= 800, audio.count <= 600_000 else { return (nil, "the recording must be 0.1–75 s") }
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        seq += 1
        let id = String(seq)
        let path = Self.dir.appendingPathComponent("\(id).adpcm")
        guard FileManager.default.createFile(atPath: path.path, contents: audio) else { return (nil, "cannot write the recording") }
        let now = Date()
        voices = voices.filter { now.timeIntervalSince($0.value.at) <= 600 }  // forget results nobody fetched
        voices[id] = Voice(at: now)
        Task {
            let result = await Proc.run("/usr/bin/python3", ["-I", Self.dictationScript.path, path.path], timeout: 120)
            try? FileManager.default.removeItem(at: path)
            self.finish(id, result, seconds: Double(audio.count) * 2 / 16000, started: now)
        }
        return (id, nil)
    }

    private func finish(_ id: String, _ result: Proc.Result?, seconds: Double, started: Date) {
        var voice = voices[id] ?? Voice(at: started)
        voice.done = true
        let doc = result.flatMap { try? JSONDecoder().decode(JSON.self, from: Data($0.out.utf8)) }
        if let text = doc?["text"]?.string { voice.text = text } else { voice.error = doc?["error"]?.string ?? "transcription failed" }
        voices[id] = voice
        let outcome = voice.error ?? "\(voice.text?.count ?? 0) chars"
        SwiftRoutes.trail(String(format: "voice %@ (%.1f s) → %@ in %.1f s [swift]", id, seconds, outcome, Date().timeIntervalSince(started)))
    }

    /// GET /api/voice?id=: pending, the text, or the error — one read only, so the text does not linger on the Mac.
    func fetch(_ id: String?) -> (status: Int, body: JSON) {
        guard let id, let voice = voices[id] else { return (404, ["error": "unknown recording"]) }
        guard voice.done else { return (200, ["pending": true]) }
        voices[id] = nil
        if let error = voice.error { return (200, ["error": .string(error)]) }
        return (200, ["text": .string(voice.text ?? "")])
    }
}

/// The WebSocket clients of 7352 /ws (the mock page): hello → the state; a command → its ack; the hub pushes the state
/// when it changes and every new event, as the Lua bridge did (it could reach one client only; this reaches all).
actor WebSocketHub {
    static let shared = WebSocketHub()
    private var clients: [UUID: WebSocketOutboundWriter] = [:]

    func add(_ id: UUID, _ writer: WebSocketOutboundWriter) { clients[id] = writer }
    func remove(_ id: UUID) { clients[id] = nil }

    func broadcast(_ text: String) async {
        for (id, writer) in clients {
            do { try await writer.write(.text(text)) } catch { clients[id] = nil }
        }
    }

    /// One client's session, until it closes.
    static func serve(_ inbound: WebSocketInboundStream, _ outbound: WebSocketOutboundWriter) async throws {
        let id = UUID()
        await shared.add(id, outbound)
        defer { Task { await shared.remove(id) } }
        for try await message in inbound.messages(maxSize: WebSocketPipe.maxMessage) {
            guard case .text(let text) = message else { continue }
            let decoded = try? JSONDecoder().decode(JSON.self, from: Data(text.utf8))
            let request: JSON = (decoded?.isTable == true) ? decoded! : [:]
            let reply: String
            if request["cmd"]?.string == "hello" {
                reply = await BridgeState.shared.stateMessage(since: request["since"])
            } else if let ack = await CommandCenter.shared.run(request, via: "ws") {
                reply = String(decoding: (try? JSONEncoder().encode(ack)) ?? Data(), as: UTF8.self)
            } else {
                // Not run in Swift right now (a key command before Accessibility): Lua runs it, as it did for /ws.
                let token = BridgeFront.config()["token"] as? String ?? ""
                let answer = await LuaCommand.forward(headers: ["Authorization": "Bearer " + token, "Content-Type": "application/json"],
                                                      body: Data(text.utf8))
                reply = String(decoding: answer.body, as: UTF8.self)
            }
            try await outbound.write(.text(reply))
        }
    }
}

enum MockPage {
    static let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projects/Floatrx/clawd/bridge/index.html")
}
