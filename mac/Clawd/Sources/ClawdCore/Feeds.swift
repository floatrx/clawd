import Foundation

/// The knob's Prompt Palette, PR Radar and Wi-Fi list.
extension Core {
    // MARK: Prompts

    /// The palette's limits: groups, prompts per group, code points per prompt.
    public static let PROMPT_GROUPS = 6
    public static let PROMPTS_PER_GROUP = 12
    public static let PROMPT_MAX = 200

    /// Stock prompts in groups, typed into the agent on screen by `say`. ~/.config/orca-deck/prompts.json replaces
    /// them: [{ "name": "…", "prompts": ["…", …] }, …].
    public static let DEFAULT_PROMPTS: [PromptGroup] = [
        PromptGroup(name: "Робота", prompts: ["продовжуй", "що далі?", "поясни, що ти зробив", "покажи diff змін", "зупинись і підсумуй"]),
        PromptGroup(name: "Перевірка", prompts: ["запусти тести", "запусти lint і tsc -b", "перевір візуально", "зроби code review змін", "що лишилось у .work/todo.md?"]),
        PromptGroup(name: "Відповіді", prompts: ["так", "ні", "ок, роби", "зачекай, не роби цього", "давай простіше"]),
    ]

    /// The palette from a decoded prompts.json, trimmed to the knob's limits; the defaults when it is not usable.
    public static func promptsOf(_ doc: JSON?) -> [PromptGroup] {
        var out = [PromptGroup]()
        for group in doc?.luaItems ?? [] {
            if out.count >= PROMPT_GROUPS { break }
            guard group.isTable, let name = group["name"]?.string, let list = group["prompts"], list.isTable else { continue }
            var prompts = [String]()
            for p in list.luaItems {
                if let p = p.string, Lua.hasNonSpace(p), prompts.count < PROMPTS_PER_GROUP, Lua.length(p) <= PROMPT_MAX {
                    prompts.append(p)
                }
            }
            if !prompts.isEmpty { out.append(PromptGroup(name: name, prompts: prompts)) }
        }
        return out.isEmpty ? DEFAULT_PROMPTS : out
    }

    // MARK: PR Radar

    /// One GitHub GraphQL query (via `gh api graphql`) for the user's open PRs and the ones waiting on their review.
    public static let PR_QUERY = """
        query {
          viewer { pullRequests(states: OPEN, first: 20, orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { ...pr } } }
          search(type: ISSUE, query: "is:pr is:open review-requested:@me archived:false", first: 10) { nodes { ...pr } }
        }
        fragment pr on PullRequest {
          number title url isDraft reviewDecision repository { nameWithOwner }
          commits(last: 1) { nodes { commit { statusCheckRollup { state }
            checkSuites(first: 20) { nodes { conclusion workflowRun { databaseId } } } } } }
        }
        """
    public static let PR_MAX = 10

    static let checks = ["SUCCESS": "ok", "FAILURE": "fail", "ERROR": "fail", "PENDING": "run", "EXPECTED": "run"]

    static func prOf(_ node: JSON, mine: Bool) -> PR? {
        guard node.isTable, let number = node["number"].luaNumber, let repository = node["repository"],
            repository.isTable
        else { return nil }
        // Lua concatenates nameWithOwner and errors when it is missing; such a node is skipped here.
        guard let repo = repository["nameWithOwner"]?.string else { return nil }
        let commitNode = node["commits"]?["nodes"]?[0]
        let commit = commitNode?["commit"] ?? .object([:])
        let rollup = commit["statusCheckRollup"]?["state"]?.string
        var failed = [Int]()
        for suite in commit["checkSuites"]?["nodes"]?.luaItems ?? [] {
            let conclusion = suite["conclusion"]?.string
            if let run = suite["workflowRun"]?["databaseId"].luaNumber, conclusion == "FAILURE" || conclusion == "TIMED_OUT",
                let id = Lua.integer(run)
            {
                failed.append(id)
            }
        }
        let decision = node["reviewDecision"]?.string
        let review = decision == "APPROVED" ? "approved" : decision == "CHANGES_REQUESTED" ? "changes" : ""
        // The key keeps the number as Orca's JSON wrote it: a string stays as is, a number prints without ".0".
        let numberText = node["number"]?.string ?? Lua.numberText(number)
        return PR(
            key: repo + "#" + numberText, repo: repo, number: Lua.integer(number) ?? 0,
            title: node["title"]?.string ?? "", url: node["url"]?.string,
            checks: rollup.flatMap { checks[$0] } ?? "none", mine: mine, draft: node["isDraft"].isTrue,
            review: review, failedRuns: failed
        )
    }

    /// The radar's list from the GraphQL answer: review requests first, then the user's own; within each, failing
    /// first, then running, then the rest, in the answer's order; at most PR_MAX. nil when the answer has no data.
    public static func prsOf(_ doc: JSON?) -> [PR]? {
        guard let data = doc?["data"], data.isTable else { return nil }
        var out = [PR]()
        var seen = Set<String>()
        func add(_ nodes: JSON?, mine: Bool) {
            for node in nodes?.luaItems ?? [] {
                if let pr = prOf(node, mine: mine), !seen.contains(pr.key) {
                    seen.insert(pr.key)
                    out.append(pr)
                }
            }
        }
        add(data["search"]?["nodes"], mine: false)  // waiting on you: before your own
        add(data["viewer"]?["pullRequests"]?["nodes"], mine: true)
        let rank = ["fail": 1, "run": 2, "ok": 3, "none": 4]
        let sorted = out.enumerated().sorted { a, b in
            if a.element.mine != b.element.mine { return !a.element.mine }
            let ra = rank[a.element.checks] ?? 5, rb = rank[b.element.checks] ?? 5
            if ra != rb { return ra < rb }
            return a.offset < b.offset
        }
        return Array(sorted.prefix(PR_MAX).map(\.element))
    }

    /// Why a pr command cannot run against the cached list, or nil and the PR. `n` names a PR the radar knows (the
    /// knob never sends a URL); `action`: open | rerun (rerun needs a failed run).
    public static func prProblem(_ message: JSON, _ prs: [PR]?) -> (problem: String?, pr: PR?) {
        let action = message["action"]?.string
        guard action == "open" || action == "rerun" else { return ("pr needs action open|rerun", nil) }
        guard let n = message["n"]?.string else { return ("pr needs n", nil) }
        for pr in prs ?? [] where pr.key == n {
            if action == "rerun" && pr.failedRuns.isEmpty { return ("no failed run to re-run", nil) }
            if action == "open" && !(pr.url?.hasPrefix("https://github.com/") ?? false) { return ("no GitHub URL", nil) }
            return (nil, pr)
        }
        return ("unknown PR", nil)
    }

    // MARK: Wi-Fi

    public static let WIFI_MAX = 8

    /// The knob's Wi-Fi networks from a decoded ~/.config/orca-deck/wifi.json: [{ssid, pass}], at most 8, WPA rules
    /// (an SSID of 1–32 bytes; a password of 8–63 bytes, or none for an open network). Bad entries are dropped.
    public static func wifiOf(_ doc: JSON?) -> [WiFiNetwork] {
        var out = [WiFiNetwork]()
        var seen = Set<String>()
        for n in doc?.luaItems ?? [] {
            if out.count >= WIFI_MAX { break }
            guard n.isTable, let ssid = n["ssid"]?.string else { continue }
            // Lua `n.pass or ""`: a missing (or false) password is an open network; any other non-string is dropped.
            let rawPass = n["pass"]
            let pass: String
            if rawPass == nil || rawPass == .bool(false) { pass = "" } else if let s = rawPass?.string { pass = s } else { continue }
            let s = ssid.utf8.count, p = pass.utf8.count
            if s >= 1, s <= 32, p == 0 || (p >= 8 && p <= 63), !seen.contains(ssid) {
                seen.insert(ssid)
                out.append(WiFiNetwork(ssid: ssid, pass: pass))
            }
        }
        return out
    }

    /// wifi.json with `ssid` added (or its password replaced), first in the list; nil and a problem when it breaks the
    /// WPA rules. An older entry beyond WIFI_MAX falls off the end.
    public static func wifiWith(_ list: JSON?, _ ssid: String?, _ pass: String?) -> (list: [WiFiNetwork]?, problem: String?) {
        guard let ssid, ssid.utf8.count >= 1, ssid.utf8.count <= 32 else {
            return (nil, "the network name must be 1–32 bytes")
        }
        guard let pass, pass.utf8.isEmpty || (pass.utf8.count >= 8 && pass.utf8.count <= 63) else {
            return (nil, "a Wi-Fi password is 8–63 characters (or none for an open network)")
        }
        var out = [WiFiNetwork(ssid: ssid, pass: pass)]
        for n in wifiOf(list) where n.ssid != ssid && out.count < WIFI_MAX { out.append(n) }
        return (out, nil)
    }
}

/// A group of the Prompt Palette.
public struct PromptGroup: Codable, Equatable, Sendable {
    public var name: String
    public var prompts: [String]

    public init(name: String, prompts: [String]) {
        self.name = name
        self.prompts = prompts
    }
}

/// A PR of the radar: { key = "owner/repo#12", repo, number, title, url, checks = ok|fail|run|none, mine, draft,
/// review = approved|changes|"", failedRuns = [run ids] }.
public struct PR: Codable, Equatable, Sendable {
    public var key: String
    public var repo: String
    public var number: Int
    public var title: String
    public var url: String?
    public var checks: String
    public var mine: Bool
    public var draft: Bool
    public var review: String
    public var failedRuns: [Int]

    public init(
        key: String, repo: String = "", number: Int = 0, title: String = "", url: String? = nil,
        checks: String = "none", mine: Bool = false, draft: Bool = false, review: String = "", failedRuns: [Int] = []
    ) {
        self.key = key
        self.repo = repo
        self.number = number
        self.title = title
        self.url = url
        self.checks = checks
        self.mine = mine
        self.draft = draft
        self.review = review
        self.failedRuns = failedRuns
    }
}

/// A Wi-Fi network the knob may join.
public struct WiFiNetwork: Codable, Equatable, Sendable {
    public var ssid: String
    public var pass: String

    public init(ssid: String, pass: String) {
        self.ssid = ssid
        self.pass = pass
    }
}
