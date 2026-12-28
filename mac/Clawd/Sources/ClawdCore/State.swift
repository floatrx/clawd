import Foundation

/// The bridge core (bridge/core.lua, protocol v1 — protocol.md): buckets, the lead agent, events, the event log,
/// HTTP helpers and the ntfy message. Every function is pure, so ClawdCoreTests can test it.
public enum Core {
    public static let PROTOCOL = 1

    /// Orca's AGENT_STATUS_STATES (shared/agent-status-types.js:29) → protocol buckets.
    static let buckets = ["working": "working", "done": "done", "blocked": "attention", "waiting": "attention"]

    /// Higher wins the lead.
    static let urgency = ["idle": 1, "done": 2, "working": 3, "attention": 4]

    /// The protocol bucket of an Orca state: working | done | attention, else idle.
    public static func bucket(_ state: JSON?) -> String {
        state?.string.flatMap { buckets[$0] } ?? "idle"
    }

    /// `text` on one line (whitespace runs become one space, ends trimmed), cut to `limit` code points plus "…".
    /// Non-strings become "".
    public static func clip(_ text: JSON?, _ limit: Int) -> String { clip(text?.string, limit) }

    /// `text` on one line, cut to `limit` code points plus "…"; nil becomes "".
    public static func clip(_ text: String?, _ limit: Int) -> String {
        guard let text else { return "" }
        // gsub("%s+", " "): every run of ASCII whitespace becomes one space.
        var collapsed = [UInt8]()
        var inSpace = false
        for b in text.utf8 {
            if Lua.isSpace(b) {
                if !inSpace { collapsed.append(32) }
                inSpace = true
            } else {
                collapsed.append(b)
                inSpace = false
            }
        }
        let line = Lua.trim(Lua.string(collapsed))
        let scalars = line.unicodeScalars
        guard scalars.count > limit else { return line }
        var cut = String.UnicodeScalarView()
        cut.append(contentsOf: scalars.prefix(max(limit, 0)))
        return String(cut) + "…"
    }

    /// The agent that most needs the user; ties keep Orca's order. nil when there are no agents.
    static func leadOf(_ agents: [Agent]) -> Agent? {
        var lead: Agent?
        for agent in agents {
            if lead == nil || (urgency[agent.bucket] ?? 0) > (urgency[lead!.bucket] ?? 0) { lead = agent }
        }
        return lead
    }

    /// `orca worktree ps --json` → protocol worktrees, in the CLI's order.
    public static func worktreesOf(_ doc: JSON?) -> [Worktree] {
        var worktrees = [Worktree]()
        for worktree in doc?["result"]?["worktrees"]?.luaItems ?? [] {
            var agents = [Agent]()
            // An agent without a paneKey has no id for clients to address; it is left out.
            for agent in worktree["agents"]?.luaItems ?? [] {
                guard let paneKey = agent["paneKey"]?.string else { continue }
                agents.append(Agent(
                    id: paneKey,
                    kind: agent["agentType"]?.string,
                    chat: paneKey.hasPrefix("structured-agent-session"),
                    state: agent["state"]?.string,
                    bucket: bucket(agent["state"]),
                    interrupted: agent["interrupted"].isTrue,
                    tool: agent["toolName"]?.string,
                    prompt: clip(agent["prompt"], 90),
                    last: clip(agent["lastAssistantMessage"], 140),
                    since: agent["stateStartedAt"]
                ))
            }
            let id = worktree["worktreeId"]?.string
            let repo = worktree["repo"]?.string
            var branch = worktree["branch"]?.string ?? ""
            if branch.hasPrefix("refs/heads/") { branch.removeFirst("refs/heads/".count) }
            worktrees.append(Worktree(
                id: id,
                // Lua `displayName or repo or worktreeId`: an empty string does not fall through.
                name: worktree["displayName"]?.string ?? repo ?? id,
                repo: repo,
                branch: branch,
                active: worktree["isActive"].isTrue,
                status: worktree["status"]?.string,
                lead: leadOf(agents),
                agents: agents
            ))
        }
        return worktrees
    }

    /// Compares each agent's bucket with `previous` (agentId → bucket from the last poll). Returns the events
    /// (without seq/at — the event log adds them) and the new agentId → bucket map.
    public static func transitions(_ previous: [String: String], _ worktrees: [Worktree])
        -> (events: [Event], seen: [String: String])
    {
        var events = [Event]()
        var seen = [String: String]()
        for worktree in worktrees {
            for agent in worktree.agents {
                let now = agent.bucket
                var kind: String?
                if let before = previous[agent.id], before != now {
                    if now == "attention" {
                        kind = "attention"
                    } else if now == "done" && before == "working" && !agent.interrupted {
                        kind = "done"
                    }
                }
                if let kind {
                    events.append(Event(kind: kind, worktreeId: worktree.id, worktree: worktree.name, agentId: agent.id))
                }
                seen[agent.id] = now
            }
        }
        return (events, seen)
    }

    /// The agent with `id` and its worktree, or nil.
    public static func agentById(_ worktrees: [Worktree], _ id: String?) -> (agent: Agent, worktree: Worktree)? {
        for worktree in worktrees {
            for agent in worktree.agents where agent.id == id { return (agent, worktree) }
        }
        return nil
    }

    /// The ntfy JSON publish body for `event`. Only the worktree name and the kind — never prompt text.
    public static func ntfyMessage(_ event: Event, _ repo: String?, _ topic: String?) -> NtfyMessage {
        var title = event.worktree ?? ""
        if let repo, repo != "", repo != event.worktree { title += " · " + repo }
        let attention = event.kind == "attention"
        return NtfyMessage(
            topic: topic,
            title: title,
            message: attention ? "needs you" : "done",
            tags: [attention ? "warning" : "white_check_mark"],
            priority: attention ? 4 : 3
        )
    }
}

/// One agent of a worktree, as `/api/state` sends it.
public struct Agent: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String?
    public var chat: Bool
    public var state: String?
    public var bucket: String
    public var interrupted: Bool
    public var tool: String?
    public var prompt: String
    public var last: String
    /// Orca's stateStartedAt, passed through as it came.
    public var since: JSON?

    public init(
        id: String = "", kind: String? = nil, chat: Bool = false, state: String? = nil, bucket: String = "idle",
        interrupted: Bool = false, tool: String? = nil, prompt: String = "", last: String = "", since: JSON? = nil
    ) {
        self.id = id
        self.kind = kind
        self.chat = chat
        self.state = state
        self.bucket = bucket
        self.interrupted = interrupted
        self.tool = tool
        self.prompt = prompt
        self.last = last
        self.since = since
    }
}

/// One worktree, as `/api/state` sends it.
public struct Worktree: Codable, Equatable, Sendable {
    public var id: String?
    public var name: String?
    public var repo: String?
    public var branch: String
    public var active: Bool
    public var status: String?
    public var lead: Agent?
    public var agents: [Agent]

    public init(
        id: String? = nil, name: String? = nil, repo: String? = nil, branch: String = "", active: Bool = false,
        status: String? = nil, lead: Agent? = nil, agents: [Agent] = []
    ) {
        self.id = id
        self.name = name
        self.repo = repo
        self.branch = branch
        self.active = active
        self.status = status
        self.lead = lead
        self.agents = agents
    }
}

/// An event: `kind`, `worktreeId`, `worktree`, `agentId`; the event log adds `type`, `v`, `seq` and `at`.
public struct Event: Codable, Equatable, Sendable {
    public var type: String?
    public var v: Int?
    public var seq: Int?
    public var at: Int?
    public var kind: String
    public var worktreeId: String?
    public var worktree: String?
    public var agentId: String?

    public init(kind: String, worktreeId: String? = nil, worktree: String? = nil, agentId: String? = nil) {
        self.kind = kind
        self.worktreeId = worktreeId
        self.worktree = worktree
        self.agentId = agentId
    }
}

/// The last `capacity` events. `seq` starts at `firstSeq` (the boot time in ms) and grows by 1.
public final class EventLog {
    public private(set) var seq: Int
    public private(set) var events: [Event] = []
    public let capacity: Int

    public init(firstSeq: Int, capacity: Int) {
        self.seq = firstSeq
        self.capacity = capacity
    }

    /// Stamps `event` with type, v, the next seq and `at`, keeps it, and returns it.
    @discardableResult
    public func add(_ event: Event, at: Int) -> Event {
        seq += 1
        var event = event
        event.type = "event"
        event.v = Core.PROTOCOL
        event.seq = seq
        event.at = at
        events.append(event)
        if events.count > capacity { events.removeFirst() }
        return event
    }

    /// Events with seq > since. No `since` (or one that is not a number) → nothing: a fresh client replays no pulses.
    public func after(_ since: JSON?) -> [Event] {
        guard let since = since.luaNumber else { return [] }
        return events.filter { Double($0.seq ?? 0) > since }
    }
}

extension Core {
    /// The last `capacity` events, `seq` starting at `firstSeq`.
    public static func newEventLog(_ firstSeq: Int, _ capacity: Int) -> EventLog {
        EventLog(firstSeq: firstSeq, capacity: capacity)
    }
}

/// The ntfy JSON publish body.
public struct NtfyMessage: Codable, Equatable, Sendable {
    public var topic: String?
    public var title: String
    public var message: String
    public var tags: [String]
    public var priority: Int
}
