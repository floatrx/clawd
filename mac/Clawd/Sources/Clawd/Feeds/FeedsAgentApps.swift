import ClawdCore
import Foundation

// Apps 1–5 of feeds.lua: Queue, Turns, Git Pulse, Context, Launcher.
extension FeedsCenter {
    // MARK: 1. Queue — the active worktree's todo.md / backlog.md; a tap hands the item to the agent on screen.

    static let queueFiles = [("todo", "todo.md"), ("backlog", "backlog.md")]

    func buildQueue() -> JSON {
        let w = active()
        let dir = snap.workDir
        var pages = [JSON](), open = 0
        queueKeys = [:]
        for (p, f) in Self.queueFiles.enumerated() {
            var items = [JSON]()
            let list = dir.map { FeedsCore.todoItems(Self.readFile($0 + "/" + f.1)) } ?? []
            for it in list {
                let key = f.1 + "|\(it.line)"
                queueKeys[key] = it.title
                items.append(item(key, it.title, it.given.map { T("given ", "віддано ") + $0 } ?? it.detail,
                                  it.given != nil ? C.working : C.idle, it.given != nil ? "↗" : nil))
            }
            if p == 0 { open = items.count }
            let agent = chatOf(w)
            pages.append(page(f.0 + " · \(items.count)", items, hd: 1, tp: 1,
                              e: dir != nil ? T("nothing open in ", "нічого відкритого в ") + f.1 : T("no .work/todo.md here", "тут немає .work/todo.md"),
                              ht: T("tap: give · hold: add", "тап: віддати · утримай: +"),
                              to: agent != nil ? "→ " + title(w) : T("no chat here", "тут немає чату")))
        }
        return feed(title(w), open > 0 ? "\(open)" + T(" open", " у черзі") : T("todo.md", "todo.md"), pages)
    }

    func actQueue(_ action: String?, _ msg: JSON) async -> String? {
        let w = active()
        guard let dir = snap.workDir else { return T("no .work here", "тут немає .work") }
        if action == "dictate" {
            let path = dir + "/todo.md"
            let (text, why) = FeedsCore.appendItem(Self.readFile(path) ?? "# Todo\n", msg["text"]?.string ?? "")
            guard let text else { return why }
            if !Self.writeFile(path, text) { return "cannot write todo.md" }
            note("queue", "+ " + (msg["text"]?.string ?? ""))
            return nil
        }
        guard action == "tap" else { return nil }
        let key = FeedsCore.text(msg["key"]) ?? ""
        guard let (file, line) = FeedsCore.splitKey(key), let itemTitle = queueKeys[key] else { return T("the list changed", "список змінився") }
        let agent = chatOf(w, msg["agent"]?.string)
        if let problem = await sayTo(agent, T("Take this on: ", "Візьми в роботу: ") + itemTitle) { return problem }
        let path = dir + "/" + file
        if let marked = FeedsCore.markGiven(Self.readFile(path) ?? "", Int(line), itemTitle, Self.stamp()).text {
            _ = Self.writeFile(path, marked)
        }
        note("queue", "✓ " + itemTitle + " → " + title(w))
        return nil
    }

    // MARK: 2. Turns — the agents that work right now, the longest first; tap: go there, hold twice: stop the turn.

    func buildTurns() -> JSON {
        var list = [(a: Agent, w: Worktree, m: Int)]()
        for w in worktrees {
            for a in w.agents where a.bucket == "working" {
                list.append((a, w, FeedsCore.minutes(a.since.luaNumber, snap.nowMs)))
            }
        }
        Lua.sort(&list) { $0.m > $1.m }
        var items = [JSON]()
        for e in list {
            if e.m >= 30 {
                alert("turns", "long:" + e.a.id + ":" + (FeedsCore.text(e.a.since) ?? "nil"), title(e.w) + T(": working 30 min", ": працює вже 30 хв"))
            }
            let what = (e.a.tool ?? "") != "" ? e.a.tool! : e.a.prompt
            items.append(item(e.a.id, title(e.w), meta(e.w) + (what != "" ? " · " + what : ""),
                              e.m >= 30 ? C.attention : e.m >= 10 ? C.yellow : C.working, FeedsCore.duration(e.m, ua)))
        }
        let longest = list.first.map { FeedsCore.duration($0.m, ua) } ?? ""
        let long = list.filter { $0.m >= 30 }.count
        return feed(T("working now", "зараз працюють"),
                    list.isEmpty ? T("nobody works", "ніхто не працює") : "\(list.count)" + T(" working · ", " працює · ") + longest,
                    [page(T("turns", "ходи") + " · \(list.count)", items, hd: 2, tp: 1, e: T("nobody is working", "ніхто не працює"),
                          ht: T("tap: go · hold ×2: stop", "тап: туди · утримай ×2: стоп"))],
                    bd: long, bc: C.attention)
    }

    func actTurns(_ action: String?, _ msg: JSON) async -> String? {
        guard let (agent, w) = agentOf(msg["key"]?.string) else { return T("it finished", "вже завершив") }
        if action == "tap" {
            note("turns", "→ " + title(w))
            return await go(w.id, agent.id)
        }
        if action == "hold" {
            guard let session = Core.sessionIdOf(agent.id) else {
                return T("only chat turns can be stopped here", "зупинити можна лише чат")
            }
            guard armed("turns", agent.id, T("stop ", "зупинити ") + title(w)) else { return nil }
            let name = title(w)
            background {
                let problem: String?
                do { _ = try await OrcaAgent(sessionId: session).stop(); problem = nil } catch { problem = "\(error)" }
                await self.stopped(name, problem)
                await BridgeState.shared.poll()
            }
        }
        return nil
    }

    private func stopped(_ name: String, _ problem: String?) {
        note("turns", problem == nil ? "■ " + T("stopped ", "зупинено ") + name : T("stop failed: ", "не зупинився: ") + (problem ?? ""))
    }

    // MARK: 3. Git Pulse — every worktree's branch, dirty files and ahead / behind; tap: the right prompt for its state.

    func gitStates() -> [String: FeedsCore.GitStatus] {
        var paths = [(path: String, id: String)](), seen = Set<String>()
        for w in worktrees {
            if let p = FeedsCore.pathOf(w.id), let id = w.id, !seen.contains(p) {
                seen.insert(p)
                paths.append((p, id))
            }
        }
        let list = paths
        return cached("git", every("git", 15, every("wrap", 15, 60))) { () async -> [String: FeedsCore.GitStatus]? in
            var out = [String: FeedsCore.GitStatus]()
            for entry in list {
                let result = await FeedsShell.run(Self.git, ["-C", entry.path, "status", "--porcelain=v2", "--branch"], timeout: 30)
                if result.code == 0 { out[entry.id] = FeedsCore.gitStatusOf(result.out) }
            }
            return out
        } ?? [:]
    }

    func gitLine(_ s: FeedsCore.GitStatus) -> String {
        var parts = [String]()
        if s.dirty > 0 { parts.append("\(s.dirty)" + T(" changed", " змін")) }
        if s.ahead > 0 { parts.append("↑\(s.ahead)") }
        if s.behind > 0 { parts.append("↓\(s.behind)") }
        if s.upstream == nil { parts.append(T("no upstream", "без upstream")) }
        return parts.isEmpty ? T("clean", "чисто") : parts.joined(separator: " · ")
    }

    func gitPrompt(_ s: FeedsCore.GitStatus) -> String {
        if s.dirty > 0 {
            return T("Prepare a commit of the current changes: show me the summary and wait for my ok.",
                     "Підготуй коміт поточних змін: покажи summary і чекай мого ок.")
        }
        if s.ahead > 0 { return T("Push the current branch.", "Запуш поточну гілку.") }
        if s.behind > 0 { return "/actualize-branch" }
        return T("What is next in .work/todo.md?", "Що далі в .work/todo.md?")
    }

    func buildGit() -> JSON {
        let states = gitStates()
        var items = [(rank: Int, item: JSON)](), dirty = 0
        for w in worktrees {
            guard let id = w.id, let s = states[id] else { continue }
            if s.dirty > 0 || s.ahead > 0 { dirty += 1 }
            let rank = (s.dirty > 0 ? 3 : s.ahead > 0 ? 2 : s.behind > 0 ? 1 : 0) * 1000 - items.count  // work first, Orca's order inside
            items.append((rank, item(id, title(w), (s.branch != "" ? s.branch : meta(w)) + " · " + gitLine(s),
                                     s.dirty > 0 ? C.attention : s.ahead > 0 ? C.yellow : s.behind > 0 ? C.working : C.done,
                                     s.dirty > 0 ? "●\(s.dirty)" : s.ahead > 0 ? "↑\(s.ahead)" : s.behind > 0 ? "↓\(s.behind)" : "✓")))
        }
        Lua.sort(&items) { $0.rank > $1.rank }
        return feed(T("branches", "гілки"),
                    dirty > 0 ? "\(dirty)" + T(" need a push / commit", " чекають коміт / пуш") : T("all clean", "все чисто"),
                    [page(T("worktrees", "воркрі") + " · \(items.count)", items.map(\.item), hd: 2, tp: 1, e: T("reading git…", "читаю git…"),
                          ht: T("tap: prompt · hold: go", "тап: промпт · утримай: туди"))])
    }

    func actGit(_ action: String?, _ msg: JSON) async -> String? {
        guard let w = byId(msg["key"]?.string) else { return T("gone", "зник") }
        if action == "hold" { return await go(w.id) }
        guard action == "tap" else { return nil }
        guard let id = w.id, let s = gitStates()[id] else { return T("not read yet", "ще не прочитано") }
        let text = gitPrompt(s)
        if let problem = await sayTo(chatOf(w, msg["agent"]?.string), text) { return problem }
        drop("git")
        note("git", "✓ " + title(w) + ": " + text)
        return nil
    }

    // MARK: 4. Context — how full each chat session's context window is (agentSession.history → contextUsage).

    func refreshContext() {
        guard !contextBusy else { return }
        let interval = every("context", 20, 90)
        var queue = [(id: String, session: String)]()
        for w in worktrees {
            for a in w.agents where a.chat {
                guard let session = Core.sessionIdOf(a.id) else { continue }
                if let c = context[a.id], now() - c.at < interval { continue }
                queue.append((a.id, session))
            }
        }
        guard !queue.isEmpty else { return }
        contextBusy = true
        let pass = Array(queue.prefix(4))  // four reads per pass at most
        background {
            for entry in pass {
                let result = try? await OrcaAgent(sessionId: entry.session).context()
                await self.storeContext(entry.id, result)
            }
            await self.contextDone()
        }
    }

    private func storeContext(_ id: String, _ result: JSON?) {
        context[id] = ContextEntry(at: now(), used: result?["used"], window: result?["window"], pct: result?["percentage"],
                                   model: result?["model"])
    }

    private func contextDone() { contextBusy = false }

    func buildContext() -> JSON {
        refreshContext()
        var items = [JSON](), worst: Double = -1
        for w in worktrees {
            for a in w.agents where a.chat {
                let c = context[a.id]
                let pct = c?.pct.luaNumber
                if let pct, pct > worst { worst = pct }
                let pctText = pct.map(FeedsCore.numberText)
                if let pct, pct >= 85 { alert("context", "full:" + a.id, title(w) + T(": context ", ": контекст ") + pctText! + "%") }
                var model = FeedsCore.text(c?.model) ?? ""
                if model.hasPrefix("claude-") { model.removeFirst(7) }
                let detail = c?.used != nil
                    ? FeedsCore.tokens(c?.used) + " / " + FeedsCore.tokens(c?.window) + (model != "" ? " · " + model : "")
                    : T("reading…", "читаю…")
                let color = pct == nil ? C.idle : pct! >= 80 ? C.red : pct! >= 60 ? C.attention : pct! >= 40 ? C.yellow : C.done
                items.append(item(a.id, title(w), detail, color, pctText.map { $0 + "%" } ?? "…"))
            }
        }
        func rank(_ x: JSON) -> Double { FeedsCore.firstNumber(x["b"]?.string) ?? -1 }
        Lua.sort(&items) { rank($0) > rank($1) }
        let full = items.filter { (FeedsCore.firstNumber($0["b"]?.string) ?? 0) >= 80 }.count
        return feed(T("context", "контекст"),
                    worst >= 0 ? T("fullest ", "найповніший ") + FeedsCore.numberText(worst) + "%" : T("chat sessions", "чат-сесії"),
                    [page(T("sessions", "сесії") + " · \(items.count)", items, hd: 2, tp: 1, e: T("no chat sessions", "немає чат-сесій"),
                          ht: T("tap: go · hold: summary", "тап: туди · утримай: підсумок"))],
                    bd: full, bc: C.red)
    }

    func actContext(_ action: String?, _ msg: JSON) async -> String? {
        guard let (agent, w) = agentOf(msg["key"]?.string) else { return T("gone", "зникла") }
        if action == "tap" { return await go(w.id, agent.id) }
        if action == "hold" {
            let problem = await sayTo(agent, T("Summarise the state into .work/pause.md so we can continue in a fresh session.",
                                               "Підсумуй стан у .work/pause.md, далі продовжимо в новій сесії."))
            if problem == nil { note("context", "✓ " + title(w) + T(": summary asked", ": попросив підсумок")) }
            return problem
        }
        return nil
    }

    // MARK: 5. Launcher — a new Claude chat in a repo, one page per model; tap twice: launch with the default prompt.

    struct Repo: Sendable {
        var path: String
        var name: String?
    }

    func repos() -> [Repo] {
        cached("repos", 600) { () async -> [Repo]? in
            let result = await FeedsShell.run(Self.orca, ["repo", "list", "--json"], timeout: 30)
            let doc = try? JSONDecoder().decode(JSON.self, from: Data(result.out.utf8))
            var list = [Repo]()
            for r in doc?["result"]?["repos"]?.luaItems ?? [] {
                if let path = r["path"]?.string, r["kind"]?.string == "git" {
                    list.append(Repo(path: path, name: r["displayName"]?.string ?? FeedsCore.lastComponent(path)))
                }
            }
            return result.code == 0 ? list : nil
        } ?? []
    }

    func launch(_ path: String, _ model: String, _ prompt: String, _ label: String) {
        background {
            let result = await FeedsShell.run(Self.orca, ["agent", "launch", "--agent", "claude", "--worktree", "path:" + path,
                                                          "--surface", "chat", "--model", model, "--prompt", prompt, "--json"],
                                              timeout: 120)
            let ok = result.code == 0 && result.out.range(of: #""ok":\s*true"#, options: .regularExpression) != nil
            await self.launched(ok, label, result.code)
        }
    }

    private func launched(_ ok: Bool, _ label: String, _ code: Int32) {
        note("launch", ok ? "▶ " + label : T("launch failed", "не запустився") + " (\(code))")
        repoll(after: 1.5)
    }

    func buildLaunch() -> JSON {
        let list = repos()
        // The repos in use first (a live worktree in Orca, the active one on top), then the rest; 15 at most.
        let current = activeIndex()
        var rank = [String: Int]()
        for (index, w) in worktrees.enumerated() {
            let n = index + 1
            for r in list {
                let p = FeedsCore.pathOf(w.id) ?? ""
                if (r.name == w.repo || p.hasPrefix(r.path)) && rank[r.path] == nil { rank[r.path] = (index == current ? 1000 : 500) - n }
            }
        }
        var sorted = list.enumerated().map { (r: $0.element, k: rank[$0.element.path] ?? -($0.offset + 1)) }
        Lua.sort(&sorted) { $0.k > $1.k }
        var pages = [JSON]()
        for m in Self.models {
            let items = sorted.prefix(15).map { e in item(e.r.path, e.r.name, FeedsCore.parentName(e.r.path) ?? "", C.violet) }
            pages.append(page(m.0, items, hd: 1, tp: 1, e: T("reading repos…", "читаю репо…"),
                              ht: T("tap ×2: start · hold: prompt", "тап ×2: старт · утримай: промпт")))
        }
        return feed(T("new agent", "новий агент"), "\(list.count)" + T(" repos", " репо"), pages)
    }

    func actLaunch(_ action: String?, _ msg: JSON) -> String? {
        let model = Self.models[(FeedsCore.luaIndex((msg["page"].luaNumber ?? 0) + 1, Self.models.count) ?? 1) - 1]
        let path = FeedsCore.text(msg["key"]) ?? ""
        guard exists(path), !path.isEmpty else { return T("pick a repo", "вибери репо") }
        let name = FeedsCore.lastComponent(path) ?? ""
        if action == "tap" {
            guard armed("launch", path + model.1, T("start ", "запустити ") + model.0 + " · " + name) else { return nil }
            launch(path, model.1, T("Continue from .work/todo.md.", "Продовжуй з .work/todo.md."), model.0 + " · " + name)
        } else if action == "dictate", let text = msg["text"]?.string, !text.isEmpty {
            launch(path, model.1, text, model.0 + " · " + name)
        }
        return nil
    }
}
