import Foundation
import Testing

@testable import ClawdCore

// bridge/test/core_test.lua ported 1:1: every @Test carries the Lua test's name, so the two suites can be compared.

/// A fake `orca worktree ps --json` document.
private func psDoc(_ worktrees: [JSON]) -> JSON { ["result": ["worktrees": .array(worktrees)]] }

private func agent(_ paneKey: String, _ state: String, _ extra: [String: JSON] = [:]) -> JSON {
    var a: [String: JSON] = ["paneKey": .string(paneKey), "agentType": "claude", "state": .string(state), "stateStartedAt": 1000]
    a.merge(extra) { _, new in new }
    return .object(a)
}

// MARK: - bucket

@Test("bucket maps Orca's four states") func bucketMapsStates() {
    #expect(Core.bucket("working") == "working")
    #expect(Core.bucket("done") == "done")
    #expect(Core.bucket("blocked") == "attention")
    #expect(Core.bucket("waiting") == "attention")
}

@Test("bucket: unknown or missing state is idle") func bucketUnknown() {
    #expect(Core.bucket(nil) == "idle")
    #expect(Core.bucket("unverifiable") == "idle")
    #expect(Core.bucket(42) == "idle")
}

// MARK: - clip

@Test("clip collapses whitespace onto one line") func clipCollapses() {
    #expect(Core.clip("  a\n\n b\tc  ", 90) == "a b c")
}

@Test("clip cuts at the limit and adds an ellipsis") func clipCuts() {
    #expect(Core.clip("abcdef", 3) == "abc…")
    #expect(Core.clip("abc", 3) == "abc")
}

@Test("clip never cuts inside a UTF-8 character") func clipUTF8() {
    #expect(Core.clip("привіт", 2) == "пр…")
}

@Test("clip turns non-strings into an empty string") func clipNonStrings() {
    #expect(Core.clip(nil as String?, 5) == "")
    #expect(Core.clip(JSON.object([:]), 5) == "")
}

// MARK: - worktreesOf

@Test("worktreesOf maps worktree and agent fields") func worktreesOfMaps() throws {
    let list = Core.worktreesOf(psDoc([
        ["worktreeId": "w1", "displayName": "main", "repo": "orca-deck", "branch": "refs/heads/main", "isActive": true,
         "status": "ok", "agents": [agent("structured-agent-session:1", "working", ["toolName": "Bash", "prompt": "do it",
                                                                                   "lastAssistantMessage": "on it", "interrupted": false])]],
    ]))
    #expect(list.count == 1, "worktrees")
    let w = try #require(list.first)
    #expect(w.id == "w1"); #expect(w.name == "main"); #expect(w.repo == "orca-deck"); #expect(w.branch == "main", "branch")
    #expect(w.active == true); #expect(w.status == "ok")
    let a = try #require(w.agents.first)
    #expect(a.id == "structured-agent-session:1"); #expect(a.kind == "claude"); #expect(a.chat == true, "chat")
    #expect(a.state == "working"); #expect(a.bucket == "working", "bucket"); #expect(a.interrupted == false, "interrupted")
    #expect(a.tool == "Bash"); #expect(a.prompt == "do it"); #expect(a.last == "on it"); #expect(a.since == 1000)
}

@Test("worktreesOf: name falls back to the repo; a terminal pane is not a chat") func worktreesOfNameFallback() {
    let w = Core.worktreesOf(psDoc([["worktreeId": "w1", "repo": "r", "agents": [agent("tab:leaf", "done")]]]))[0]
    #expect(w.name == "r")
    #expect(w.active == false)
    #expect(w.agents[0].chat == false)
}

@Test("worktreesOf: interrupted is true only when Orca says true") func worktreesOfInterrupted() {
    let w = Core.worktreesOf(psDoc([["worktreeId": "w1", "repo": "r", "agents": [
        agent("a", "done", ["interrupted": true]), agent("b", "done")]]]))[0]
    #expect(w.agents[0].interrupted == true)
    #expect(w.agents[1].interrupted == false)
}

@Test("worktreesOf: the lead is the most urgent agent") func worktreesOfLead() {
    let w = Core.worktreesOf(psDoc([["worktreeId": "w1", "repo": "r", "agents": [
        agent("a", "done"), agent("b", "working"), agent("c", "blocked"), agent("d", "working")]]]))[0]
    #expect(w.lead?.id == "c")
}

@Test("worktreesOf: lead ties keep Orca's order") func worktreesOfLeadTies() {
    let w = Core.worktreesOf(psDoc([["worktreeId": "w1", "repo": "r", "agents": [
        agent("a", "done"), agent("b", "working"), agent("c", "working")]]]))[0]
    #expect(w.lead?.id == "b")
}

@Test("worktreesOf: no agents → no lead") func worktreesOfNoLead() {
    let w = Core.worktreesOf(psDoc([["worktreeId": "w1", "repo": "r", "agents": []]]))[0]
    #expect(w.lead == nil)
    #expect(w.agents.count == 0)
}

@Test("worktreesOf survives a broken document") func worktreesOfBroken() {
    #expect(Core.worktreesOf(nil).count == 0)
    #expect(Core.worktreesOf(JSON.object([:])).count == 0)
}

@Test("worktreesOf: the name falls back to the id when Orca gives neither name nor repo") func worktreesOfIdFallback() {
    let w = Core.worktreesOf(psDoc([["worktreeId": "w9", "agents": []]]))[0]
    #expect(w.name == "w9")
}

@Test("worktreesOf drops an agent without a paneKey — clients need an id") func worktreesOfDropsNoPaneKey() {
    let w = Core.worktreesOf(psDoc([["worktreeId": "w1", "repo": "r", "agents": [
        ["agentType": "claude", "state": "working"], agent("b", "done")]]]))[0]
    #expect(w.agents.count == 1)
    #expect(w.agents[0].id == "b")
    #expect(w.lead?.id == "b")
}

// MARK: - transitions

private func oneWorktree(_ agents: JSON...) -> [Worktree] {
    Core.worktreesOf(psDoc([["worktreeId": "w1", "displayName": "main", "repo": "r", "agents": .array(agents)]]))
}

@Test("transitions: an agent's first appearance gives no event") func transitionsFirst() {
    let (events, seen) = Core.transitions([:], oneWorktree(agent("a", "done")))
    #expect(events.count == 0)
    #expect(seen["a"] == "done")
}

@Test("transitions: working → done gives a done event") func transitionsDone() {
    let events = Core.transitions(["a": "working"], oneWorktree(agent("a", "done"))).events
    #expect(events.count == 1)
    #expect(events[0].kind == "done"); #expect(events[0].worktreeId == "w1"); #expect(events[0].worktree == "main")
    #expect(events[0].agentId == "a")
}

@Test("transitions: an interrupted working → done gives no event") func transitionsInterrupted() {
    let events = Core.transitions(["a": "working"], oneWorktree(agent("a", "done", ["interrupted": true]))).events
    #expect(events.count == 0)
}

@Test("transitions: any bucket → attention gives an attention event") func transitionsAttention() {
    #expect(Core.transitions(["a": "working"], oneWorktree(agent("a", "blocked"))).events.first?.kind == "attention")
    #expect(Core.transitions(["a": "done"], oneWorktree(agent("a", "waiting"))).events.first?.kind == "attention")
    #expect(Core.transitions(["a": "idle"], oneWorktree(agent("a", "blocked"))).events.first?.kind == "attention")
}

@Test("transitions: no event when the bucket stays or moves elsewhere") func transitionsNone() {
    #expect(Core.transitions(["a": "attention"], oneWorktree(agent("a", "waiting"))).events.count == 0)
    #expect(Core.transitions(["a": "done"], oneWorktree(agent("a", "working"))).events.count == 0)
    #expect(Core.transitions(["a": "attention"], oneWorktree(agent("a", "done"))).events.count == 0)
    #expect(Core.transitions(["a": "idle"], oneWorktree(agent("a", "done"))).events.count == 0)
}

@Test("transitions: a vanished agent leaves the map") func transitionsVanished() {
    let seen = Core.transitions(["a": "working", "gone": "done"], oneWorktree(agent("a", "working"))).seen
    #expect(seen["gone"] == nil)
    #expect(seen["a"] == "working")
}

// MARK: - event log

@Test("event log: seq starts at the boot value and grows by 1") func eventLogSeq() {
    let log = Core.newEventLog(5000, 100)
    #expect(log.seq == 5000)
    let first = log.add(Event(kind: "done"), at: 777)
    #expect(first.seq == 5001); #expect(first.at == 777); #expect(first.type == "event"); #expect(first.v == 1)
    #expect(log.add(Event(kind: "attention"), at: 778).seq == 5002)
    #expect(log.seq == 5002)
}

@Test("event log: after(nil) gives nothing — a fresh client replays no pulses") func eventLogAfterNil() {
    let log = Core.newEventLog(0, 100)
    log.add(Event(kind: "done"), at: 1)
    #expect(log.after(nil).count == 0)
}

@Test("event log: after(since) gives the events with seq > since") func eventLogAfterSince() {
    let log = Core.newEventLog(0, 100)
    log.add(Event(kind: "done"), at: 1); log.add(Event(kind: "attention"), at: 2); log.add(Event(kind: "done"), at: 3)
    let events = log.after(1)
    #expect(events.count == 2); #expect(events[0].seq == 2); #expect(events[1].seq == 3)
    #expect(log.after(3).count == 0)
}

@Test("event log: since ahead of seq gives nothing") func eventLogAhead() {
    let log = Core.newEventLog(0, 100)
    log.add(Event(kind: "done"), at: 1)
    #expect(log.after(99).count == 0)
}

@Test("event log keeps only the newest `capacity` events") func eventLogCapacity() {
    let log = Core.newEventLog(0, 3)
    for i in 1...5 { log.add(Event(kind: "done"), at: i) }
    let events = log.after(0)
    #expect(events.count == 3); #expect(events[0].seq == 3); #expect(events[2].seq == 5)
}

// MARK: - HTTP helpers

@Test("parseTarget splits the path and the query") func parseTargetSplits() {
    var (route, query) = Core.parseTarget("/api/state?since=12&x=a%20b")
    #expect(route == "/api/state"); #expect(query["since"] == "12"); #expect(query["x"] == "a b")
    (route, query) = Core.parseTarget("/api/ping")
    #expect(route == "/api/ping"); #expect(query.isEmpty)
}

@Test("authorized: Bearer token in any header case") func authorizedCases() {
    #expect(Core.authorized(["Authorization": "Bearer s3cret"], "s3cret") == true)
    #expect(Core.authorized(["authorization": "Bearer s3cret"], "s3cret") == true)
    #expect(Core.authorized(["AUTHORIZATION": "bearer s3cret"], "s3cret") == true)
}

@Test("authorized: wrong, missing or non-Bearer credentials fail") func authorizedFails() {
    #expect(Core.authorized(["Authorization": "Bearer nope"], "s3cret") == false)
    #expect(Core.authorized([:], "s3cret") == false)
    #expect(Core.authorized(nil, "s3cret") == false)
    #expect(Core.authorized(["Authorization": "Basic s3cret"], "s3cret") == false)
}

@Test("authorized: an empty configured token never authorizes") func authorizedEmptyToken() {
    #expect(Core.authorized(["Authorization": "Bearer "], "") == false)
    #expect(Core.authorized(["Authorization": "Bearer x"], nil) == false)
}

// MARK: - ntfy

@Test("ntfyMessage: attention is high priority 'needs you'") func ntfyAttention() {
    let m = Core.ntfyMessage(Event(kind: "attention", worktree: "main"), "orca-deck", "topic-x")
    #expect(m.topic == "topic-x"); #expect(m.title == "main · orca-deck"); #expect(m.message == "needs you")
    #expect(m.tags.first == "warning"); #expect(m.priority == 4)
}

@Test("ntfyMessage: done is default priority 'done'") func ntfyDone() {
    let m = Core.ntfyMessage(Event(kind: "done", worktree: "orca-deck"), "orca-deck", "t")
    #expect(m.title == "orca-deck", "title without a repeated repo"); #expect(m.message == "done")
    #expect(m.tags.first == "white_check_mark"); #expect(m.priority == 3)
}

@Test("ntfyMessage carries exactly topic, title, message, tags, priority") func ntfyKeys() throws {
    // The Lua event also carries a prompt; the Swift Event has no such field, so it cannot leak.
    let m = Core.ntfyMessage(Event(kind: "done", worktree: "w", agentId: "secret-pane"), "r", "t")
    let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(m)) as? [String: Any]
    let keys = try #require(object).keys.sorted()
    #expect(keys.joined(separator: ",") == "message,priority,tags,title,topic")
}

// MARK: - agent screen helpers (apex-v2)

@Test("sessionIdOf reads the session id out of a chat paneKey") func sessionIdOfReads() {
    #expect(Core.sessionIdOf("structured-agent-session-claude_82c20d91_ca03:98df74f5-2373") == "claude_82c20d91_ca03")
    #expect(Core.sessionIdOf("tab-1:leaf-1") == nil, "a terminal pane has no session id")
    #expect(Core.sessionIdOf(nil) == nil)
}

@Test("sessionIdOf accepts only safe ids — they become file names") func sessionIdOfSafe() {
    #expect(Core.sessionIdOf("structured-agent-session-../../etc:x") == nil)
}

@Test("parseVariants keeps the non-empty trimmed lines, at most 5") func parseVariantsKeeps() {
    let v = Core.parseVariants("  run the tests \n\nswitch task\n")
    #expect(v.count == 2); #expect(v.first == "run the tests"); #expect(v.last == "switch task")
    #expect(Core.parseVariants(nil).count == 0)
    #expect(Core.parseVariants("a\nb\nc\nd\ne\nf\ng").count == 5)
}

@Test("usesVariants: one variant verbatim, or a numbered list that carries some") func usesVariantsCases() {
    let v = ["commit it", "run e2e"]
    #expect(Core.usesVariants("commit it", v) == true)
    #expect(Core.usesVariants("1. commit it\n2. run e2e", v) == true)
    #expect(Core.usesVariants("something else", v) == false)
    #expect(Core.usesVariants("commit it", []) == false)
    #expect(Core.usesVariants(nil, v) == false)
}

@Test("stripNextLines removes the trailing run of Next lines") func stripNextLinesRemoves() {
    let m = "Done.\n\nNext: `commit it`\n\nNext: `run e2e`\n"
    #expect(Core.stripNextLines(m) == "Done.")
}

@Test("stripNextLines keeps Next lines that are not trailing") func stripNextLinesKeeps() {
    let m = "Example: Next: `x` in the middle\nReal end."
    #expect(Core.stripNextLines(m) == m)
    #expect(Core.stripNextLines(nil) == "")
}

@Test("sayProblem validates the say command") func sayProblemValidates() {
    #expect(Core.sayProblem(["id": "a", "text": "hi"]) == nil)
    #expect(Core.sayProblem(["id": "a", "text": "   "]) == "say needs text")
    #expect(Core.sayProblem(["text": "hi"]) == "say needs an agent id")
    #expect(Core.sayProblem(["id": "a", "text": .string(String(repeating: "x", count: 2001))]) == "text is longer than 2000 characters")
}

@Test("agentById finds the agent and its worktree") func agentByIdFinds() {
    let list = Core.worktreesOf(psDoc([["worktreeId": "w1", "displayName": "main", "repo": "r", "agents": [agent("x:1", "done")]]]))
    let found = Core.agentById(list, "x:1")
    #expect(found?.agent.id == "x:1"); #expect(found?.worktree.id == "w1")
    #expect(Core.agentById(list, "nope") == nil)
}

@Test("commandRefusal: say needs the token, so the unauthenticated websocket may not say") func refusalSay() {
    #expect(Core.commandRefusal("say", "ws") == "say needs the bearer token: use POST /api/cmd")
    #expect(Core.commandRefusal("say", "http 192.168.31.83") == nil)
    #expect(Core.commandRefusal("go", "ws") == nil)
}

@Test("commandRefusal: mac needs the token too (any web page can open the websocket)") func refusalMac() {
    #expect(Core.commandRefusal("mac", "ws") == "mac needs the bearer token: use POST /api/cmd")
    #expect(Core.commandRefusal("mac", "http 127.0.0.1") == nil)
}

@Test("macProblem: known actions; volume takes a step within ±100") func macProblemCases() {
    #expect(Core.macProblem(["action": "play"]) == nil)
    #expect(Core.macProblem(["action": "mute"]) == nil)
    #expect(Core.macProblem(["action": "volume", "value": -2]) == nil)
    #expect(Core.macProblem(["action": "volume", "value": "4"]) == nil)
    #expect(Core.macProblem(["action": "volume"]) == "volume needs a value step from -100 to 100")
    #expect(Core.macProblem(["action": "volume", "value": 101]) == "volume needs a value step from -100 to 100")
    #expect(Core.macProblem(["action": "shutdown"]) == "mac needs action volume|mute|play|next|prev|inmute|involume")
    #expect(Core.macProblem(["action": "inmute"]) == nil)
    #expect(Core.macProblem(["action": "inmute", "value": true]) == nil)
    #expect(Core.macProblem(["action": "inmute", "value": "yes"]) == "inmute takes a boolean value")
    #expect(Core.macProblem(["action": "involume", "value": -3]) == nil)
    #expect(Core.macProblem(["action": "involume"]) == "volume needs a value step from -100 to 100")
}

@Test("nowPlayingOf: source and title; a browser tab loses its count and the site name") func nowPlayingOfCases() {
    let p = Core.nowPlayingOf("YouTube\t(3) Lynnic - Gravity (Live Performance) - YouTube\n")
    #expect(p?.source == "YouTube")
    #expect(p?.title == "Lynnic - Gravity (Live Performance)")
    #expect(Core.nowPlayingOf("Music\tSong — Artist")?.title == "Song — Artist")
    #expect(Core.nowPlayingOf("") == nil)
    #expect(Core.nowPlayingOf(nil) == nil)
}

@Test("jogProblem: known modes, a whole step within the batch limit; only zoom resets") func jogProblemCases() {
    #expect(Core.jogProblem(["mode": "undo", "value": -3]) == nil)
    #expect(Core.jogProblem(["mode": "scroll", "value": "5"]) == nil)
    #expect(Core.jogProblem(["mode": "zoom", "reset": true]) == nil)
    #expect(Core.jogProblem(["mode": "tab", "reset": true]) == "only zoom resets")
    #expect(Core.jogProblem(["mode": "undo", "value": 0]) == "jog needs a whole value from -20 to 20")
    #expect(Core.jogProblem(["mode": "undo", "value": 21]) == "jog needs a whole value from -20 to 20")
    #expect(Core.jogProblem(["mode": "undo", "value": 1.5]) == "jog needs a whole value from -20 to 20")
    #expect(Core.jogProblem(["mode": "rm"]) == "jog needs mode scroll|undo|tab|zoom|frame")
    #expect(Core.commandRefusal("jog", "ws") == "jog needs the bearer token: use POST /api/cmd")
}

@Test("claudeUsageOf: rounded percents and reset times; nil without either window") func claudeUsageOfBasic() {
    let u = Core.claudeUsageOf(["five_hour": ["utilization": 34.4, "resets_at": "2026-11-14T20:00:00Z"],
                                "seven_day": ["utilization": 76.6, "resets_at": "2026-11-16T09:00:00Z"]])
    #expect(u?.session == 34)
    #expect(u?.week == 77)
    #expect(u?.weekResets == "2026-11-16T09:00:00Z")
    #expect(Core.claudeUsageOf(["five_hour": ["utilization": 5]])?.week == nil)
    #expect(Core.claudeUsageOf(["foo": 1]) == nil)
    #expect(Core.claudeUsageOf(nil) == nil)
}

@Test("claudeUsageOf: severity, per-model limits and the week's breakdown (non-zero rows)") func claudeUsageOfDetails() throws {
    let u = try #require(Core.claudeUsageOf([
        "seven_day": ["utilization": 80],
        "limits": [["kind": "weekly_all", "severity": "warning", "percent": 80],
                   ["kind": "weekly_scoped", "percent": 0, "scope": ["model": ["display_name": "Fable"]]]],
        "seven_day_breakdown": ["rows": [["key": "claude_code", "display_name": "Claude Code", "percent": 41],
                                         ["key": "chat", "display_name": "Chats", "percent": 0],
                                         ["key": "cowork", "display_name": "Cowork", "percent": 59]]],
    ]))
    #expect(u.weekSeverity == "warning")
    #expect(u.models.first?.name == "Fable")
    #expect(u.models.first?.percent == 0)
    #expect(u.breakdown.count == 2)
    #expect(u.breakdown.last?.name == "Cowork")
}

@Test("credentialServices: the config dir's hashed service first, then the default") func credentialServicesOrder() {
    let s = Core.credentialServices("/x/home") { _ in "abcdef0123456789" }
    #expect(s.first == "Claude Code-credentials-abcdef01")
    #expect(s.last == "Claude Code-credentials")
    #expect(Core.credentialServices(nil) { _ in "" }.count == 1)
}

@Test("focusShortcut: on / off map to the two Shortcuts; anything else is refused") func focusShortcutCases() {
    #expect(Core.focusShortcut(["on": true]).name == "Knob Focus On")
    #expect(Core.focusShortcut(["on": false]).name == "Knob Focus Off")
    let (name, problem) = Core.focusShortcut(["on": "yes"])
    #expect(name == nil)
    #expect(problem == "focus needs on: true|false")
    #expect(Core.commandRefusal("focus", "ws") == "focus needs the bearer token: use POST /api/cmd")
}

@Test("dayUpdate: spans grow while the state holds, split on a change or a gap; done is not kept") func dayUpdateSpans() throws {
    var day = Day()
    func wt(_ bucket: String) -> [Worktree] { [Worktree(id: "w1", name: "main", repo: "deck", agents: [Agent(bucket: bucket)])] }
    Core.dayUpdate(&day, wt("working"), 600)
    Core.dayUpdate(&day, wt("working"), 601)
    Core.dayUpdate(&day, wt("attention"), 602)
    Core.dayUpdate(&day, wt("attention"), 604)  // a 2 min gap still grows
    Core.dayUpdate(&day, wt("done"), 605)  // not kept
    Core.dayUpdate(&day, wt("working"), 640)  // a new span after the gap
    let spans = try #require(day.rows["w1"]).spans
    #expect(spans.count == 3)
    #expect(spans[0].from == 600); #expect(spans[0].to == 601); #expect(spans[0].kind == "w")
    #expect(spans[1].from == 602); #expect(spans[1].to == 604); #expect(spans[1].kind == "a")
    #expect(Core.spanMinutes(day.waiting) == 3)
    let view = Core.dayView(day, 641, 6)
    #expect(view.rows.first?.name == "deck")
    #expect(view.waited == 3)
    #expect(view.worked == 3)
}

@Test("cpuPercent: busy share between two samples; nil without a previous one") func cpuPercentCases() {
    #expect(Core.cpuPercent(nil, CPUTicks(active: 10, idle: 90)) == nil)
    #expect(Core.cpuPercent(CPUTicks(active: 100, idle: 900), CPUTicks(active: 130, idle: 970)) == 30)
    #expect(Core.cpuPercent(CPUTicks(active: 5, idle: 5), CPUTicks(active: 5, idle: 5)) == nil)
}

@Test("commandRefusal: answer needs the token too") func refusalAnswer() {
    #expect(Core.commandRefusal("answer", "ws") == "answer needs the bearer token: use POST /api/cmd")
    #expect(Core.commandRefusal("answer", "http 192.168.31.83") == nil)
}

@Test("answerProblem validates the answer command") func answerProblemValidates() {
    let ok: JSON = ["id": "a", "itemId": "orca:claude-prompt%3Ax", "revision": 1, "optionId": "q1:choice-2"]
    #expect(Core.answerProblem(ok) == nil)
    #expect(Core.answerProblem(["itemId": "i", "revision": 1, "optionId": "o"]) == "answer needs an agent id")
    #expect(Core.answerProblem(["id": "a", "revision": 1, "optionId": "o"]) == "answer needs the question's item id")
    #expect(Core.answerProblem(["id": "a", "itemId": "i", "revision": 0, "optionId": "o"]) == "answer needs the question's revision")
    #expect(Core.answerProblem(["id": "a", "itemId": "i", "revision": 1.5, "optionId": "o"]) == "answer needs the question's revision")
    #expect(Core.answerProblem(["id": "a", "itemId": "i", "revision": 1]) == "answer needs an option id")
    #expect(Core.answerProblem(["id": "a", "itemId": "i", "revision": 1, "optionId": .string(String(repeating: "x", count: 1025))])
        == "answer needs an option id")
}

@Test("questionOf keeps a well-formed question and clips its texts") func questionOfKeeps() throws {
    let q = try #require(Core.questionOf([
        "itemId": "i", "revision": 2, "text": "Which colour?", "header": "Colour", "answerable": true,
        "options": [["id": "q1:choice-1", "label": "red"], ["id": "q1:choice-2", "label": .string(String(repeating: "g", count: 300))]],
    ]))
    #expect(q.itemId == "i"); #expect(q.revision == 2); #expect(q.text == "Which colour?"); #expect(q.header == "Colour")
    #expect(q.answerable == true)
    #expect(q.options.count == 2); #expect(q.options[0].id == "q1:choice-1")
    #expect(q.options[1].label.unicodeScalars.count <= 121)
}

@Test("questionOf: no question, a broken one, or one without options is not answerable") func questionOfBroken() {
    #expect(Core.questionOf(nil) == nil)
    #expect(Core.questionOf(["text": "no item id", "revision": 1, "options": []]) == nil)
    let free = Core.questionOf(["itemId": "i", "revision": 1, "text": "Say something", "options": [], "answerable": true])
    #expect(free?.answerable == false)
    let many: [JSON] = (1...12).map { n in ["id": .string("o\(n)"), "label": .string("l\(n)")] }
    #expect(Core.questionOf(["itemId": "i", "revision": 1, "text": "t", "options": .array(many), "answerable": true])?.options.count
        == Core.QUESTION_OPTIONS_MAX)
}

@Test("lanURLs: private IPv4 on en* interfaces, the primary first; loopback, VPN, link-local and IPv6 skipped") func lanURLsCases() {
    let interfaces: [String: [String]] = [
        "lo0": ["::1%lo0", "127.0.0.1"],
        "en0": ["192.168.2.109", "fe80::1ccc:1cd5:1d43:b30a%en0"],
        "en7": ["10.0.0.5"],
        "en1": ["169.254.3.3"],
        "utun3": ["100.64.1.2"],
        "en9": ["203.0.113.5"],
    ]
    let urls = Core.lanURLs(interfaces, "en0", 7353)
    #expect(urls.count == 2); #expect(urls.first == "http://192.168.2.109:7353"); #expect(urls.last == "http://10.0.0.5:7353")
    #expect(Core.lanURLs(interfaces, "en7", 7353).first == "http://10.0.0.5:7353")
    #expect(Core.lanURLs(["en0": ["172.20.1.4"], "en2": ["172.32.0.1"]], nil, 7353).count == 1)
    #expect(Core.lanURLs([:], nil, 7353).count == 0)
}

// MARK: - prompts

@Test("promptsOf: trims to the limits, defaults when unusable") func promptsOfLimits() {
    #expect(Core.promptsOf(nil) == Core.DEFAULT_PROMPTS)
    #expect(Core.promptsOf([["name": "x", "prompts": ["", "  "]]]) == Core.DEFAULT_PROMPTS)
    let long = String(repeating: "я", count: Core.PROMPT_MAX + 1)
    let out = Core.promptsOf([["name": "A", "prompts": ["так", 3, .string(long), "ні"]], ["name": 5, "prompts": ["x"]]])
    #expect(out.count == 1); #expect(out[0].name == "A"); #expect(out[0].prompts.count == 2); #expect(out[0].prompts.last == "ні")
}

// MARK: - PR radar

private func prNode(_ repo: String, _ number: Int, _ state: String?, extra: [String: JSON] = [:], suites: [JSON] = []) -> JSON {
    var commit: [String: JSON] = ["checkSuites": ["nodes": .array(suites)]]
    if let state { commit["statusCheckRollup"] = ["state": .string(state)] }
    var node: [String: JSON] = [
        "number": .number(Double(number)), "title": .string("t\(number)"), "url": .string("https://github.com/\(repo)/pull/\(number)"),
        "isDraft": false, "repository": ["nameWithOwner": .string(repo)],
        "commits": ["nodes": [["commit": .object(commit)]]],
    ]
    node.merge(extra) { _, new in new }
    return .object(node)
}

@Test("prsOf: review requests first, failing before green, no checks is none") func prsOfOrder() throws {
    let failing = prNode("o/a", 2, "FAILURE", suites: [["conclusion": "FAILURE", "workflowRun": ["databaseId": 77]],
                                                        ["conclusion": "SUCCESS", "workflowRun": ["databaseId": 78]]])
    let doc: JSON = ["data": [
        "viewer": ["pullRequests": ["nodes": [prNode("o/a", 1, "SUCCESS"), failing, prNode("o/b", 3, nil), prNode("o/c", 9, "PENDING")]]],
        "search": ["nodes": [prNode("o/z", 5, "SUCCESS", extra: ["reviewDecision": "APPROVED"]), .object([:])]],
    ]]
    let prs = try #require(Core.prsOf(doc))
    #expect(prs.count == 5)
    #expect(prs[0].key == "o/z#5"); #expect(prs[0].mine == false); #expect(prs[0].review == "approved")
    #expect(prs[1].key == "o/a#2"); #expect(prs[1].checks == "fail"); #expect(prs[1].failedRuns.count == 1); #expect(prs[1].failedRuns.first == 77)
    #expect(prs[2].checks == "run"); #expect(prs[3].key == "o/a#1"); #expect(prs[4].checks == "none")
    #expect(Core.prsOf(["errors": []]) == nil)
}

@Test("prProblem: only PRs the radar knows; rerun needs a failed run") func prProblemCases() {
    let prs = [PR(key: "o/a#2", url: "https://github.com/o/a/pull/2", failedRuns: [77]),
               PR(key: "o/a#1", url: "https://evil.example/x", failedRuns: [])]
    let (problem, pr) = Core.prProblem(["action": "open", "n": "o/a#2"], prs)
    #expect(problem == nil); #expect(pr?.key == "o/a#2")
    #expect(Core.prProblem(["action": "rerun", "n": "o/a#2"], prs).problem == nil)
    #expect(Core.prProblem(["action": "rerun", "n": "o/a#1"], prs).problem == "no failed run to re-run")
    #expect(Core.prProblem(["action": "open", "n": "o/a#1"], prs).problem == "no GitHub URL")
    #expect(Core.prProblem(["action": "open", "n": "x/y#1"], prs).problem == "unknown PR")
    #expect(Core.prProblem(["action": "merge", "n": "o/a#2"], prs).problem == "pr needs action open|rerun")
    #expect(Core.commandRefusal("pr", "ws") == "pr needs the bearer token: use POST /api/cmd")
}

@Test("answerProblem: a group of answers instead of one option") func answerProblemGroup() {
    func with(_ answers: JSON) -> JSON { ["id": "a", "itemId": "i", "revision": 1, "answers": answers] }
    #expect(Core.answerProblem(with([["questionId": "q1", "optionIds": ["o1", "o2"]], ["questionId": "q2", "optionIds": ["x"]]])) == nil)
    #expect(Core.answerProblem(with([])) == "answers needs one entry per question")
    #expect(Core.answerProblem(with([["questionId": "q1", "optionIds": []]])) == "each answer needs a question id and its option ids")
    #expect(Core.answerProblem(with([["optionIds": ["o"]]])) == "each answer needs a question id and its option ids")
}

@Test("questionOf: every question for the group, groupAnswerable only when all have options") func questionOfGroup() throws {
    func raw(secondOptions: JSON, questions: Bool = true) -> JSON {
        var r: [String: JSON] = ["itemId": "i", "revision": 2, "text": "A?", "options": [["id": "a1", "label": "x"]],
                                 "answerable": false, "groupAnswerable": true]
        if questions {
            r["questions"] = [
                ["id": "q1", "text": "A?", "multiSelect": true, "options": [["id": "a1", "label": "x"], ["id": "a2", "label": "y"]]],
                ["id": "q2", "text": "B?", "options": secondOptions],
            ]
        }
        return .object(r)
    }
    let q = try #require(Core.questionOf(raw(secondOptions: [["id": "b1", "label": "z"]])))
    let questions = try #require(q.questions)
    #expect(questions.count == 2); #expect(questions[0].multiSelect == true); #expect(questions[0].options.count == 2)
    #expect(q.groupAnswerable == true)
    #expect(Core.questionOf(raw(secondOptions: []))?.groupAnswerable == false)
    let none = Core.questionOf(raw(secondOptions: [], questions: false))
    #expect(none?.questions == nil); #expect(none?.groupAnswerable == false)
}

@Test("wifiOf: WPA rules, no duplicates, at most 8") func wifiOfRules() {
    let out = Core.wifiOf([["ssid": "home", "pass": "12345678"], ["ssid": "home", "pass": "other123"],
                           ["ssid": "open"], ["ssid": "short", "pass": "1234"],
                           ["ssid": .string(String(repeating: "x", count: 33)), "pass": "12345678"], 5])
    #expect(out.count == 2); #expect(out[0].ssid == "home"); #expect(out[0].pass == "12345678")
    #expect(out[1].ssid == "open"); #expect(out[1].pass == "")
    let many: [JSON] = (1...12).map { i in ["ssid": .string("n\(i)"), "pass": "12345678"] }
    #expect(Core.wifiOf(.array(many)).count == Core.WIFI_MAX)
    #expect(Core.wifiOf(nil).count == 0)
}

@Test("wifiWith: adds first, replaces the same SSID, checks WPA rules") func wifiWithRules() {
    let list: JSON = [["ssid": "home", "pass": "12345678"], ["ssid": "cafe", "pass": "abcdefgh"]]
    let out = Core.wifiWith(list, "cafe", "newpass12").list ?? []
    #expect(out.count == 2); #expect(out.first?.ssid == "cafe"); #expect(out.first?.pass == "newpass12"); #expect(out.last?.ssid == "home")
    #expect(Core.wifiWith(list, "x", "short").problem == "a Wi-Fi password is 8–63 characters (or none for an open network)")
    #expect(Core.wifiWith(list, "", "12345678").problem == "the network name must be 1–32 bytes")
    #expect(Core.commandRefusal("wifi_add", "ws") == "wifi_add needs the bearer token: use POST /api/cmd")
}

// MARK: - feeds_core.lua (the knob's feed apps) — FeedsCore

@Test("todoItems: top-level open items only, bold title, detail, the given mark") func todoItems() {
    let text = "# Todo\n\n- [ ] **Queue app** — build it\n  - [ ] Phase 1 — nested\n- [x] **Done** — no\n" +
        "- [ ] plain item with `code`\n- [ ] **Given** — x " + FeedsCore.MARK + " 21:05\n"
    let items = FeedsCore.todoItems(text)
    #expect(items.count == 3, "count")
    guard items.count == 3 else { return }
    #expect(items[0].title == "Queue app"); #expect(items[0].detail == "build it"); #expect(items[0].line == 3)
    #expect(items[1].title == "plain item with code"); #expect(items[1].detail == "")
    #expect(items[2].title == "Given"); #expect(items[2].given == "21:05"); #expect(items[2].detail == "x")
    #expect(FeedsCore.todoItems(String(repeating: "- [ ] a\n", count: 40)).count == FeedsCore.QUEUE_MAX, "capped")
}

@Test("markGiven: marks the line, finds a moved item, replaces an old mark") func markGiven() {
    let mark = FeedsCore.MARK
    let text = "# T\n- [ ] **A** — one\n- [ ] **B** — two\n"
    let out = FeedsCore.markGiven(text, 3, "B", "10:00").text
    #expect(out == "# T\n- [ ] **A** — one\n- [ ] **B** — two " + mark + " 10:00\n")
    let moved = FeedsCore.markGiven("new line\n" + text, 3, "B", "10:01").text ?? ""
    #expect(moved.components(separatedBy: mark).count - 1 == 1, "one mark")
    #expect(moved.contains("B** — two " + mark + " 10:01\n"))
    let again = FeedsCore.markGiven(out, 3, "B", "11:00").text ?? ""
    #expect(again.contains("B** — two " + mark + " 11:00\n"))
    #expect(!again.contains("10:00"))
    #expect(FeedsCore.markGiven(text, 2, "Z", "x").problem == "item not found")
}

@Test("appendItem: at the end, a newline first when missing") func appendItem() {
    #expect(FeedsCore.appendItem("# T\n- [ ] **A**", "нова задача").text == "# T\n- [ ] **A**\n- [ ] **нова задача**\n")
    #expect(FeedsCore.appendItem("", "x").text == "- [ ] **x**\n")
    #expect(FeedsCore.appendItem("a", "  ").problem == "empty item")
}

@Test("gitStatusOf / numstatOf / tokens / pathOf / repoRootOf / chunks") func gitStatusOf() {
    let s = FeedsCore.gitStatusOf("# branch.oid abc\n# branch.head main\n# branch.upstream origin/main\n# branch.ab +2 -1\n" +
        "1 .M N... 100644 100644 100644 a b f.lua\n? new.txt\n")
    #expect(s.branch == "main"); #expect(s.ahead == 2); #expect(s.behind == 1); #expect(s.dirty == 2); #expect(s.upstream == "origin/main")
    let files = FeedsCore.numstatOf("3\t1\ta.lua\n10\t0\tb.cpp\n-\t-\timg.png\n", "n.txt\n")
    #expect(files.first?.path == "b.cpp"); #expect(files.count == 4); #expect((files.last?.add ?? 1) + (files.last?.del ?? 1) == 0)
    #expect(FeedsCore.tokens(357493) == "357k"); #expect(FeedsCore.tokens(1000000) == "1M"); #expect(FeedsCore.tokens(1500000) == "1.5M")
    #expect(FeedsCore.pathOf("uuid::/Users/x/repo") == "/Users/x/repo"); #expect(FeedsCore.pathOf("nope") == nil)
    #expect(FeedsCore.repoRootOf("/Users/x/repo/.git\n") == "/Users/x/repo")
    let c = FeedsCore.chunks("Один два три. Чотири п'ять шість сім вісім.", 14)
    #expect(c.first == "Один два три."); #expect(c.count >= 2)
    #expect(FeedsCore.duration(47, true) == "47 хв"); #expect(FeedsCore.duration(125, false) == "2 h 05")
}

// MARK: - Signed knob requests (.work/plans/knob-device-key.md)

private let KEY = String(repeating: "ab", count: 32)
private let KID = String(Hash.sha256Hex(KEY).prefix(8))

private func signedReq(method: String = "GET", target: String = "/api/state", body: String = "", time: String = "1000",
                       nonce: String = "0123456789abcdef", sig: String? = nil, id: String? = nil) -> SignedRequest
{
    let sig = sig ?? Hash.hmacSHA256Hex(key: KEY, Core.signedText(method, target, time, nonce, Hash.sha256Hex(body)))
    return SignedRequest(method: method, target: target,
                         headers: ["X-Clawd-Device": id ?? KID, "X-Clawd-Time": time, "X-Clawd-Nonce": nonce, "x-clawd-sig": sig],
                         body: body)
}

private func check(_ req: SignedRequest, _ seen: inout [String: Double]) -> (id: String?, reason: String?) {
    Core.signedBy(req, [KID: KEY], 1000, &seen)
}

private func check(_ req: SignedRequest) -> (id: String?, reason: String?) {
    var seen = [String: Double]()
    return check(req, &seen)
}

@Test("signedBy accepts a fresh request from an enrolled knob") func signedByAccepts() {
    #expect(check(signedReq()).id == KID)
}

@Test("signedBy refuses a replayed nonce") func signedByReplay() {
    var seen = [String: Double]()
    #expect(check(signedReq(), &seen).id == KID)
    #expect(check(signedReq(), &seen).reason == "replayed")
}

@Test("signedBy refuses an old time, a wrong signature, an unknown knob, no headers") func signedByRefuses() {
    #expect(check(signedReq(time: "800")).reason == "stale time")
    #expect(check(signedReq(sig: String(repeating: "0", count: 64))).reason == "bad signature")
    #expect(check(signedReq(id: "deadbeef")).reason == "unknown device")
    #expect(check(SignedRequest(method: "GET", target: "/api/state", headers: [:])).reason == "unsigned")
}

@Test("signedBy binds the body and the target") func signedByBinds() {
    var req = signedReq(method: "POST", target: "/api/cmd", body: #"{"cmd":"go"}"#)
    req.body = Data(#"{"cmd":"say","text":"rm -rf"}"#.utf8)
    #expect(check(req).reason == "bad signature")
    var moved = signedReq()
    moved.target = "/api/firmware"
    #expect(check(moved).reason == "bad signature")
}

@Test("enrolProblem wants 64 hex and the matching id") func enrolProblemCases() {
    #expect(Core.enrolProblem(["id": .string(KID), "key": .string(KEY)]) == nil)
    #expect(Core.enrolProblem(["id": "00000000", "key": .string(KEY)]) == "the id does not match the key")
    #expect(Core.enrolProblem(["id": .string(KID), "key": "short"]) == "the key must be 64 hex characters")
}

// MARK: - Extra (not in the Lua suite)

/// The Lua suite builds its expected signatures with hs.hash, so the ports above would pass with any consistent hash.
/// These vectors were computed with `shasum -a 256` and `openssl dgst -sha256 -hmac`, pinning the lowercase hex and
/// the HMAC key as the key text's bytes.
@Test("extra: SHA-256 and HMAC-SHA256 hex match known vectors") func hashVectors() {
    #expect(Hash.sha256Hex(KEY) == "271a413bd339c5709fdceaec41f14f11e9fbfb5042d72d331c65f32b284cd09a")
    #expect(KID == "271a413b")
    #expect(Hash.sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    let text = Core.signedText("GET", "/api/state", "1000", "0123456789abcdef", Hash.sha256Hex(""))
    #expect(Hash.hmacSHA256Hex(key: KEY, text) == "c2291296671e88679182089170c033b52b4d8613f7772a46bb02cd97023a65ae")
}

/// Real inputs arrive through JSONDecoder and outputs leave through JSONEncoder; the ported tests build JSON from
/// literals, so this pins the decoder's types and the encoded shapes.
@Test("extra: JSON decodes by type and outputs encode in the Lua shapes") func jsonRoundTrip() throws {
    let decoded = try JSONDecoder().decode(JSON.self, from: Data(#"{"t":true,"one":1,"f":1.5,"s":"4","n":null,"a":[],"o":{}}"#.utf8))
    #expect(decoded["t"] == .bool(true)); #expect(decoded["one"] == .number(1)); #expect(decoded["f"] == .number(1.5))
    #expect(decoded["s"] == .string("4")); #expect(decoded["n"] == nil)
    #expect(decoded["a"] == .array([])); #expect(decoded["o"] == .object([:]))

    let inmute = try JSONDecoder().decode(JSON.self, from: Data(#"{"action":"inmute","value":1}"#.utf8))
    #expect(Core.macProblem(inmute) == "inmute takes a boolean value")
    let answer = try JSONDecoder().decode(JSON.self, from: Data(#"{"id":"a","itemId":"i","revision":true,"optionId":"o"}"#.utf8))
    #expect(Core.answerProblem(answer) == "answer needs the question's revision")

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    func text<T: Encodable>(_ value: T) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
    #expect(try text(Worktree(id: "w1", name: "main", branch: "main")) == #"{"active":false,"agents":[],"branch":"main","id":"w1","name":"main"}"#)
    #expect(try text(Span(600, 601, "w")) == #"[600,601,"w"]"#)
    #expect(try text(Agent(id: "a", since: 1000)).contains(#""since":1000}"#))
    let q = try #require(Core.questionOf(["itemId": "i", "revision": 2, "text": "t", "options": []]))
    #expect(try text(q) == #"{"answerable":false,"groupAnswerable":false,"itemId":"i","options":[],"revision":2,"text":"t"}"#)
    let day = try JSONDecoder().decode(Day.self, from: Data(#"{"date":"2026-12-28","rows":[],"waiting":[[1,2,"a"]]}"#.utf8))
    #expect(day.rows.isEmpty); #expect(day.waiting == [Span(1, 2, "a")]); #expect(day.working.isEmpty)
}
