import Foundation
import Security

/// bridge/agent.cjs in Swift (.work/plans/clawd-hub-bridge.md step 3): reads and writes one Orca chat session through
/// the runtime RPCs. Every mode returns the same JSON object agent.cjs prints, so the bridge can swap one for the other.
public struct OrcaAgent: Sendable {
    public let client: OrcaClient
    public let sessionId: String
    static let historyLimit = 40

    public init(sessionId: String, client: OrcaClient = OrcaClient()) {
        self.sessionId = sessionId
        self.client = client
    }

    public enum Failure: Error, CustomStringConvertible {
        case message(String)
        public var description: String { if case .message(let text) = self { return text }; return "" }
    }

    // MARK: modes

    /// history → {message, working, fence, question?}
    public func history() async throws -> JSON {
        let page = try await tail()
        var out: [String: JSON] = ["message": .string(Self.newestAssistantText(page)),
                                   "working": .bool(page["working"].isTrue), "fence": page["fence"] ?? .null]
        if let question = Self.pendingQuestion(page) { out["question"] = question }
        return .object(out)
    }

    /// context → {used, window, percentage, model} from the latest turn's contextUsage.
    public func context() async throws -> JSON {
        let page = try await tail()
        let used = page["latestTurn"]?["turn"]?["contextUsage"]?["used"]
        return ["used": used?["usedTokens"] ?? .null, "window": used?["windowTokens"] ?? .null,
                "percentage": used?["percentage"] ?? .null, "model": used?["model"] ?? .null]
    }

    /// stop → {stopped: true}: agentSession.cancel without a turn id (Orca's Stop button).
    public func stop() async throws -> JSON {
        try await cancel(try await tail())
        return ["stopped": true]
    }

    /// say → {sent: true, dispatch}: `agent.send`, as `orca agent send`; a busy chat queues it behind the turn.
    public func say(_ text: String) async throws -> JSON {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.message("empty text") }
        let answer = try await client.call("agent.send", ["id": .string("orca_session_id:" + sessionId), "text": .string(text)])
        if answer == .null || answer["status"]?.string == "refused" {
            throw Failure.message(answer["message"]?.string ?? answer["code"]?.string ?? "send refused")
        }
        return ["sent": true, "dispatch": answer["status"] ?? .null]
    }

    /// answer → {answered: true[, via: "message"]}. `request`: {itemId, revision, optionId | answers}.
    /// agentSession.respondToQuestion first; on Orca's «Only a person…» refusal the turn is stopped and the picked
    /// labels go as a plain message (Orca takes answers only from its own desktop / mobile clients).
    public func answer(_ request: JSON) async throws -> JSON {
        var optionId = request["optionId"]?.string
        if case .array(let picks)? = request["answers"] {
            // Several questions or a multi-select: one "question-group:" option, Orca's renderer encoding, "%" escaped.
            let group: JSON = .array(picks.map { ["questionId": $0["questionId"] ?? .null, "optionIds": $0["optionIds"] ?? .null] })
            optionId = "question-group:" + Self.jsJSON(group).replacingOccurrences(of: "%", with: "%25")
        }
        guard let itemId = request["itemId"]?.string, let optionId, let revision = request["revision"]?.number,
              revision == revision.rounded() else {
            throw Failure.message("answer needs itemId, revision and optionId")
        }
        let page = try await tail()
        let fields: JSON = ["itemId": .string(itemId), "expectedRevision": .number(revision), "optionId": .string(optionId)]
        let envelope = self.envelope("agentSession.respondTo:question", fields, page)
        do {
            let answer = try await client.call("agentSession.respondToQuestion", Self.merge(["envelope": envelope], fields))
            guard answer["ok"].isTrue else {
                throw Failure.message(answer["refusal"]?["details"]?["reason"]?.string ?? answer["refusal"]?["code"]?.string
                                      ?? "answer refused")
            }
            return ["answered": true]
        } catch let error as OrcaClient.Failure {
            guard error.description.contains("Only a person using Orca desktop or mobile") else { throw error }
            try await answerAsMessage(page, request)
            return ["answered": true, "via": "message"]
        }
    }

    /// close → {closed: true}: agentSession.close — only for the scratch sessions tests create (CLAUDE.md).
    public func close() async throws -> JSON {
        _ = try await client.call("agentSession.close", ["sessionId": .string(sessionId)])
        return ["closed": true]
    }

    // MARK: steps

    func tail() async throws -> JSON {
        let answer = try await client.call("agentSession.history",
                                           ["sessionId": .string(sessionId), "direction": "tail", "limit": .number(Double(Self.historyLimit))])
        guard let page = (answer["result"] ?? answer)["page"] else {
            throw Failure.message("no history page")
        }
        return page
    }

    func cancel(_ page: JSON) async throws {
        let fields: JSON = [:]
        let answer = try await client.call("agentSession.cancel", ["envelope": envelope("agentSession.cancel", fields, page)])
        guard answer["ok"].isTrue else {
            throw Failure.message(answer["refusal"]?["details"]?["reason"]?.string ?? answer["refusal"]?["code"]?.string ?? "stop refused")
        }
    }

    /// Stop the turn, wait until it has ended (a send into a stopping turn lands in the queue, and Orca pauses the queue
    /// after a Stop), then send the answer as a person's message.
    func answerAsMessage(_ page: JSON, _ request: JSON) async throws {
        guard let question = Self.pendingQuestion(page), question["itemId"]?.string == request["itemId"]?.string else {
            throw Failure.message("the question is no longer pending")
        }
        let text = try Self.answerText(question, request)
        try await cancel(page)
        var waited = 0
        while try await tail()["working"].isTrue {
            if waited >= 15000 { throw Failure.message("the turn did not stop") }
            try await Task.sleep(for: .milliseconds(500))
            waited += 500
        }
        let sent = try await client.call("agent.send", ["id": .string("orca_session_id:" + sessionId), "text": .string(text)])
        if sent == .null || sent["status"]?.string == "refused" {
            throw Failure.message(sent["message"]?.string ?? sent["code"]?.string ?? "send refused")
        }
    }

    func envelope(_ method: String, _ fields: JSON, _ page: JSON) -> JSON {
        var random = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
        let operation = "\(Int64(Date().timeIntervalSince1970 * 1000))-" + random.map { String(format: "%02x", $0) }.joined()
        return ["sessionId": .string(sessionId), "clientOperationId": .string(operation),
                "expectedRuntimeFence": page["fence"] ?? .null,
                "payloadFingerprint": .string(CanonicalJSON.fingerprint(method: method, sessionId: sessionId, fields: fields))]
    }

    // MARK: pure parts (tested)

    static func sortedItems(_ page: JSON) -> [JSON] {
        page["items"]?.luaItems.enumerated().sorted {
            let a = $0.element["sequence"]?.number ?? 0, b = $1.element["sequence"]?.number ?? 0
            return a == b ? $0.offset < $1.offset : a < b  // JS sort is stable
        }.map(\.element) ?? []
    }

    static func textOf(_ body: JSON) -> String {
        (body["blocks"]?.luaItems ?? []).filter { $0["type"]?.string == "text" }.compactMap { $0["text"]?.string }
            .joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The newest assistant message with text, "" when there is none.
    public static func newestAssistantText(_ page: JSON) -> String {
        for item in sortedItems(page).reversed() {
            let body = item["body"] ?? [:]
            if body["kind"]?.string == "message", body["role"]?.string == "assistant" {
                let text = textOf(body)
                if !text.isEmpty { return text }
            }
        }
        return ""
    }

    /// The newest question the user can still answer (pending and actionable), in agent.cjs's shape.
    public static func pendingQuestion(_ page: JSON) -> JSON? {
        let actionable = Set((page["actionablePromptIds"]?.luaItems ?? []).compactMap(\.string))
        for item in sortedItems(page).reversed() {
            let body = item["body"] ?? [:]
            guard body["kind"]?.string == "question", body["resolution"]?["state"]?.string == "pending",
                  let itemId = item["itemId"]?.string, actionable.contains(itemId) else { continue }
            let questions = body["questions"]?.luaItems
                ?? [["question": body["question"] ?? .null, "options": body["options"] ?? .null, "multiSelect": false]]
            let first = questions.first ?? [:]
            // JS `first.options || body.options || []`: an empty array is truthy there, so only a missing / null
            // first.options falls back to body.options.
            let firstOptions = first["options"]
            let rawOptions = (firstOptions == nil || firstOptions == .null) ? (body["options"]?.luaItems ?? []) : firstOptions!.luaItems
            let options = JSON.array(rawOptions.map { ["id": $0["id"] ?? .null, "label": $0["label"] ?? .null] })
            var out: [String: JSON] = [
                "itemId": .string(itemId), "revision": item["revision"] ?? .null,
                "text": .string(first["question"]?.string ?? body["question"]?.string ?? ""),
                "options": options,
                "answerable": .bool(questions.count == 1 && !first["multiSelect"].isTrue && !rawOptions.isEmpty),
            ]
            if let header = first["header"]?.string, !header.isEmpty { out["header"] = .string(header) }
            if let listed = body["questions"]?.luaItems {
                out["questions"] = .array(listed.map { q in
                    var entry: [String: JSON] = ["id": q["id"] ?? .null, "text": .string(q["question"]?.string ?? ""),
                                                 "multiSelect": .bool(q["multiSelect"].isTrue),
                                                 "options": .array((q["options"]?.luaItems ?? []).map { ["id": $0["id"] ?? .null, "label": $0["label"] ?? .null] })]
                    if let header = q["header"]?.string, !header.isEmpty { entry["header"] = .string(header) }
                    return .object(entry)
                })
                out["groupAnswerable"] = .bool(!listed.isEmpty && listed.allSatisfy { !($0["options"]?.luaItems ?? []).isEmpty })
            }
            return .object(out)
        }
        return nil
    }

    /// The picked options as the text a person would type. Throws on an id that is not an option of the question.
    public static func answerText(_ question: JSON, _ request: JSON) throws -> String {
        let questions = question["questions"]?.luaItems
            ?? [["id": .null, "text": question["text"] ?? "", "options": question["options"] ?? []]]
        let picks: [JSON]
        if case .array(let given)? = request["answers"] {
            picks = given
        } else {
            picks = [["questionId": questions.first?["id"] ?? .null, "optionIds": [request["optionId"] ?? .null]]]
        }
        let lines = try picks.map { pick -> String in
            let asked = questions.first { $0["id"] == pick["questionId"] } ?? (questions.count == 1 ? questions[0] : nil)
            guard let asked else { throw Failure.message("answer names an unknown question") }
            let ids = (pick["optionIds"]?.luaItems ?? [])
            let labels = (asked["options"]?.luaItems ?? []).filter { option in ids.contains { $0 == option["id"] } }
                .compactMap { $0["label"]?.string }
            guard labels.count == ids.count, !labels.isEmpty else { throw Failure.message("answer names an unknown option") }
            return "«\(asked["text"]?.string ?? "")» → \(labels.joined(separator: ", "))"
        }
        return lines.count == 1 ? "Відповідь на твоє питання \(lines[0])" : "Відповіді на твої питання:\n" + lines.joined(separator: "\n")
    }

    /// JSON.stringify of a value in insertion-like order for the question-group option ({questionId, optionIds}).
    static func jsJSON(_ value: JSON) -> String {
        switch value {
        case .array(let items): return "[" + items.map(jsJSON).joined(separator: ",") + "]"
        case .object(let entries):
            // The group objects are built as {questionId, optionIds} in agent.cjs: keep that order.
            let order = ["questionId", "optionIds"]
            let keys = order.filter { entries[$0] != nil } + entries.keys.filter { !order.contains($0) }.sorted()
            return "{" + keys.map { CanonicalJSON.string($0) + ":" + jsJSON(entries[$0]!) }.joined(separator: ",") + "}"
        default: return CanonicalJSON.text(value)
        }
    }

    static func merge(_ a: JSON, _ b: JSON) -> JSON {
        guard case .object(var left) = a, case .object(let right) = b else { return a }
        left.merge(right) { $1 }
        return .object(left)
    }
}
