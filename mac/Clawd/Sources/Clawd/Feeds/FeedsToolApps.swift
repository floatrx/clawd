import AppKit
import ClawdCore
import CoreGraphics
import Foundation

// Apps 11–15 of feeds.lua: Deploy, Quick Ask, Shutter, Toggl, Macros.
extension FeedsCenter {
    // MARK: 11. Deploy — the latest Vercel deployment per project (the CLI's login) and the Railway projects.

    func buildDeploy() -> JSON {
        let vercel = cached("vercel", every("deploy", 30, 300)) { () async -> [JSON]? in
            let result = await FeedsShell.run("/opt/homebrew/bin/vercel", ["list", "--all", "--json", "-n", "40"], cwd: "/tmp", timeout: 60)
            let doc = result.code == 0 ? try? JSONDecoder().decode(JSON.self, from: Data(result.out.utf8)) : nil
            return doc?["deployments"].map { $0.luaItems }
        } ?? []
        let railway = cached("railway", 900) { () async -> [JSON]? in
            let result = await FeedsShell.run("/opt/homebrew/bin/railway", ["list", "--json"], cwd: "/tmp", timeout: 60)
            let doc = result.code == 0 ? try? JSONDecoder().decode(JSON.self, from: Data(result.out.utf8)) : nil
            return doc.flatMap { $0.isTable ? $0.luaItems : nil }
        } ?? []
        var items = [JSON](), seen = Set<String>(), failing = 0
        for d in vercel {
            guard let name = d["name"]?.string, !seen.contains(name) else { continue }
            seen.insert(name)
            let state = d["state"]?.string ?? d["readyState"]?.string ?? "?"
            if state == "ERROR" {
                failing += 1
                alert("deploy", "err:" + (d["url"]?.string ?? name), name + T(": deploy failed", ": деплой впав"))
            }
            let ago = d["createdAt"].luaNumber.map { FeedsCore.duration(FeedsCore.minutes($0, snap.nowMs), ua) } ?? ""
            let color = state == "READY" ? C.done : state == "ERROR" ? C.red : (state == "BUILDING" || state == "QUEUED") ? C.working : C.idle
            items.append(item("v:" + (d["url"]?.string ?? ""), name, (d["target"]?.string ?? "preview") + " · " + ago + T(" ago", " тому"),
                              color, state == "READY" ? "✓" : state == "ERROR" ? "✗" : FeedsCore.lower(FeedsCore.prefixBytes(state, 5))))
        }
        var rail = [JSON]()
        for p in railway {
            let services = p["services"]?["edges"]?.luaLength ?? 0
            rail.append(item("r:" + (FeedsCore.text(p["id"]) ?? ""), p["name"]?.string ?? "?", "\(services)" + T(" services", " сервісів"), C.violet))
        }
        return feed(T("deploys", "деплої"),
                    failing > 0 ? "\(failing)" + T(" failing", " впало") : "\(items.count) Vercel · \(rail.count) Railway",
                    [page("Vercel · \(items.count)", items, tp: 1, e: T("reading vercel…", "читаю vercel…"), ht: T("tap: open", "тап: відкрити")),
                     page("Railway · \(rail.count)", rail, tp: 1, e: T("reading railway…", "читаю railway…"), ht: T("tap: open", "тап: відкрити"))],
                    bd: failing, bc: C.red)
    }

    func actDeploy(_ action: String?, _ msg: JSON) async -> String? {
        guard action == "tap" else { return nil }
        let key = FeedsCore.text(msg["key"]) ?? ""
        let url: String
        if key.hasPrefix("v:"), key.utf8.count > 2 {
            url = "https://" + key.dropFirst(2)
        } else if key.hasPrefix("r:"), key.utf8.count > 2 {
            url = "https://railway.com/project/" + key.dropFirst(2)
        } else {
            return nil
        }
        await MainActor.run { Self.openURL(url) }
        note("deploy", "↗ " + T("opened", "відкрито"))
        return nil
    }

    // MARK: 12. Quick Ask — hold, ask out loud; Haiku answers on the knob (`claude -p`); tap: hand the answer to the agent.

    func ask(_ question: String) {
        asking = question
        note("ask", T("thinking…", "думаю…"))
        let system = T("Answer in at most three short sentences, plain text, no markdown.",
                       "Відповідай українською, не більше трьох коротких речень, простий текст без markdown.")
        background {
            let result = await FeedsShell.run("/opt/homebrew/bin/claude", ["-p", "--model", "claude-haiku-5-5", "--append-system-prompt", system],
                                              cwd: Self.home, input: question, timeout: 180)
            await self.answered(question, result)
        }
    }

    private func answered(_ question: String, _ result: FeedsShell.Result) {
        asking = nil
        let text = FeedsCore.trim(result.out)
        if result.code != 0 || text.isEmpty {
            note("ask", T("no answer", "немає відповіді") + " (\(result.code))")
            return
        }
        asks.insert((question, text, Self.stamp()), at: 0)
        if asks.count > 6 { asks.removeLast(asks.count - 6) }
        note("ask", T("✓ answered", "✓ відповів"))
    }

    func buildAsk() -> JSON {
        let last = asks.first
        var answer = [JSON](), history = [JSON]()
        if let asking { answer.append(item("wait", asking, T("thinking…", "думаю…"), C.working)) }
        if let last {
            for (i, chunk) in FeedsCore.chunks(last.a, 80).enumerated() {
                answer.append(item("a:\(i + 1)", chunk, i == 0 ? last.q : "", C.ink))
            }
        }
        for (i, a) in asks.enumerated() { history.append(item("h:\(i + 1)", a.q, a.a, C.violet, a.at)) }
        return feed("Haiku", last.map { FeedsCore.clip($0.q, 28) } ?? T("hold and ask", "утримай і спитай"),
                    [page(T("answer", "відповідь"), answer, hd: 1, tp: 1, e: T("hold, ask, tap", "утримай, спитай, тапни"),
                          ht: T("hold: ask · tap: to agent", "утримай: питай · тап: агенту"), to: "→ " + title(active())),
                     page(T("history", "історія") + " · \(history.count)", history, hd: 1, tp: 1, e: T("nothing yet", "ще нічого"),
                          ht: T("tap: to the agent", "тап: агенту"))])
    }

    func actAsk(_ action: String?, _ msg: JSON) async -> String? {
        if action == "dictate", let text = msg["text"]?.string, FeedsCore.hasNonSpace(text) {
            ask(text)
            return nil
        }
        guard action == "tap" else { return nil }
        let key = FeedsCore.text(msg["key"]) ?? ""
        let entry: (q: String, a: String, at: String)?
        if key.hasPrefix("h:") {
            entry = FeedsCore.luaIndex(Lua.toNumber(String(key.dropFirst(2))), asks.count).map { asks[$0 - 1] }
        } else {
            entry = asks.first
        }
        guard let entry, key != "wait" else { return nil }
        let w = active()
        let problem = await sayTo(chatOf(w, msg["agent"]?.string),
                                  T("Haiku answered my question «", "Haiku відповів на моє питання «") + entry.q + "»: " + entry.a)
        if problem == nil { note("ask", "✓ → " + title(w)) }
        return problem
    }

    // MARK: 13. Shutter — a screenshot of the front window, sent to the agent on screen as a path it can read.

    static let shots = home + "/Desktop/knob-shots"

    func shotNames() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.shots)) ?? []
        return names.filter { $0.hasSuffix(".png") }.sorted { FeedsCore.less($1, $0) }
    }

    func buildShutter() -> JSON {
        let app = snap.front ?? "?"
        var items = [item("shoot", T("Shoot: ", "Зняти: ") + app, T("the front window → the agent", "переднє вікно → агенту"), C.attention, "●")]
        for name in shotNames().prefix(8) {
            items.append(item("f:" + name, FeedsCore.shotLabel(name), T("tap: send again", "тап: надіслати ще раз"), C.idle))
        }
        return feed(T("shutter", "затвор"), app,
                    [page(T("shots", "знімки"), items, hd: 1, tp: 1, ht: T("tap: shoot · hold: + words", "тап: зняти · утримай: + слова"),
                          to: "→ " + title(active()))])
    }

    /// The front window: the frontmost app's top window on the normal layer (hs.window.frontmostWindow).
    @MainActor static func frontWindow() -> (id: CGWindowID, app: String)? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in list {
            guard (window[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier,
                  (window[kCGWindowLayer as String] as? Int) == 0,
                  let id = window[kCGWindowNumber as String] as? CGWindowID else { continue }
            return (id, app.localizedName ?? "window")
        }
        return nil
    }

    func shoot(_ comment: String?, _ agent: Agent, _ w: Worktree?) async -> String? {
        guard let win = await MainActor.run(body: { Self.frontWindow() }) else { return T("no front window", "немає переднього вікна") }
        try? FileManager.default.createDirectory(atPath: Self.shots, withIntermediateDirectories: true)
        // app:gsub("[^%w]+", "-")
        var safe = "", inRun = false
        for b in win.app.utf8 {
            let alnum = (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
            if alnum { safe.append(Character(UnicodeScalar(b))); inRun = false } else if !inRun { safe.append("-"); inRun = true }
        }
        let path = Self.shots + "/" + Self.stamp("yyyy-MM-dd_HHmmss") + "-" + safe + ".png"
        let lead = (comment ?? "") != "" ? comment! + "\n\n" : ""
        let name = title(w), app = win.app
        background {
            let result = await FeedsShell.run("/usr/sbin/screencapture", ["-x", "-o", "-l\(win.id)", path], timeout: 30)
            await self.shot(result.code == 0 && FileManager.default.fileExists(atPath: path), path, lead, agent, app, name)
        }
        return nil
    }

    private func shot(_ ok: Bool, _ path: String, _ lead: String, _ agent: Agent, _ app: String, _ name: String) async {
        guard ok else {
            note("shutter", T("capture failed", "не знялось"))
            return
        }
        let problem = await sayTo(agent, lead + T("Look at this screenshot: ", "Подивись на скріншот: ") + path)
        note("shutter", problem ?? "● " + app + " → " + name)
    }

    func actShutter(_ action: String?, _ msg: JSON) async -> String? {
        let w = active()
        guard let agent = chatOf(w, msg["agent"]?.string) else { return T("no chat here", "тут немає чату") }
        let key = FeedsCore.text(msg["key"]) ?? ""
        if action == "dictate" { return await shoot(msg["text"]?.string, agent, w) }
        guard action == "tap" else { return nil }
        if key == "shoot" { return await shoot(nil, agent, w) }
        guard key.hasPrefix("f:"), key.utf8.count > 2 else { return T("gone", "зник") }
        let name = String(key.dropFirst(2))
        guard exists(Self.shots + "/" + name) else { return T("gone", "зник") }
        let problem = await sayTo(agent, T("Look at this screenshot: ", "Подивись на скріншот: ") + Self.shots + "/" + name)
        if problem == nil { note("shutter", "● → " + title(w)) }
        return problem
    }

    // MARK: 14. Toggl — what runs now, start / stop on a project (token `togglToken` in bridge.json, never in the repo).

    static let togglAPI = "https://api.track.toggl.com/api/v9"

    /// bridge.json is read again at most every 30 s, so a token added there needs no restart (Lua's freshConfig).
    func refreshTogglToken() {
        guard now() - togglTokenAt >= 30 else { return }
        togglTokenAt = now()
        let url = URL(fileURLWithPath: Self.home + "/.config/orca-deck/bridge.json")
        let doc = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
        togglToken = doc?["togglToken"]?.string
    }

    /// One Toggl API call: the decoded body on a 2xx (true when it has no JSON table), nil otherwise; and the status.
    static func toggl(_ token: String, _ method: String, _ path: String, _ body: JSON? = nil) async -> (JSON?, Int) {
        guard let url = URL(string: togglAPI + path) else { return (nil, 0) }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        request.setValue("Basic " + Data((token + ":api_token").utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { request.httpBody = try? JSONEncoder().encode(body) }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let code = (response as? HTTPURLResponse)?.statusCode else { return (nil, 0) }
        guard code >= 200 && code < 300 else { return (nil, code) }
        let doc = try? JSONDecoder().decode(JSON.self, from: data)
        return (doc.flatMap { $0.isTable ? $0 : nil } ?? .bool(true), code)
    }

    func togglState() -> (me: JSON?, current: JSON?) {
        guard let token = togglToken else { return (nil, nil) }
        let me = cached("toggl:me", 3600) { () async -> JSON? in await Self.toggl(token, "GET", "/me?with_related_data=true").0 }
        let current = cached("toggl:current", every("toggl", 10, 120)) { () async -> JSON? in
            await Self.toggl(token, "GET", "/me/time_entries/current").0 ?? .bool(false)
        }
        return (me, current)
    }

    func buildToggl() -> JSON {
        guard togglToken != nil else {
            return feed("Toggl", T("no token", "немає токена"),
                        [page("Toggl", [], e: T("add togglToken to ~/.config/orca-deck/bridge.json", "додай togglToken у ~/.config/orca-deck/bridge.json"))])
        }
        let (me, current) = togglState()
        var projects = [JSON](), names = [String: String]()
        for p in me?["projects"]?.luaItems ?? [] where p["active"] != .bool(false) {
            projects.append(p)
            if let id = FeedsCore.text(p["id"]) { names[id] = p["name"]?.string }
        }
        let repo = FeedsCore.lower(active()?.repo ?? "")
        Lua.sort(&projects) { a, b in
            let an = a["name"]?.string ?? "", bn = b["name"]?.string ?? ""
            let am = repo != "" && FeedsCore.lower(an).contains(repo), bm = repo != "" && FeedsCore.lower(bn).contains(repo)
            if am != bm { return am }
            return FeedsCore.less(an, bn)
        }
        let running = current?.isTable == true && current?["id"] != nil
        var items = [JSON]()
        if running, let current {
            let description = current["description"]?.string ?? ""
            let name = FeedsCore.text(current["project_id"]).flatMap { names[$0] } ?? current["description"]?.string ?? T("running", "іде")
            items.append(item("stop", "■ " + name, description != "" ? description : T("tap: stop", "тап: стоп"), C.red,
                              FeedsCore.duration(FeedsCore.minutes(FeedsCore.isoMs(current["start"]?.string), snap.nowMs), ua)))
        } else {
            items.append(item("none", T("Nothing runs", "Нічого не йде"), T("tap a project to start", "тапни проєкт — старт"), C.idle))
        }
        for p in projects {
            let hex = (p["color"]?.string ?? "").replacingOccurrences(of: "#", with: "")
            let color = Lua.toNumber("0x" + hex).flatMap { hex.isEmpty ? nil : Int(exactly: $0) } ?? C.violet
            items.append(item("p:" + (FeedsCore.text(p["id"]) ?? ""), p["name"]?.string, p["client_name"]?.string ?? "", color, "▶"))
        }
        let runningName = FeedsCore.text(current?["project_id"]).flatMap { names[$0] } ?? T("running", "іде")
        return feed("Toggl", running ? "▶ " + runningName : T("stopped", "зупинено"),
                    [page(T("projects", "проєкти") + " · \(projects.count)", items, tp: 1, e: T("reading Toggl…", "читаю Toggl…"),
                          ht: T("tap: start / stop", "тап: старт / стоп"))])
    }

    func actToggl(_ action: String?, _ msg: JSON) -> String? {
        guard action == "tap" else { return nil }
        let (me, current) = togglState()
        guard let me, me.isTable, let token = togglToken else { return T("Toggl not read yet", "Toggl ще не прочитано") }
        let key = FeedsCore.text(msg["key"]) ?? ""
        let wid = me["default_workspace_id"]
        if key == "stop", let current, current.isTable, let id = FeedsCore.text(current["id"]) {
            let workspace = FeedsCore.text(current["workspace_id"]) ?? ""
            let stopped = T("stopped", "зупинено"), failed = T("stop failed", "не зупинилось")
            background {
                let (ok, _) = await Self.toggl(token, "PATCH", "/workspaces/" + workspace + "/time_entries/" + id + "/stop")
                await self.togglDone(ok != nil ? "■ " + stopped : failed)
            }
            return nil
        }
        guard key.hasPrefix("p:"), let pid = Lua.toNumber(String(key.dropFirst(2))), key.dropFirst(2).utf8.allSatisfy({ $0 >= 48 && $0 <= 57 })
        else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let w = active()
        let body: JSON = ["created_with": "orca-deck knob", "workspace_id": wid ?? .null, "project_id": .number(pid),
                          "start": .string(formatter.string(from: Date())), "duration": -1, "description": .string(w != nil ? title(w) : "")]
        let started = T("started", "пішло"), failed = T("start failed ", "не стартувало ")
        let workspace = FeedsCore.text(wid) ?? ""
        background {
            let (ok, code) = await Self.toggl(token, "POST", "/workspaces/" + workspace + "/time_entries", body)
            await self.togglDone(ok != nil ? "▶ " + started : failed + "\(code)")
        }
        return nil
    }

    private func togglDone(_ text: String) {
        note("toggl", text)
        drop("toggl:current")
    }

    // MARK: 15. Macros — named shell commands from ~/.config/orca-deck/macros.json, run in the active worktree.

    static let macrosFile = home + "/.config/orca-deck/macros.json"
    static let defaultMacros = [("todo.md → VS Code", "code .work/todo.md"), ("Finder", "open ."), ("WebStorm", "ws ."),
                                ("git fetch", "git fetch --all --prune")]

    func macros() -> (list: [(name: String, cmd: String)], own: Bool) {
        let doc = Self.readFile(Self.macrosFile).flatMap { try? JSONDecoder().decode(JSON.self, from: Data($0.utf8)) }
        var list = [(name: String, cmd: String)]()
        for m in doc?.luaItems ?? [] {
            if let name = m["name"]?.string, let cmd = m["cmd"]?.string { list.append((name, cmd)) }
        }
        if list.isEmpty {
            let defaults: [(name: String, cmd: String)] = Self.defaultMacros.map { (name: $0.0, cmd: $0.1) }
            return (defaults, false)
        }
        return (list, true)
    }

    func buildMacros() -> JSON {
        let (list, own) = macros()
        var items = [JSON]()
        for (i, m) in list.enumerated() {
            let r = macroResult[m.name]
            let badge = r.map { $0 == 0 ? "✓" : "✗ \($0)" }
            items.append(item("\(i + 1)", m.name, m.cmd, r == nil ? C.violet : r == 0 ? C.done : C.red, badge))
        }
        return feed(title(active()), "\(list.count)" + T(" macros", " макросів") + (own ? "" : T(" (defaults)", " (стандартні)")),
                    [page(T("macros", "макроси"), items, tp: 1, e: "", ht: T("tap ×2: run", "тап ×2: запуск"))])
    }

    func actMacros(_ action: String?, _ msg: JSON) -> String? {
        guard action == "tap" else { return nil }
        let list = macros().list
        guard let n = FeedsCore.luaIndex(msg["key"].luaNumber, list.count), let cwd = FeedsCore.pathOf(active()?.id) else { return nil }
        let m = list[n - 1]
        guard armed("macros", m.name, T("run ", "запустити ") + m.name) else { return nil }
        background {
            let result = await FeedsShell.run("/bin/zsh", ["-lic", m.cmd], cwd: cwd, timeout: 600)
            await self.macroDone(m.name, result.code)
        }
        return nil
    }

    private func macroDone(_ name: String, _ code: Int32) {
        macroResult[name] = code
        note("macros", (code == 0 ? "✓ " : "✗ ") + name)
    }
}
