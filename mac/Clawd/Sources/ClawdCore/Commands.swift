import Foundation

/// The agent screen (apex-v2) and the checks of `/api/cmd` commands.
extension Core {
    public static let SAY_MAX = 2000
    static let VARIANTS_MAX = 5

    /// "structured-agent-session-claude_82c20d91_…:<leaf>" → "claude_82c20d91_…". nil for terminal panes and for
    /// anything that is not a plain id, because the id becomes a file name under next-pending/.
    public static func sessionIdOf(_ agentId: String?) -> String? {
        let prefix = "structured-agent-session-"
        guard let agentId, agentId.hasPrefix(prefix) else { return nil }
        let rest = agentId.utf8.dropFirst(prefix.utf8.count)
        // ([^:]+): — at least one byte before the first colon.
        guard let colon = rest.firstIndex(of: 58), colon != rest.startIndex else { return nil }
        let id = rest[..<colon]
        guard id.allSatisfy({ Lua.isAlnum($0) || $0 == 95 || $0 == 45 }) else { return nil }
        return Lua.string(id)
    }

    /// The Next variants of a next-pending file: non-empty trimmed lines, in order, at most 5.
    public static func parseVariants(_ text: String?) -> [String] {
        var variants = [String]()
        for line in Lua.split(text ?? "", on: 10) where !line.isEmpty {
            let variant = Lua.trim(line)
            if variant != "" && variants.count < VARIANTS_MAX { variants.append(variant) }
        }
        return variants
    }

    /// Whether a sent text used the pending variants: it is one of them, or carries one (the watch sends several
    /// ticked variants as a numbered list). Then the variants are spent, like after Orca's →.
    public static func usesVariants(_ text: String?, _ variants: [String]?) -> Bool {
        guard let text else { return false }
        for variant in variants ?? [] {
            // A plain find: an empty variant is found in any text, as string.find(text, "", 1, true) is.
            if text == variant || variant.isEmpty || text.utf8.contains(subsequence: variant.utf8) { return true }
        }
        return false
    }

    /// The message without its trailing run of "Next: `…`" lines (blank lines between them allowed) — the same run
    /// the Stop hook (~/.claude/hooks/next-prefill.sh) turns into variants.
    public static func stripNextLines(_ message: String?) -> String {
        guard let message else { return "" }
        var lines = Lua.split(message, on: 10)
        while let line = lines.last, isBlank(line) || isNextLine(line) { lines.removeLast() }
        return Lua.trim(lines.joined(separator: "\n"))
    }

    private static func isBlank(_ line: String) -> Bool { !Lua.hasNonSpace(line) }

    /// `line:match("^%s*Next:%s*`[^`]+`")` — the pattern is anchored at the start only.
    private static func isNextLine(_ line: String) -> Bool {
        var bytes = line.utf8[...]
        while let b = bytes.first, Lua.isSpace(b) { bytes = bytes.dropFirst() }
        guard bytes.starts(with: "Next:".utf8) else { return false }
        bytes = bytes.dropFirst(5)
        while let b = bytes.first, Lua.isSpace(b) { bytes = bytes.dropFirst() }
        guard bytes.first == 96 else { return false }  // "`"
        bytes = bytes.dropFirst()
        guard let close = bytes.firstIndex(of: 96) else { return false }
        return close != bytes.startIndex
    }

    /// Why a say command cannot run, or nil when it can.
    public static func sayProblem(_ message: JSON) -> String? {
        guard let id = message["id"]?.string, id != "" else { return "say needs an agent id" }
        guard let text = message["text"]?.string, Lua.hasNonSpace(text) else { return "say needs text" }
        if Lua.length(text) > SAY_MAX { return "text is longer than \(SAY_MAX) characters" }
        return nil
    }

    /// Commands that need the bearer token, so the unauthenticated WebSocket may not send them.
    static let tokenCommands: Set<String> = [
        "say", "answer", "mac", "jog", "focus", "pr", "meeting", "wifi_add", "app", "stay_awake",
    ]

    /// Why `cmd` may not run over the transport `via` ("ws" or "http <addr>"), or nil when it may. `say` types into a
    /// Claude session that runs with bypassed permissions, and `answer` decides for it, so both need the bearer token:
    /// any web page can open ws://localhost:7352/ws, and the WebSocket has no auth.
    public static func commandRefusal(_ cmd: String?, _ via: String?) -> String? {
        if let cmd, tokenCommands.contains(cmd), via == "ws" { return "\(cmd) needs the bearer token: use POST /api/cmd" }
        return nil
    }

    /// The knob's Mac remote (cmd "mac"): what `action` may be. inmute / involume: the Mac's microphone.
    public static let MAC_ACTIONS: Set<String> = ["volume", "mute", "play", "next", "prev", "inmute", "involume"]

    /// Why a mac command cannot run, or nil when it can. `volume` / `involume` take `value`: a step (-100…100, percent
    /// points); `inmute` takes an optional boolean `value` (set it; without one, toggle).
    public static func macProblem(_ message: JSON) -> String? {
        guard let action = message["action"]?.string, MAC_ACTIONS.contains(action) else {
            return "mac needs action volume|mute|play|next|prev|inmute|involume"
        }
        if action == "inmute" {
            if let value = message["value"], value.bool == nil { return "inmute takes a boolean value" }
            return nil
        }
        if action == "volume" || action == "involume" {
            guard let v = message["value"].luaNumber, v >= -100, v <= 100 else {
                return "volume needs a value step from -100 to 100"
            }
        }
        return nil
    }

    /// The knob's Jog Wheel (cmd "jog"): the crown as a precise wheel for the front app.
    public static let JOG_MODES: Set<String> = ["scroll", "undo", "tab", "zoom", "frame"]
    /// Detents per command: the knob batches every 80 ms, a fast spin stays below this.
    public static let JOG_MAX = 20

    /// Why a jog command cannot run, or nil. `value`: signed detents (+ = down / redo / next / in / forward);
    /// `reset` (zoom only) instead of a value: back to 100 %.
    public static func jogProblem(_ message: JSON) -> String? {
        guard let mode = message["mode"]?.string, JOG_MODES.contains(mode) else {
            return "jog needs mode scroll|undo|tab|zoom|frame"
        }
        if message["reset"].isTruthy {
            return mode == "zoom" ? nil : "only zoom resets"
        }
        guard let v = message["value"].luaNumber, v != 0, v == v.rounded(.down), abs(v) <= Double(JOG_MAX) else {
            return "jog needs a whole value from -\(JOG_MAX) to \(JOG_MAX)"
        }
        return nil
    }

    /// The knob's Focus Mode: macOS has no public Focus API, so the bridge runs two Shortcuts the user made once.
    public static let FOCUS_SHORTCUTS = ["on": "Knob Focus On", "off": "Knob Focus Off"]

    /// The Shortcut name for a focus command, or nil and why not.
    public static func focusShortcut(_ message: JSON) -> (name: String?, problem: String?) {
        guard let on = message["on"]?.bool else { return (nil, "focus needs on: true|false") }
        return (FOCUS_SHORTCUTS[on ? "on" : "off"], nil)
    }
}

// MARK: - Questions

extension Core {
    /// Longest id Orca takes for an item or an option (AGENT_SESSION_RESPONSE_OPTION_ID_MAX_LENGTH), in bytes.
    static let ID_MAX = 1024
    public static let QUESTION_OPTIONS_MAX = 6
    public static let QUESTIONS_MAX = 4
    static let QUESTION_TEXT_MAX = 1500
    static let OPTION_LABEL_MAX = 120

    static func isId(_ value: JSON?) -> Bool {
        guard let s = value?.string else { return false }
        return s != "" && s.utf8.count <= ID_MAX
    }

    /// Why an answer command cannot run, or nil when it can.
    public static func answerProblem(_ message: JSON) -> String? {
        if !isId(message["id"]) { return "answer needs an agent id" }
        if !isId(message["itemId"]) { return "answer needs the question's item id" }
        guard let revision = message["revision"]?.number, revision >= 1, revision == revision.rounded(.down) else {
            return "answer needs the question's revision"
        }
        if let answers = message["answers"] {  // several questions / multi-select: [{questionId, optionIds = {…}}]
            guard answers.isTable, answers.luaLength > 0, answers.luaLength <= QUESTIONS_MAX else {
                return "answers needs one entry per question"
            }
            let bad = "each answer needs a question id and its option ids"
            for a in answers.luaItems {
                guard a.isTable, isId(a["questionId"]), let optionIds = a["optionIds"], optionIds.isTable,
                    optionIds.luaLength > 0
                else { return bad }
                for id in optionIds.luaItems where !isId(id) { return bad }
            }
            return nil
        }
        if !isId(message["optionId"]) { return "answer needs an option id" }
        return nil
    }

    private static func optionsOf(_ list: JSON?) -> [QuestionOption] {
        var options = [QuestionOption]()
        for option in list?.luaItems ?? [] {
            if options.count >= QUESTION_OPTIONS_MAX { break }
            if option.isTable, isId(option["id"]), let id = option["id"]?.string {
                options.append(QuestionOption(id: id, label: clip(option["label"], OPTION_LABEL_MAX)))
            }
        }
        return options
    }

    /// The pending question agent.cjs read, checked and clipped for GET /api/agent; nil when there is none or it is
    /// malformed. A question without options cannot be answered with a tap.
    public static func questionOf(_ raw: JSON?) -> Question? {
        guard let raw, raw.isTable, isId(raw["itemId"]), let itemId = raw["itemId"]?.string,
            let revision = raw["revision"]?.number
        else { return nil }
        let options = optionsOf(raw["options"])
        // Every question of the item, for the knob to answer as a group (multi-select too). A malformed question
        // ends the list (the Lua loop breaks), unlike a malformed option, which is skipped.
        var questions = [QuestionItem]()
        for q in raw["questions"]?.luaItems ?? [] {
            if questions.count >= QUESTIONS_MAX || !q.isTable || !isId(q["id"]) { break }
            questions.append(QuestionItem(
                id: q["id"]?.string ?? "",
                text: clip(q["text"], 400),
                header: q["header"]?.string.map { clip($0, 40) },
                multiSelect: q["multiSelect"].isTrue,
                options: optionsOf(q["options"])
            ))
        }
        var groupAnswerable = raw["groupAnswerable"].isTrue && (raw["questions"]?.isTable ?? false)
            && questions.count == (raw["questions"]?.luaLength ?? -1)
        if questions.contains(where: { $0.options.isEmpty }) { groupAnswerable = false }
        return Question(
            itemId: itemId,
            revision: revision,
            text: clip(raw["text"], QUESTION_TEXT_MAX),
            header: raw["header"]?.string.map { clip($0, 40) },
            options: options,
            answerable: raw["answerable"].isTrue && !options.isEmpty,
            questions: questions.isEmpty ? nil : questions,
            groupAnswerable: groupAnswerable
        )
    }
}

public struct QuestionOption: Codable, Equatable, Sendable {
    public var id: String
    public var label: String
}

public struct QuestionItem: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var header: String?
    public var multiSelect: Bool
    public var options: [QuestionOption]
}

/// The pending question for GET /api/agent.
public struct Question: Codable, Equatable, Sendable {
    public var itemId: String
    /// Orca's revision, a whole number; written without a fraction.
    public var revision: Double
    public var text: String
    public var header: String?
    public var options: [QuestionOption]
    public var answerable: Bool
    public var questions: [QuestionItem]?
    public var groupAnswerable: Bool

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(itemId, forKey: .itemId)
        try c.encode(JSON.number(revision), forKey: .revision)
        try c.encode(text, forKey: .text)
        try c.encodeIfPresent(header, forKey: .header)
        try c.encode(options, forKey: .options)
        try c.encode(answerable, forKey: .answerable)
        try c.encodeIfPresent(questions, forKey: .questions)
        try c.encode(groupAnswerable, forKey: .groupAnswerable)
    }
}

extension Sequence where Element: Equatable {
    /// Whether `subsequence` appears contiguously (a plain, byte-wise `string.find`).
    func contains<S: Collection>(subsequence: S) -> Bool where S.Element == Element {
        let hay = Array(self)
        let needle = Array(subsequence)
        guard !needle.isEmpty else { return true }
        guard hay.count >= needle.count else { return false }
        for start in 0...(hay.count - needle.count) where hay[start] == needle[0] {
            if Array(hay[start..<(start + needle.count)]) == needle { return true }
        }
        return false
    }
}
