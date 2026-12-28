import AppKit
import ClawdCore
import Foundation

/// bridge/feeds.lua in Swift (.work/plans/clawd-hub-bridge.md step 8.7, .work/plans/knob-dev-apps.md): the knob's fifteen
/// developer apps. Each app is a *feed* — a header, a hub subtitle and pages of items — built from Orca's state, git,
/// the CLIs and files; the knob draws every feed with one template and sends its gestures back as
/// {"cmd":"app","app","action","key","page","text","agent"}.
///
/// As in Lua, slow sources (git, the orca CLI, a session's context, vercel) refresh in the background on their own
/// clocks — faster for the app open on the knob — and `status()` only reads the caches. The apps live in the
/// FeedsApps*.swift files as extensions; this file holds the shared state, the cache and the two entry points.
actor FeedsCenter {
    static let shared = FeedsCenter()

    enum C {
        static let working = 0x4CC3FF, attention = 0xFF7A1A, done = 0x3DDC84, idle = 0x5D5B57, red = 0xE5484D
        static let yellow = 0xFFD166, ink = 0xF1EFE9, violet = 0xB48CFF
    }

    static let order = ["queue", "turns", "git", "context", "launch", "digest", "wrap", "hands", "logs", "diff", "deploy", "ask",
                        "shutter", "toggl", "macros"]
    static let models = [("Opus", "claude-opus-5-5"), ("Sonnet", "claude-sonnet-5-5"), ("Haiku", "claude-haiku-5-5")]
    static let armSeconds = 5.0
    static let openSeconds = 120.0  // the knob says "open" on show and every minute while the app stays on screen
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    static let orca = "/opt/homebrew/bin/orca"
    static let git = "/usr/bin/git"
    /// `Clawd --feeds-get` never runs `hs` (the Hands Off details): a comparison must not touch Hammerspoon.
    static let noHammerspoon = CommandLine.arguments.contains("--feeds-get")

    // MARK: state (feeds.lua `S`)

    var lang = "ua"
    var seq = 0
    var notes: [String: (t: String, n: Int)] = [:]
    var alerts: [String: (t: String, n: Int)] = [:]
    var alerted: Set<String> = []
    var open: String?
    var openAt = 0.0
    var arm: (app: String, key: String, at: Double)?
    var asks: [(q: String, a: String, at: String)] = []
    var asking: String?
    var macroResult: [String: Int32] = [:]
    var lastSay: [String: (text: String, at: Double)] = [:]
    var queueKeys: [String: String] = [:]
    var handsMode: String?
    var context: [String: ContextEntry] = [:]
    var contextBusy = false
    var workDirs: [String: String?] = [:]
    var togglToken: String?
    var togglTokenAt = 0.0

    struct ContextEntry: Sendable {
        var at: Double
        var used: JSON?
        var window: JSON?
        var pct: JSON?
        var model: JSON?
    }

    /// What one build reads from outside, taken once before the apps run (Lua reads the same through `ctx`).
    struct Snapshot: Sendable {
        var worktrees: [Worktree] = []
        var prs: [PR] = []
        var events: [JSON] = []
        var day = Day()
        var front: String?
        var workDir: String?
        var nowMs: Double = 0
    }

    var snap = Snapshot()

    // MARK: entry points

    /// GET /api/feeds: {v, feeds: [every app's feed]}.
    func status() async -> JSON {
        await takeSnapshot()
        var out = [JSON]()
        for id in Self.order {
            guard case .object(var feed) = build(id) else { continue }
            feed["a"] = .string(id)
            if let n = notes[id] { feed["m"] = .string(n.t); feed["mt"] = .number(Double(n.n)) }
            if let a = alerts[id] { feed["al"] = .string(a.t); feed["an"] = .number(Double(a.n)) }
            out.append(.object(feed))
        }
        return ["v": .number(Double(Core.PROTOCOL)), "feeds": .array(out)]
    }

    /// cmd "app": a gesture from a feed app. nil = ok, else the problem (also shown on the knob as a note).
    func command(_ message: JSON) async -> String? {
        let app = message["app"]?.string
        let action = message["action"]?.string
        if app == "*" {
            if action == "lang" { lang = message["text"]?.string == "en" ? "en" : "ua" }
            return nil
        }
        guard let app, Self.order.contains(app) else { return "unknown app" }
        if action == "open" {
            open = app
            openAt = now()
            return nil
        }
        await takeSnapshot()
        let problem = await act(app, action, message)
        if let problem { note(app, "✗ " + problem) }
        return problem
    }

    /// Waits until the background work started so far (and any it started in turn) is done. Returns whether there was
    /// any. For `Clawd --feeds-get` only: the route never waits, as in Lua.
    func settle() async -> Bool {
        var any = false
        while let task = tasks.values.first {
            any = true
            await task.value
        }
        return any
    }

    // MARK: dispatch

    private func build(_ id: String) -> JSON {
        switch id {
        case "queue": return buildQueue()
        case "turns": return buildTurns()
        case "git": return buildGit()
        case "context": return buildContext()
        case "launch": return buildLaunch()
        case "digest": return buildDigest()
        case "wrap": return buildWrap()
        case "hands": return buildHands()
        case "logs": return buildLogs()
        case "diff": return buildDiff()
        case "deploy": return buildDeploy()
        case "ask": return buildAsk()
        case "shutter": return buildShutter()
        case "toggl": return buildToggl()
        default: return buildMacros()
        }
    }

    private func act(_ app: String, _ action: String?, _ msg: JSON) async -> String? {
        switch app {
        case "queue": return await actQueue(action, msg)
        case "turns": return await actTurns(action, msg)
        case "git": return await actGit(action, msg)
        case "context": return await actContext(action, msg)
        case "launch": return actLaunch(action, msg)
        case "digest": return await actDigest(action, msg)
        case "wrap": return await actWrap(action, msg)
        case "hands": return actHands(action)
        case "logs": return await actLogs(action, msg)
        case "diff": return await actDiff(action, msg)
        case "deploy": return await actDeploy(action, msg)
        case "ask": return await actAsk(action, msg)
        case "shutter": return await actShutter(action, msg)
        case "toggl": return actToggl(action, msg)
        default: return actMacros(action, msg)
        }
    }

    private func takeSnapshot() async {
        var s = Snapshot()
        s.worktrees = await BridgeState.shared.worktrees
        s.prs = await PRRadar.shared.prs ?? []
        if let data = try? await BridgeState.shared.stateJSON(since: "0"),
           let doc = try? JSONDecoder().decode(JSON.self, from: data) {
            s.events = doc["events"]?.luaItems ?? []
        }
        s.day = Self.readDay()
        // NSWorkspace keeps this current; read off the main thread so `--feeds-get` (main thread waiting) cannot hang.
        s.front = NSWorkspace.shared.frontmostApplication?.localizedName
        s.nowMs = (Date().timeIntervalSince1970 * 1000).rounded(.down)
        // The .work folder first, then one assignment: a second build cannot see a half-taken snapshot.
        s.workDir = await workDir(s.worktrees.first(where: \.active) ?? s.worktrees.first)
        snap = s
        refreshTogglToken()
    }

    /// The day the Lua bridge keeps on disk (it writes it every minute while it polls); the /api/day route reads it too.
    static func readDay() -> Day {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let date = formatter.string(from: Date())
        let url = URL(fileURLWithPath: home + "/.config/orca-deck/day/\(date).json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Day.self, from: $0) } ?? Day(date: date)
    }

    // MARK: helpers (feeds.lua's locals)

    func T(_ en: String, _ ua: String) -> String { lang == "en" ? en : ua }
    var ua: Bool { lang != "en" }
    func now() -> Double { Date().timeIntervalSince1970 }

    func note(_ app: String, _ text: String) {
        seq += 1
        notes[app] = (FeedsCore.clip(text, 120), seq)
        SwiftRoutes.trail("feed \(app): \(FeedsCore.clip(text, 60)) [swift]")
    }

    /// An alert the knob shows as a banner with a buzz, once per `key`.
    func alert(_ app: String, _ key: String, _ text: String) {
        guard !alerted.contains(key) else { return }
        alerted.insert(key)
        seq += 1
        alerts[app] = (FeedsCore.clip(text, 80), seq)
        SwiftRoutes.trail("feed alert \(app): \(FeedsCore.clip(text, 60)) [swift]")
    }

    func isOpen(_ app: String) -> Bool { open == app && now() - openAt < Self.openSeconds }
    func every(_ app: String, _ fast: Double, _ slow: Double) -> Double { isOpen(app) ? fast : slow }

    /// A deliberate second tap within armSeconds does the act; the first arms it and says so.
    func armed(_ app: String, _ key: String, _ what: String) -> Bool {
        if let arm, arm.app == app, arm.key == key, now() - arm.at < Self.armSeconds {
            self.arm = nil
            return true
        }
        arm = (app, key, now())
        note(app, T("again to ", "ще раз — ") + what)
        return false
    }

    func item(_ key: String, _ t: String?, _ d: String?, _ color: Int? = nil, _ badge: String? = nil) -> JSON {
        var o: [String: JSON] = ["k": .string(key), "t": .string(FeedsCore.clip(t ?? "", FeedsCore.TITLE_MAX)),
                                 "d": .string(FeedsCore.clip(d ?? "", FeedsCore.DETAIL_MAX)), "c": .number(Double(color ?? C.idle))]
        if let badge { o["b"] = .string(FeedsCore.clip(badge, 12)) }
        return .object(o)
    }

    func page(_ n: String, _ items: [JSON], hd: Int? = nil, tp: Int? = nil, e: String? = nil, ht: String? = nil,
              to: String? = nil, last: Int? = nil) -> JSON {
        var o: [String: JSON] = ["n": .string(n), "i": .array(items)]
        if let hd { o["hd"] = .number(Double(hd)) }
        if let tp { o["tp"] = .number(Double(tp)) }
        if let e { o["e"] = .string(e) }
        if let ht { o["ht"] = .string(ht) }
        if let to { o["to"] = .string(to) }
        if let last { o["last"] = .number(Double(last)) }
        return .object(o)
    }

    func feed(_ h: String, _ s: String, _ pages: [JSON], bd: Int? = nil, bc: Int? = nil) -> JSON {
        var o: [String: JSON] = ["h": .string(h), "s": .string(s), "pg": .array(pages)]
        if let bd { o["bd"] = .number(Double(bd)) }
        if let bc { o["bc"] = .number(Double(bc)) }
        return .object(o)
    }

    // MARK: Orca's state

    var worktrees: [Worktree] { snap.worktrees }

    func active() -> Worktree? { worktrees.first(where: \.active) ?? worktrees.first }
    func activeIndex() -> Int? { worktrees.firstIndex(where: \.active) ?? (worktrees.isEmpty ? nil : 0) }
    func byId(_ id: String?) -> Worktree? { worktrees.first { $0.id == id && id != nil } }
    func title(_ w: Worktree?) -> String { w.flatMap { $0.repo ?? $0.name } ?? "?" }
    func meta(_ w: Worktree?) -> String {
        guard let w else { return "" }
        return w.branch != "" ? w.branch : (w.name ?? "")
    }
    func agentOf(_ id: String?) -> (Agent, Worktree)? {
        for w in worktrees { for a in w.agents where a.id == id { return (a, w) } }
        return nil
    }
    /// The chat agent that takes a prompt for worktree `w`: the knob's own target when it is in `w`, else its first.
    func chatOf(_ w: Worktree?, _ prefer: String? = nil) -> Agent? {
        guard let w else { return nil }
        var first: Agent?
        for a in w.agents where a.chat {
            if a.id == prefer { return a }
            first = first ?? a
        }
        return first
    }

    /// A repeat of the same text to the same agent within 15 s is a second press while the note was on its way: it is
    /// not sent again. The send itself is the bridge's `say` (CommandCenter): its progress shows in /api/agent.
    func sayTo(_ agent: Agent?, _ text: String) async -> String? {
        guard let agent else { return T("no Claude chat there", "там немає чату Claude") }
        if let last = lastSay[agent.id], last.text == text, now() - last.at < 15 { return T("already sent", "вже надіслано") }
        guard let ack = await CommandCenter.shared.run(["cmd": "say", "id": .string(agent.id), "text": .string(text)], via: "feeds")
        else { return "say is not available" }
        let problem = ack["ok"].isTrue ? nil : (ack["note"]?.string ?? "say failed")
        if problem == nil { lastSay[agent.id] = (text, now()) }
        return problem
    }

    /// The bridge's `go` (CommandCenter): the worktree, or straight to the agent's pane.
    func go(_ id: String?, _ pane: String? = nil) async -> String? {
        var message: [String: JSON] = ["cmd": "go"]
        if let id { message["id"] = .string(id) }
        if let pane { message["pane"] = .string(pane) }
        guard let ack = await CommandCenter.shared.run(.object(message), via: "feeds") else { return "go is not available" }
        return ack["ok"].isTrue ? nil : (ack["note"]?.string ?? "go failed")
    }

    func exists(_ path: String?) -> Bool { path.map { FileManager.default.fileExists(atPath: $0) } ?? false }

    static func readFile(_ path: String) -> String? {
        (try? Data(contentsOf: URL(fileURLWithPath: path))).map { String(decoding: $0, as: UTF8.self) }
    }

    static func writeFile(_ path: String, _ text: String) -> Bool {
        (try? Data(text.utf8).write(to: URL(fileURLWithPath: path))) != nil
    }

    static func stamp(_ format: String = "HH:mm") -> String {
        let f = DateFormatter()
        f.dateFormat = format
        return f.string(from: Date())
    }

    /// The .work folder of a worktree: its own (when it has a todo.md), else the main repo's; remembered per path.
    func workDir(_ w: Worktree?) async -> String? {
        guard let path = FeedsCore.pathOf(w?.id) else { return nil }
        if let known = workDirs[path] { return known }
        var dir: String? = path + "/.work"
        if !exists(path + "/.work/todo.md") {
            let result = await FeedsShell.run(Self.git, ["-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir"],
                                              timeout: 10)
            let root = FeedsCore.repoRootOf(result.out)
            dir = root.flatMap { exists($0 + "/.work") ? $0 + "/.work" : nil } ?? (exists(dir) ? dir : nil)
        }
        workDirs[path] = .some(dir)
        return dir
    }

    // MARK: background work and the cache

    struct CacheEntry {
        var value: (any Sendable)?
        var at: Double?
        var busy = false
    }

    var caches: [String: CacheEntry] = [:]
    var tasks: [Int: Task<Void, Never>] = [:]
    var taskSeq = 0

    /// Runs `work` in the background, tracked so `settle()` can wait for it.
    func background(_ work: @escaping @Sendable () async -> Void) {
        taskSeq += 1
        let id = taskSeq
        tasks[id] = Task {
            await work()
            self.taskDone(id)  // this Task runs on the actor
        }
    }

    private func taskDone(_ id: Int) { tasks[id] = nil }

    /// The cache `key`, refreshed by `fn` when older than `seconds`; returns what it holds now. A nil result keeps the
    /// old value (feeds.lua `cached`); the refresh time is set when it finishes.
    func cached<T: Sendable>(_ key: String, _ seconds: Double, _ fn: @escaping @Sendable () async -> T?) -> T? {
        var c = caches[key] ?? CacheEntry()
        if !c.busy && (c.at == nil || now() - (c.at ?? 0) >= seconds) {
            c.busy = true
            caches[key] = c
            background {
                let value = await fn()
                await self.finishCache(key, value.map { $0 as any Sendable })
            }
        }
        return caches[key]?.value as? T
    }

    private func finishCache(_ key: String, _ value: (any Sendable)?) {
        var c = caches[key] ?? CacheEntry()
        c.busy = false
        c.at = now()
        if let value { c.value = value }
        caches[key] = c
    }

    func drop(_ key: String) { caches[key]?.at = nil }

    /// Repolls Orca after `seconds` (Lua `ctx.later(…, ctx.poll)`).
    func repoll(after seconds: Double) {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            await BridgeState.shared.poll()
        }
    }

    @MainActor static func openURL(_ text: String) {
        if let url = URL(string: text) { NSWorkspace.shared.open(url) }
    }
}
