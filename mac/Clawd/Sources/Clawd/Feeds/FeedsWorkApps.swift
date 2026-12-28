import AppKit
import ClawdCore
import Foundation

// Apps 6–10 of feeds.lua: Digest, Wrap-up, Hands Off, Log Tail, Diff.
extension FeedsCenter {
    // MARK: 6. Digest — today so far: per worktree how long agents worked and waited, the dones, today's commits, PRs.

    struct Commits: Sendable {
        var w: Worktree
        var n: Int
        var last: String
    }

    func commitsToday() -> [Commits] {
        var paths = [(path: String, w: Worktree)](), seen = Set<String>()
        for w in worktrees {
            if let p = FeedsCore.pathOf(w.id), !seen.contains(p) {
                seen.insert(p)
                paths.append((p, w))
            }
        }
        let list = paths
        return cached("commits", every("digest", 60, 600)) { () async -> [Commits]? in
            var out = [Commits]()
            for entry in list {
                let result = await FeedsShell.run(Self.git, ["-C", entry.path, "log", "--since=midnight", "--no-merges", "--format=%s"],
                                                  timeout: 30)
                let subjects = result.out.split(separator: "\n").map(String.init)
                if result.code == 0, let first = subjects.first { out.append(Commits(w: entry.w, n: subjects.count, last: first)) }
            }
            return out
        } ?? []
    }

    func buildDigest() -> JSON {
        var dones = [String: Int]()
        for e in snap.events where e["kind"]?.string == "done" {
            if let id = e["worktreeId"]?.string { dones[id, default: 0] += 1 }
        }
        // Lua walks the rows with pairs() (no order) before its sort; here they go in id order, so equal minutes
        // keep a stable order instead of a random one.
        var rows = [(id: String, row: DayRow, worked: Int, waited: Int)]()
        for id in snap.day.rows.keys.sorted() {
            let row = snap.day.rows[id]!
            var worked = 0, waited = 0
            for span in row.spans {
                let m = span.to - span.from + 1
                if span.kind == "a" { waited += m } else { worked += m }
            }
            rows.append((id, row, worked, waited))
        }
        Lua.sort(&rows) { $0.worked > $1.worked }
        var items = [JSON](), total = 0
        for r in rows {
            total += r.worked
            var d = T("worked ", "працював ") + FeedsCore.duration(r.worked, ua)
            if r.waited > 0 { d += T(" · waited ", " · чекав ") + FeedsCore.duration(r.waited, ua) }
            if let n = dones[r.id] { d += " · \(n)" + T(" done", " готово") }
            let w = byId(r.id)
            items.append(item("w:" + r.id, w != nil ? title(w) : (r.row.name ?? "?"), (r.row.branch ?? "") + " · " + d,
                              r.waited > 0 ? C.attention : C.working, FeedsCore.duration(r.worked, ua)))
        }
        var commits = [(n: Int, item: JSON)](), ncommits = 0
        for c in commitsToday() {
            ncommits += c.n
            commits.append((c.n, item("w:" + (c.w.id ?? ""), title(c.w), c.last, C.done, "\(c.n)")))
        }
        Lua.sort(&commits) { $0.n > $1.n }
        var prs = [JSON]()
        for pr in snap.prs {
            let bad = pr.checks == "fail" || pr.review == "changes"
            if bad || pr.review == "approved" || !pr.mine {
                let why = !pr.mine ? T("review requested", "просять рев’ю")
                    : pr.checks == "fail" ? T("checks failed", "чеки впали")
                    : pr.review == "changes" ? T("changes asked", "просять зміни") : T("approved", "схвалено")
                prs.append(item("p:" + pr.key, pr.title, pr.key + " · " + why, bad ? C.red : !pr.mine ? C.yellow : C.done))
            }
        }
        let reviews = snap.prs.filter { !$0.mine }.count
        return feed(T("today", "сьогодні"),
                    FeedsCore.duration(total, ua) + T(" of agent work · ", " роботи агентів · ") + "\(ncommits)" + T(" commits", " комітів"),
                    [page(T("agents", "агенти") + " · \(items.count)", items, tp: 1, e: T("a quiet day so far", "поки тихий день"),
                          ht: T("tap: go", "тап: перейти")),
                     page(T("commits", "коміти") + " · \(ncommits)", commits.map(\.item), tp: 1, e: T("no commits today", "сьогодні без комітів"),
                          ht: T("tap: go", "тап: перейти")),
                     page("PR · \(prs.count)", prs, tp: 1, e: T("no PR news", "PR без новин"), ht: T("tap: open", "тап: відкрити"))],
                    bd: reviews, bc: C.yellow)
    }

    func actDigest(_ action: String?, _ msg: JSON) async -> String? {
        guard action == "tap" else { return nil }
        let key = FeedsCore.text(msg["key"]) ?? ""
        if key.hasPrefix("w:") {
            let id = String(key.dropFirst(2))
            guard byId(id) != nil else { return T("that worktree is gone", "цього воркрі вже немає") }
            return await go(id)
        }
        for pr in snap.prs where "p:" + pr.key == key {
            if let url = pr.url {
                await MainActor.run { Self.openURL(url) }
                return nil
            }
        }
        return T("gone", "зник")
    }

    // MARK: 7. Wrap-up — the end-of-day checklist: agents still working, uncommitted and unpushed work.

    func buildWrap() -> JSON {
        let states = gitStates()
        var items = [JSON]()
        for w in worktrees {
            for a in w.agents where a.bucket == "working" || a.bucket == "attention" {
                let working = a.bucket == "working"
                items.append(item("a:" + a.id, title(w), working ? T("still working", "ще працює") : T("waits for you", "чекає на тебе"),
                                  working ? C.working : C.attention, a.chat ? T("pause", "пауза") : nil))
            }
            if let id = w.id, let s = states[id], s.dirty > 0 || s.ahead > 0 {
                items.append(item("g:" + id, title(w), meta(w) + " · " + gitLine(s), s.dirty > 0 ? C.attention : C.yellow,
                                  s.dirty > 0 ? "●\(s.dirty)" : "↑\(s.ahead)"))
            }
        }
        return feed(T("end of day", "кінець дня"),
                    items.isEmpty ? T("all closed", "все закрито") : "\(items.count)" + T(" to close", " закрити"),
                    [page(T("checklist", "чекліст") + " · \(items.count)", items, tp: 1,
                          e: T("all clean — have a good evening ✓", "все чисто — гарного вечора ✓"),
                          ht: T("tap: pause / commit", "тап: пауза / коміт"))])
    }

    func actWrap(_ action: String?, _ msg: JSON) async -> String? {
        guard action == "tap" else { return nil }
        let key = FeedsCore.text(msg["key"]) ?? ""
        if key.hasPrefix("a:") {
            guard let (agent, w) = agentOf(String(key.dropFirst(2))) else { return T("gone", "зник") }
            let problem = await sayTo(agent.chat ? agent : nil, T("pause", "пауза"))
            if problem == nil { note("wrap", "■ " + title(w)) }
            return problem
        }
        let w = byId(String(key.dropFirst(2)))
        guard let w, let id = w.id, let s = gitStates()[id] else { return T("gone", "зник") }
        let problem = await sayTo(chatOf(w, msg["agent"]?.string), gitPrompt(s))
        if problem == nil {
            note("wrap", "✓ " + title(w))
            drop("git")
        }
        return problem
    }

    // MARK: 8. Hands Off — the claudeControl lock (~/.hammerspoon/claude_control.lua): who drives the Mac; tap: take it back.

    static let handsStateFile = home + "/.claude/hooks/claude-control.state"
    static let hs = "/opt/homebrew/bin/hs"

    /// The lock's mode: claude_control.lua mirrors it into a state file on every change, so it is read without asking
    /// Hammerspoon. No file = claudeControl was never loaded ("none", as Lua's missing global).
    func handsFileMode() -> String {
        guard let text = Self.readFile(Self.handsStateFile) else { return "none" }
        let mode = FeedsCore.trim(text)
        return mode.isEmpty ? "none" : mode
    }

    /// claudeControl.info() (reason, step, seconds) — only Hammerspoon holds it, so it is asked over `hs -c`, and only
    /// while the file says the lock is taken; refreshed every 5 s at most.
    func handsInfo(_ fileMode: String) -> JSON? {
        guard fileMode == "active" || fileMode == "interrupted", !Self.noHammerspoon else { return nil }
        return cached("hands:info", 5) { () async -> JSON? in
            let result = await FeedsShell.run(Self.hs, ["-c", "return hs.json.encode(claudeControl.info())"], timeout: 6)
            guard result.code == 0, let doc = try? JSONDecoder().decode(JSON.self, from: Data(result.out.utf8)), doc.isTable else {
                return nil
            }
            return doc
        }
    }

    func handsState() -> (mode: String, info: JSON) {
        let fileMode = handsFileMode()
        let info = handsInfo(fileMode) ?? [:]
        // Hammerspoon's own answer wins over the file (a reload resets the lock without rewriting the file).
        return (info["mode"]?.string ?? fileMode, info)
    }

    func buildHands() -> JSON {
        let (mode, info) = handsState()
        let reason = info["reason"]?.string, step = info["step"]?.string
        // One alert per take-over: the transition into "active".
        if mode == "active" && handsMode != "active" {
            alerted.remove("hands")
            alert("hands", "hands", T("Claude drives the Mac", "Claude керує Маком") + ((reason ?? "") != "" ? ": " + reason! : ""))
        }
        handsMode = mode
        let i: JSON
        if mode == "active" {
            let seconds = info["seconds"].luaNumber.flatMap { Int(exactly: $0.rounded(.down)) }
            let badge = seconds.map { $0 < 60 ? "\($0)" + T(" s", " с") : FeedsCore.duration($0 / 60, ua) }
            i = item("cc", T("Claude drives the Mac", "Claude керує Маком"), (reason ?? "") + ((step ?? "") != "" ? " · " + step! : ""),
                     C.red, badge)
        } else if mode == "interrupted" {
            i = item("cc", T("Interrupted — yours", "Перервано — твій"), step ?? "", C.attention)
        } else if mode == "none" {
            i = item("cc", T("claudeControl not loaded", "claudeControl не завантажено"), "", C.idle)
        } else {
            i = item("cc", T("The Mac is yours", "Мак вільний"), T("nobody drives it", "ніхто не керує"), C.done)
        }
        return feed(T("hands off", "руки геть"),
                    mode == "active" ? T("Claude drives!", "Claude керує!") : mode == "interrupted" ? T("interrupted", "перервано") : T("the Mac is yours", "Мак вільний"),
                    [page(T("the Mac", "Мак"), [i], tp: 1, ht: mode == "active" ? T("tap: take it back", "тап: забрати керування") : "")],
                    bd: mode == "active" ? 1 : 0, bc: C.red)
    }

    func actHands(_ action: String?) -> String? {
        let (mode, _) = handsState()
        guard action == "tap", mode != "none" else { return nil }
        guard mode == "active" else { return T("nothing to take back", "нема чого забирати") }
        let why = T("taken back from the knob", "забрав керування з шайби").replacingOccurrences(of: "\"", with: "")
        background {
            _ = await FeedsShell.run(Self.hs, ["-c", "claudeControl.interrupt(\"\(why)\")"], timeout: 6)
            await self.drop("hands:info")
        }
        note("hands", T("taken back — the Mac is yours", "керування твоє"))
        return nil
    }

    // MARK: 9. Log Tail — the last lines of the open terminals (the active worktree first); hold: hand a line to the agent.

    /// The open terminals and their last lines, read in one pass: a handle from `terminal list` goes stale at the next
    /// list, so the reads use the list they came with.
    func terminals() -> [JSON] {
        let here = active()?.id
        return cached("terms", every("logs", 8, 600)) { () async -> [JSON]? in
            let result = await FeedsShell.run(Self.orca, ["terminal", "list", "--json"], timeout: 30)
            let doc = result.code == 0 ? try? JSONDecoder().decode(JSON.self, from: Data(result.out.utf8)) : nil
            var list = (doc?["result"]?["terminals"]?.luaItems ?? []).filter { $0["connected"].isTruthy }
            Lua.sort(&list) { x, y in
                let xh = x["worktreeId"]?.string == here && here != nil, yh = y["worktreeId"]?.string == here && here != nil
                if xh != yh { return xh }
                return (x["lastOutputAt"].luaNumber ?? 0) > (y["lastOutputAt"].luaNumber ?? 0)
            }
            if list.count > 5 { list = Array(list.prefix(5)) }
            for k in list.indices {
                guard let handle = FeedsCore.text(list[k]["handle"]) else { continue }
                let read = await FeedsShell.run(Self.orca, ["terminal", "read", "--terminal", handle, "--limit", "40", "--json"], timeout: 30)
                let answer = read.code == 0 ? try? JSONDecoder().decode(JSON.self, from: Data(read.out.utf8)) : nil
                if case .object(var t) = list[k] {
                    t["tail"] = answer?["result"]?["terminal"]?["tail"]
                    list[k] = .object(t)
                }
            }
            return list
        } ?? []
    }

    func lineColor(_ line: String) -> Int {
        let l = FeedsCore.lower(line)
        if l.contains("error") || l.contains("failed") || l.contains("exception") || l.contains("✗")
            || l.range(of: "exit code [1-9]", options: .regularExpression) != nil { return C.red }
        if l.contains("warn") { return C.yellow }
        return C.idle
    }

    func buildLogs() -> JSON {
        let list = terminals()
        var pages = [JSON](), errors = 0
        for (index, t) in list.enumerated() {
            let n = index + 1
            if n > 5 { break }
            var items = [JSON]()
            let lines = t["tail"]?.luaItems ?? []
            let pty = FeedsCore.text(t["ptyId"]) ?? FeedsCore.text(t["handle"]) ?? ""
            if !lines.isEmpty {
                for k in max(1, lines.count - 24)...lines.count {
                    let line = FeedsCore.stripANSI(FeedsCore.text(lines[k - 1]) ?? "")
                    if FeedsCore.hasNonSpace(line) {
                        let c = lineColor(line)
                        if c == C.red { errors += 1 }
                        items.append(item(pty + "|\(k)", line, "", c))
                    }
                }
            }
            if items.isEmpty, let preview = FeedsCore.text(t["preview"]) { items = [item(pty + "|0", preview, "", C.idle)] }
            let path = t["worktreePath"]?.string ?? ""
            let repo = FeedsCore.lastComponent(path) ?? ""
            let same = list.prefix(index).filter { ($0["worktreePath"]?.string ?? "") == path }.count
            pages.append(page(FeedsCore.clip(repo != "" ? repo : "terminal", 20) + (same > 0 ? " · \(same + 1)" : ""), items, hd: 2,
                              e: T("reading…", "читаю…"), ht: T("hold: fix this line", "утримай: виправ рядок"), last: 1))
        }
        if pages.isEmpty { pages = [page(T("terminals", "термінали"), [], e: T("no open terminals", "немає відкритих терміналів"))] }
        return feed(T("terminals", "термінали"),
                    errors > 0 ? "\(errors)" + T(" error lines", " рядків з помилками") : "\(list.count)" + T(" terminals", " терміналів"),
                    pages)
    }

    func actLogs(_ action: String?, _ msg: JSON) async -> String? {
        guard action == "hold" else { return nil }
        // key:match("^(.*)|(%d+)$"): the last "|" with only digits after it.
        let key = FeedsCore.text(msg["key"]) ?? ""
        guard let bar = key.lastIndex(of: "|"), let k = Int(key[key.index(after: bar)...]) else { return T("the log moved", "лог зсунувся") }
        let pty = String(key[..<bar])
        var line: String?, term: JSON?
        for t in terminals() where (FeedsCore.text(t["ptyId"]) ?? FeedsCore.text(t["handle"])) == pty {
            let tail = t["tail"]?.luaItems ?? []
            line = k >= 1 && k <= tail.count ? FeedsCore.text(tail[k - 1]) : nil
            term = t
        }
        guard let line else { return T("the log moved", "лог зсунувся") }
        var w = active()
        if let term { w = byId(term["worktreeId"]?.string) ?? w }
        let problem = await sayTo(chatOf(w, msg["agent"]?.string),
                                  T("Fix this error from the terminal: ", "Виправ цю помилку з термінала: ") + FeedsCore.stripANSI(line))
        if problem == nil { note("logs", "✓ " + T("sent to ", "надіслано в ") + title(w)) }
        return problem
    }

    // MARK: 10. Diff — the active worktree's changed files; tap: Orca's diff tab, hold: ask the agent to explain the file.

    func diffOf(_ w: Worktree?) -> [FeedsCore.FileChange] {
        guard let path = FeedsCore.pathOf(w?.id) else { return [] }
        return cached("diff:" + path, every("diff", 8, 120)) { () async -> [FeedsCore.FileChange]? in
            let numstat = await FeedsShell.run(Self.git, ["-C", path, "diff", "--numstat", "HEAD"], timeout: 30)
            let untracked = await FeedsShell.run(Self.git, ["-C", path, "ls-files", "--others", "--exclude-standard"], timeout: 30)
            return FeedsCore.numstatOf(numstat.out, untracked.out)
        } ?? []
    }

    func buildDiff() -> JSON {
        let w = active()
        let files = diffOf(w)
        var items = [JSON](), add = 0, del = 0
        for f in files.prefix(30) {
            add += f.add
            del += f.del
            items.append(item(f.path, FeedsCore.lastComponent(f.path), FeedsCore.parentPath(f.path) ?? "./",
                              f.new ? C.done : f.del > f.add ? C.red : C.working,
                              f.new ? T("new", "нов") : f.binary ? "bin" : "+\(f.add) −\(f.del)"))
        }
        return feed(title(w), files.isEmpty ? T("no changes", "без змін") : "\(files.count)" + T(" files · +", " файлів · +") + "\(add) −\(del)",
                    [page(T("changes", "зміни") + " · \(files.count)", items, hd: 2, tp: 1, e: T("no changes", "без змін"),
                          ht: T("tap: diff · hold: explain", "тап: дифф · утримай: поясни"))])
    }

    func actDiff(_ action: String?, _ msg: JSON) async -> String? {
        let w = active()
        let file = FeedsCore.text(msg["key"]) ?? ""
        guard !file.isEmpty, let w else { return nil }
        let name = FeedsCore.lastComponent(file) ?? ""
        if action == "tap" {
            let id = w.id ?? ""
            background {
                let result = await FeedsShell.run(Self.orca, ["file", "diff", "--path", file, "--worktree", "id:" + id, "--focus"], timeout: 30)
                if result.code != 0 { await self.diffFailed() }
            }
            note("diff", "↗ " + name)
        } else if action == "hold" {
            let problem = await sayTo(chatOf(w, msg["agent"]?.string), T("Explain the changes in ", "Поясни зміни в ") + file)
            if problem == nil { note("diff", "✓ " + T("asked about ", "спитав про ") + name) }
            return problem
        }
        return nil
    }

    private func diffFailed() { note("diff", T("diff failed", "дифф не відкрився")) }
}
