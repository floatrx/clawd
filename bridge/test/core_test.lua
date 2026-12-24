--- Tests for bridge/core.lua. Pure Lua: runs inside Hammerspoon's Lua 5.4 but starts no server and
--- presses no keys. Run with bridge/test/run.sh.

local DIR = debug.getinfo(1, "S").source:match("^@(.*/)")
local core = dofile(DIR .. "../core.lua")

local passed, failed, notes = 0, 0, {}

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
  else
    failed = failed + 1
    notes[#notes + 1] = "FAIL " .. name .. ": " .. tostring(err)
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", label or "value", tostring(expected), tostring(actual)), 2)
  end
end

--- A fake `orca worktree ps --json` document.
local function psDoc(worktrees) return { result = { worktrees = worktrees } } end

local function agent(paneKey, state, extra)
  local a = { paneKey = paneKey, agentType = "claude", state = state, stateStartedAt = 1000 }
  for k, v in pairs(extra or {}) do a[k] = v end
  return a
end

-- bucket ---------------------------------------------------------------------------------------

test("bucket maps Orca's four states", function()
  eq(core.bucket("working"), "working")
  eq(core.bucket("done"), "done")
  eq(core.bucket("blocked"), "attention")
  eq(core.bucket("waiting"), "attention")
end)

test("bucket: unknown or missing state is idle", function()
  eq(core.bucket(nil), "idle")
  eq(core.bucket("unverifiable"), "idle")
  eq(core.bucket(42), "idle")
end)

-- clip -----------------------------------------------------------------------------------------

test("clip collapses whitespace onto one line", function()
  eq(core.clip("  a\n\n b\tc  ", 90), "a b c")
end)

test("clip cuts at the limit and adds an ellipsis", function()
  eq(core.clip("abcdef", 3), "abc…")
  eq(core.clip("abc", 3), "abc")
end)

test("clip never cuts inside a UTF-8 character", function()
  eq(core.clip("привіт", 2), "пр…")
end)

test("clip turns non-strings into an empty string", function()
  eq(core.clip(nil, 5), "")
  eq(core.clip({}, 5), "")
end)

-- worktreesOf ----------------------------------------------------------------------------------

test("worktreesOf maps worktree and agent fields", function()
  local list = core.worktreesOf(psDoc({
    { worktreeId = "w1", displayName = "main", repo = "orca-deck", branch = "refs/heads/main", isActive = true,
      status = "ok", agents = { agent("structured-agent-session:1", "working", { toolName = "Bash", prompt = "do it",
        lastAssistantMessage = "on it", interrupted = false }) } },
  }))
  eq(#list, 1, "worktrees")
  local w = list[1]
  eq(w.id, "w1"); eq(w.name, "main"); eq(w.repo, "orca-deck"); eq(w.branch, "main", "branch")
  eq(w.active, true); eq(w.status, "ok")
  local a = w.agents[1]
  eq(a.id, "structured-agent-session:1"); eq(a.kind, "claude"); eq(a.chat, true, "chat")
  eq(a.state, "working"); eq(a.bucket, "working", "bucket"); eq(a.interrupted, false, "interrupted")
  eq(a.tool, "Bash"); eq(a.prompt, "do it"); eq(a.last, "on it"); eq(a.since, 1000)
end)

test("worktreesOf: name falls back to the repo; a terminal pane is not a chat", function()
  local w = core.worktreesOf(psDoc({ { worktreeId = "w1", repo = "r", agents = { agent("tab:leaf", "done") } } }))[1]
  eq(w.name, "r")
  eq(w.active, false)
  eq(w.agents[1].chat, false)
end)

test("worktreesOf: interrupted is true only when Orca says true", function()
  local w = core.worktreesOf(psDoc({ { worktreeId = "w1", repo = "r", agents = {
    agent("a", "done", { interrupted = true }), agent("b", "done") } } }))[1]
  eq(w.agents[1].interrupted, true)
  eq(w.agents[2].interrupted, false)
end)

test("worktreesOf: the lead is the most urgent agent", function()
  local w = core.worktreesOf(psDoc({ { worktreeId = "w1", repo = "r", agents = {
    agent("a", "done"), agent("b", "working"), agent("c", "blocked"), agent("d", "working") } } }))[1]
  eq(w.lead.id, "c")
end)

test("worktreesOf: lead ties keep Orca's order", function()
  local w = core.worktreesOf(psDoc({ { worktreeId = "w1", repo = "r", agents = {
    agent("a", "done"), agent("b", "working"), agent("c", "working") } } }))[1]
  eq(w.lead.id, "b")
end)

test("worktreesOf: no agents → no lead", function()
  local w = core.worktreesOf(psDoc({ { worktreeId = "w1", repo = "r", agents = {} } }))[1]
  eq(w.lead, nil)
  eq(#w.agents, 0)
end)

test("worktreesOf survives a broken document", function()
  eq(#core.worktreesOf(nil), 0)
  eq(#core.worktreesOf({}), 0)
end)

test("worktreesOf: the name falls back to the id when Orca gives neither name nor repo", function()
  local w = core.worktreesOf(psDoc({ { worktreeId = "w9", agents = {} } }))[1]
  eq(w.name, "w9")
end)

test("worktreesOf drops an agent without a paneKey — clients need an id", function()
  local w = core.worktreesOf(psDoc({ { worktreeId = "w1", repo = "r", agents = {
    { agentType = "claude", state = "working" }, agent("b", "done") } } }))[1]
  eq(#w.agents, 1)
  eq(w.agents[1].id, "b")
  eq(w.lead.id, "b")
end)

-- transitions ----------------------------------------------------------------------------------

local function oneWorktree(...)
  return core.worktreesOf(psDoc({ { worktreeId = "w1", displayName = "main", repo = "r", agents = { ... } } }))
end

test("transitions: an agent's first appearance gives no event", function()
  local events, seen = core.transitions({}, oneWorktree(agent("a", "done")))
  eq(#events, 0)
  eq(seen.a, "done")
end)

test("transitions: working → done gives a done event", function()
  local events = core.transitions({ a = "working" }, oneWorktree(agent("a", "done")))
  eq(#events, 1)
  eq(events[1].kind, "done"); eq(events[1].worktreeId, "w1"); eq(events[1].worktree, "main"); eq(events[1].agentId, "a")
end)

test("transitions: an interrupted working → done gives no event", function()
  local events = core.transitions({ a = "working" }, oneWorktree(agent("a", "done", { interrupted = true })))
  eq(#events, 0)
end)

test("transitions: any bucket → attention gives an attention event", function()
  eq(core.transitions({ a = "working" }, oneWorktree(agent("a", "blocked")))[1].kind, "attention")
  eq(core.transitions({ a = "done" }, oneWorktree(agent("a", "waiting")))[1].kind, "attention")
  eq(core.transitions({ a = "idle" }, oneWorktree(agent("a", "blocked")))[1].kind, "attention")
end)

test("transitions: no event when the bucket stays or moves elsewhere", function()
  eq(#core.transitions({ a = "attention" }, oneWorktree(agent("a", "waiting"))), 0)
  eq(#core.transitions({ a = "done" }, oneWorktree(agent("a", "working"))), 0)
  eq(#core.transitions({ a = "attention" }, oneWorktree(agent("a", "done"))), 0)
  eq(#core.transitions({ a = "idle" }, oneWorktree(agent("a", "done"))), 0)
end)

test("transitions: a vanished agent leaves the map", function()
  local _, seen = core.transitions({ a = "working", gone = "done" }, oneWorktree(agent("a", "working")))
  eq(seen.gone, nil)
  eq(seen.a, "working")
end)

-- event log ------------------------------------------------------------------------------------

test("event log: seq starts at the boot value and grows by 1", function()
  local log = core.newEventLog(5000, 100)
  eq(log.seq, 5000)
  local first = log:add({ kind = "done" }, 777)
  eq(first.seq, 5001); eq(first.at, 777); eq(first.type, "event"); eq(first.v, 1)
  eq(log:add({ kind = "attention" }, 778).seq, 5002)
  eq(log.seq, 5002)
end)

test("event log: after(nil) gives nothing — a fresh client replays no pulses", function()
  local log = core.newEventLog(0, 100)
  log:add({ kind = "done" }, 1)
  eq(#log:after(nil), 0)
end)

test("event log: after(since) gives the events with seq > since", function()
  local log = core.newEventLog(0, 100)
  log:add({ kind = "done" }, 1); log:add({ kind = "attention" }, 2); log:add({ kind = "done" }, 3)
  local events = log:after(1)
  eq(#events, 2); eq(events[1].seq, 2); eq(events[2].seq, 3)
  eq(#log:after(3), 0)
end)

test("event log: since ahead of seq gives nothing", function()
  local log = core.newEventLog(0, 100)
  log:add({ kind = "done" }, 1)
  eq(#log:after(99), 0)
end)

test("event log keeps only the newest `capacity` events", function()
  local log = core.newEventLog(0, 3)
  for i = 1, 5 do log:add({ kind = "done" }, i) end
  local events = log:after(0)
  eq(#events, 3); eq(events[1].seq, 3); eq(events[3].seq, 5)
end)

-- HTTP helpers ---------------------------------------------------------------------------------

test("parseTarget splits the path and the query", function()
  local route, query = core.parseTarget("/api/state?since=12&x=a%20b")
  eq(route, "/api/state"); eq(query.since, "12"); eq(query.x, "a b")
  route, query = core.parseTarget("/api/ping")
  eq(route, "/api/ping"); eq(next(query), nil)
end)

test("authorized: Bearer token in any header case", function()
  eq(core.authorized({ Authorization = "Bearer s3cret" }, "s3cret"), true)
  eq(core.authorized({ authorization = "Bearer s3cret" }, "s3cret"), true)
  eq(core.authorized({ AUTHORIZATION = "bearer s3cret" }, "s3cret"), true)
end)

test("authorized: wrong, missing or non-Bearer credentials fail", function()
  eq(core.authorized({ Authorization = "Bearer nope" }, "s3cret"), false)
  eq(core.authorized({}, "s3cret"), false)
  eq(core.authorized(nil, "s3cret"), false)
  eq(core.authorized({ Authorization = "Basic s3cret" }, "s3cret"), false)
end)

test("authorized: an empty configured token never authorizes", function()
  eq(core.authorized({ Authorization = "Bearer " }, ""), false)
  eq(core.authorized({ Authorization = "Bearer x" }, nil), false)
end)

-- ntfy -----------------------------------------------------------------------------------------

test("ntfyMessage: attention is high priority 'needs you'", function()
  local m = core.ntfyMessage({ kind = "attention", worktree = "main" }, "orca-deck", "topic-x")
  eq(m.topic, "topic-x"); eq(m.title, "main · orca-deck"); eq(m.message, "needs you")
  eq(m.tags[1], "warning"); eq(m.priority, 4)
end)

test("ntfyMessage: done is default priority 'done'", function()
  local m = core.ntfyMessage({ kind = "done", worktree = "orca-deck" }, "orca-deck", "t")
  eq(m.title, "orca-deck", "title without a repeated repo"); eq(m.message, "done")
  eq(m.tags[1], "white_check_mark"); eq(m.priority, 3)
end)

test("ntfyMessage carries exactly topic, title, message, tags, priority", function()
  local m = core.ntfyMessage({ kind = "done", worktree = "w", agentId = "secret-pane", prompt = "secret" }, "r", "t")
  local keys = {}
  for k in pairs(m) do keys[#keys + 1] = k end
  table.sort(keys)
  eq(table.concat(keys, ","), "message,priority,tags,title,topic")
end)

-- agent screen helpers (apex-v2) ---------------------------------------------------------------

test("sessionIdOf reads the session id out of a chat paneKey", function()
  eq(core.sessionIdOf("structured-agent-session-claude_82c20d91_ca03:98df74f5-2373"), "claude_82c20d91_ca03")
  eq(core.sessionIdOf("tab-1:leaf-1"), nil, "a terminal pane has no session id")
  eq(core.sessionIdOf(nil), nil)
end)

test("sessionIdOf accepts only safe ids — they become file names", function()
  eq(core.sessionIdOf("structured-agent-session-../../etc:x"), nil)
end)

test("parseVariants keeps the non-empty trimmed lines, at most 5", function()
  local v = core.parseVariants("  run the tests \n\nswitch task\n")
  eq(#v, 2); eq(v[1], "run the tests"); eq(v[2], "switch task")
  eq(#core.parseVariants(nil), 0)
  eq(#core.parseVariants("a\nb\nc\nd\ne\nf\ng"), 5)
end)

test("usesVariants: one variant verbatim, or a numbered list that carries some", function()
  local v = { "commit it", "run e2e" }
  eq(core.usesVariants("commit it", v), true)
  eq(core.usesVariants("1. commit it\n2. run e2e", v), true)
  eq(core.usesVariants("something else", v), false)
  eq(core.usesVariants("commit it", {}), false)
  eq(core.usesVariants(nil, v), false)
end)

test("stripNextLines removes the trailing run of Next lines", function()
  local m = "Done.\n\nNext: `commit it`\n\nNext: `run e2e`\n"
  eq(core.stripNextLines(m), "Done.")
end)

test("stripNextLines keeps Next lines that are not trailing", function()
  local m = "Example: Next: `x` in the middle\nReal end."
  eq(core.stripNextLines(m), m)
  eq(core.stripNextLines(nil), "")
end)

test("sayProblem validates the say command", function()
  eq(core.sayProblem({ id = "a", text = "hi" }), nil)
  eq(core.sayProblem({ id = "a", text = "   " }), "say needs text")
  eq(core.sayProblem({ text = "hi" }), "say needs an agent id")
  eq(core.sayProblem({ id = "a", text = string.rep("x", 2001) }), "text is longer than 2000 characters")
end)

test("agentById finds the agent and its worktree", function()
  local list = core.worktreesOf(psDoc({ { worktreeId = "w1", displayName = "main", repo = "r", agents = { agent("x:1", "done") } } }))
  local a, w = core.agentById(list, "x:1")
  eq(a.id, "x:1"); eq(w.id, "w1")
  eq(core.agentById(list, "nope"), nil)
end)

test("commandRefusal: say needs the token, so the unauthenticated websocket may not say", function()
  eq(core.commandRefusal("say", "ws"), "say needs the bearer token: use POST /api/cmd")
  eq(core.commandRefusal("say", "http 192.168.31.83"), nil)
  eq(core.commandRefusal("go", "ws"), nil)
end)

test("commandRefusal: mac needs the token too (any web page can open the websocket)", function()
  eq(core.commandRefusal("mac", "ws"), "mac needs the bearer token: use POST /api/cmd")
  eq(core.commandRefusal("mac", "http 127.0.0.1"), nil)
end)

test("macProblem: known actions; volume takes a step within ±100", function()
  eq(core.macProblem({ action = "play" }), nil)
  eq(core.macProblem({ action = "mute" }), nil)
  eq(core.macProblem({ action = "volume", value = -2 }), nil)
  eq(core.macProblem({ action = "volume", value = "4" }), nil)
  eq(core.macProblem({ action = "volume" }), "volume needs a value step from -100 to 100")
  eq(core.macProblem({ action = "volume", value = 101 }), "volume needs a value step from -100 to 100")
  eq(core.macProblem({ action = "shutdown" }), "mac needs action volume|mute|play|next|prev|inmute|involume")
  eq(core.macProblem({ action = "inmute" }), nil)
  eq(core.macProblem({ action = "inmute", value = true }), nil)
  eq(core.macProblem({ action = "inmute", value = "yes" }), "inmute takes a boolean value")
  eq(core.macProblem({ action = "involume", value = -3 }), nil)
  eq(core.macProblem({ action = "involume" }), "volume needs a value step from -100 to 100")
end)

test("nowPlayingOf: source and title; a browser tab loses its count and the site name", function()
  local p = core.nowPlayingOf("YouTube\t(3) Lynnic - Gravity (Live Performance) - YouTube\n")
  eq(p.source, "YouTube")
  eq(p.title, "Lynnic - Gravity (Live Performance)")
  eq(core.nowPlayingOf("Music\tSong — Artist").title, "Song — Artist")
  eq(core.nowPlayingOf(""), nil)
  eq(core.nowPlayingOf(nil), nil)
end)

test("jogProblem: known modes, a whole step within the batch limit; only zoom resets", function()
  eq(core.jogProblem({ mode = "undo", value = -3 }), nil)
  eq(core.jogProblem({ mode = "scroll", value = "5" }), nil)
  eq(core.jogProblem({ mode = "zoom", reset = true }), nil)
  eq(core.jogProblem({ mode = "tab", reset = true }), "only zoom resets")
  eq(core.jogProblem({ mode = "undo", value = 0 }), "jog needs a whole value from -20 to 20")
  eq(core.jogProblem({ mode = "undo", value = 21 }), "jog needs a whole value from -20 to 20")
  eq(core.jogProblem({ mode = "undo", value = 1.5 }), "jog needs a whole value from -20 to 20")
  eq(core.jogProblem({ mode = "rm" }), "jog needs mode scroll|undo|tab|zoom|frame")
  eq(core.commandRefusal("jog", "ws"), "jog needs the bearer token: use POST /api/cmd")
end)

test("claudeUsageOf: rounded percents and reset times; nil without either window", function()
  local u = core.claudeUsageOf({ five_hour = { utilization = 34.4, resets_at = "2026-11-14T20:00:00Z" },
    seven_day = { utilization = 76.6, resets_at = "2026-11-16T09:00:00Z" } })
  eq(u.session, 34)
  eq(u.week, 77)
  eq(u.weekResets, "2026-11-16T09:00:00Z")
  eq(core.claudeUsageOf({ five_hour = { utilization = 5 } }).week, nil)
  eq(core.claudeUsageOf({ foo = 1 }), nil)
  eq(core.claudeUsageOf(nil), nil)
end)

test("claudeUsageOf: severity, per-model limits and the week's breakdown (non-zero rows)", function()
  local u = core.claudeUsageOf({ seven_day = { utilization = 80 },
    limits = { { kind = "weekly_all", severity = "warning", percent = 80 },
      { kind = "weekly_scoped", percent = 0, scope = { model = { display_name = "Fable" } } } },
    seven_day_breakdown = { rows = { { key = "claude_code", display_name = "Claude Code", percent = 41 },
      { key = "chat", display_name = "Chats", percent = 0 }, { key = "cowork", display_name = "Cowork", percent = 59 } } } })
  eq(u.weekSeverity, "warning")
  eq(u.models[1].name, "Fable")
  eq(u.models[1].percent, 0)
  eq(#u.breakdown, 2)
  eq(u.breakdown[2].name, "Cowork")
end)

test("credentialServices: the config dir's hashed service first, then the default", function()
  local s = core.credentialServices("/x/home", function() return "abcdef0123456789" end)
  eq(s[1], "Claude Code-credentials-abcdef01")
  eq(s[2], "Claude Code-credentials")
  eq(#core.credentialServices(nil, function() return "" end), 1)
end)

test("focusShortcut: on / off map to the two Shortcuts; anything else is refused", function()
  eq(core.focusShortcut({ on = true }), "Knob Focus On")
  eq(core.focusShortcut({ on = false }), "Knob Focus Off")
  local name, problem = core.focusShortcut({ on = "yes" })
  eq(name, nil)
  eq(problem, "focus needs on: true|false")
  eq(core.commandRefusal("focus", "ws"), "focus needs the bearer token: use POST /api/cmd")
end)

test("dayUpdate: spans grow while the state holds, split on a change or a gap; done is not kept", function()
  local day = {}
  local function wt(bucket) return { { id = "w1", repo = "deck", name = "main", agents = { { bucket = bucket } } } } end
  core.dayUpdate(day, wt("working"), 600)
  core.dayUpdate(day, wt("working"), 601)
  core.dayUpdate(day, wt("attention"), 602)
  core.dayUpdate(day, wt("attention"), 604)   -- a 2 min gap still grows
  core.dayUpdate(day, wt("done"), 605)        -- not kept
  core.dayUpdate(day, wt("working"), 640)     -- a new span after the gap
  local spans = day.rows.w1.spans
  eq(#spans, 3)
  eq(spans[1][1], 600) eq(spans[1][2], 601) eq(spans[1][3], "w")
  eq(spans[2][1], 602) eq(spans[2][2], 604) eq(spans[2][3], "a")
  eq(core.spanMinutes(day.waiting), 3)
  local view = core.dayView(day, 641, 6)
  eq(view.rows[1].name, "deck")
  eq(view.waited, 3)
  eq(view.worked, 3)
end)

test("cpuPercent: busy share between two samples; nil without a previous one", function()
  eq(core.cpuPercent(nil, { active = 10, idle = 90 }), nil)
  eq(core.cpuPercent({ active = 100, idle = 900 }, { active = 130, idle = 970 }), 30)
  eq(core.cpuPercent({ active = 5, idle = 5 }, { active = 5, idle = 5 }), nil)
end)

test("commandRefusal: answer needs the token too", function()
  eq(core.commandRefusal("answer", "ws"), "answer needs the bearer token: use POST /api/cmd")
  eq(core.commandRefusal("answer", "http 192.168.31.83"), nil)
end)

test("answerProblem validates the answer command", function()
  local ok = { id = "a", itemId = "orca:claude-prompt%3Ax", revision = 1, optionId = "q1:choice-2" }
  eq(core.answerProblem(ok), nil)
  eq(core.answerProblem({ itemId = "i", revision = 1, optionId = "o" }), "answer needs an agent id")
  eq(core.answerProblem({ id = "a", revision = 1, optionId = "o" }), "answer needs the question's item id")
  eq(core.answerProblem({ id = "a", itemId = "i", revision = 0, optionId = "o" }), "answer needs the question's revision")
  eq(core.answerProblem({ id = "a", itemId = "i", revision = 1.5, optionId = "o" }), "answer needs the question's revision")
  eq(core.answerProblem({ id = "a", itemId = "i", revision = 1 }), "answer needs an option id")
  eq(core.answerProblem({ id = "a", itemId = "i", revision = 1, optionId = string.rep("x", 1025) }), "answer needs an option id")
end)

test("questionOf keeps a well-formed question and clips its texts", function()
  local q = core.questionOf({ itemId = "i", revision = 2, text = "Which colour?", header = "Colour", answerable = true,
    options = { { id = "q1:choice-1", label = "red" }, { id = "q1:choice-2", label = string.rep("g", 300) } } })
  eq(q.itemId, "i"); eq(q.revision, 2); eq(q.text, "Which colour?"); eq(q.header, "Colour"); eq(q.answerable, true)
  eq(#q.options, 2); eq(q.options[1].id, "q1:choice-1")
  eq(utf8.len(q.options[2].label) <= 121, true)
end)

test("questionOf: no question, a broken one, or one without options is not answerable", function()
  eq(core.questionOf(nil), nil)
  eq(core.questionOf({ text = "no item id", revision = 1, options = {} }), nil)
  local free = core.questionOf({ itemId = "i", revision = 1, text = "Say something", options = {}, answerable = true })
  eq(free.answerable, false)
  local many = {}
  for n = 1, 12 do many[n] = { id = "o" .. n, label = "l" .. n } end
  eq(#core.questionOf({ itemId = "i", revision = 1, text = "t", options = many, answerable = true }).options, core.QUESTION_OPTIONS_MAX)
end)

test("lanURLs: private IPv4 on en* interfaces, the primary first; loopback, VPN, link-local and IPv6 skipped", function()
  local interfaces = {
    lo0 = { "::1%lo0", "127.0.0.1" },
    en0 = { "192.168.2.109", "fe80::1ccc:1cd5:1d43:b30a%en0" },
    en7 = { "10.0.0.5" },
    en1 = { "169.254.3.3" },
    utun3 = { "100.64.1.2" },
    en9 = { "203.0.113.5" },
  }
  local urls = core.lanURLs(interfaces, "en0", 7353)
  eq(#urls, 2); eq(urls[1], "http://192.168.2.109:7353"); eq(urls[2], "http://10.0.0.5:7353")
  eq(core.lanURLs(interfaces, "en7", 7353)[1], "http://10.0.0.5:7353")
  eq(#core.lanURLs({ en0 = { "172.20.1.4" }, en2 = { "172.32.0.1" } }, nil, 7353), 1)
  eq(#core.lanURLs({}, nil, 7353), 0)
end)

-- prompts ------------------------------------------------------------------------------------

test("promptsOf: trims to the limits, defaults when unusable", function()
  eq(core.promptsOf(nil), core.DEFAULT_PROMPTS)
  eq(core.promptsOf({ { name = "x", prompts = { "", "  " } } }), core.DEFAULT_PROMPTS)
  local long = string.rep("я", core.PROMPT_MAX + 1)
  local out = core.promptsOf({ { name = "A", prompts = { "так", 3, long, "ні" } }, { name = 5, prompts = { "x" } } })
  eq(#out, 1); eq(out[1].name, "A"); eq(#out[1].prompts, 2); eq(out[1].prompts[2], "ні")
end)

-- PR radar -----------------------------------------------------------------------------------

local function prNode(repo, number, state, extra)
  local node = { number = number, title = "t" .. number, url = "https://github.com/" .. repo .. "/pull/" .. number,
    isDraft = false, reviewDecision = nil, repository = { nameWithOwner = repo },
    commits = { nodes = { { commit = { statusCheckRollup = state and { state = state } or nil, checkSuites = { nodes = {} } } } } } }
  for k, v in pairs(extra or {}) do node[k] = v end
  return node
end

test("prsOf: review requests first, failing before green, no checks is none", function()
  local failing = prNode("o/a", 2, "FAILURE")
  failing.commits.nodes[1].commit.checkSuites.nodes = { { conclusion = "FAILURE", workflowRun = { databaseId = 77 } },
    { conclusion = "SUCCESS", workflowRun = { databaseId = 78 } } }
  local doc = { data = {
    viewer = { pullRequests = { nodes = { prNode("o/a", 1, "SUCCESS"), failing, prNode("o/b", 3, nil), prNode("o/c", 9, "PENDING") } } },
    search = { nodes = { prNode("o/z", 5, "SUCCESS", { reviewDecision = "APPROVED" }), {} } },
  } }
  local prs = core.prsOf(doc)
  eq(#prs, 5)
  eq(prs[1].key, "o/z#5"); eq(prs[1].mine, false); eq(prs[1].review, "approved")
  eq(prs[2].key, "o/a#2"); eq(prs[2].checks, "fail"); eq(#prs[2].failedRuns, 1); eq(prs[2].failedRuns[1], 77)
  eq(prs[3].checks, "run"); eq(prs[4].key, "o/a#1"); eq(prs[5].checks, "none")
  eq(core.prsOf({ errors = {} }), nil)
end)

test("prProblem: only PRs the radar knows; rerun needs a failed run", function()
  local prs = { { key = "o/a#2", url = "https://github.com/o/a/pull/2", failedRuns = { 77 } },
    { key = "o/a#1", url = "https://evil.example/x", failedRuns = {} } }
  local problem, pr = core.prProblem({ action = "open", n = "o/a#2" }, prs)
  eq(problem, nil); eq(pr.key, "o/a#2")
  eq(core.prProblem({ action = "rerun", n = "o/a#2" }, prs), nil)
  eq(core.prProblem({ action = "rerun", n = "o/a#1" }, prs), "no failed run to re-run")
  eq(core.prProblem({ action = "open", n = "o/a#1" }, prs), "no GitHub URL")
  eq(core.prProblem({ action = "open", n = "x/y#1" }, prs), "unknown PR")
  eq(core.prProblem({ action = "merge", n = "o/a#2" }, prs), "pr needs action open|rerun")
  eq(core.commandRefusal("pr", "ws"), "pr needs the bearer token: use POST /api/cmd")
end)

test("answerProblem: a group of answers instead of one option", function()
  local base = { id = "a", itemId = "i", revision = 1 }
  local function with(answers) local m = { id = base.id, itemId = base.itemId, revision = base.revision, answers = answers } return m end
  eq(core.answerProblem(with({ { questionId = "q1", optionIds = { "o1", "o2" } }, { questionId = "q2", optionIds = { "x" } } })), nil)
  eq(core.answerProblem(with({})), "answers needs one entry per question")
  eq(core.answerProblem(with({ { questionId = "q1", optionIds = {} } })), "each answer needs a question id and its option ids")
  eq(core.answerProblem(with({ { optionIds = { "o" } } })), "each answer needs a question id and its option ids")
end)

test("questionOf: every question for the group, groupAnswerable only when all have options", function()
  local raw = { itemId = "i", revision = 2, text = "A?", options = { { id = "a1", label = "x" } }, answerable = false,
    groupAnswerable = true, questions = {
      { id = "q1", text = "A?", multiSelect = true, options = { { id = "a1", label = "x" }, { id = "a2", label = "y" } } },
      { id = "q2", text = "B?", options = { { id = "b1", label = "z" } } } } }
  local q = core.questionOf(raw)
  eq(#q.questions, 2); eq(q.questions[1].multiSelect, true); eq(#q.questions[1].options, 2); eq(q.groupAnswerable, true)
  raw.questions[2].options = {}
  eq(core.questionOf(raw).groupAnswerable, false)
  raw.questions = nil
  eq(core.questionOf(raw).questions, nil); eq(core.questionOf(raw).groupAnswerable, false)
end)

test("wifiOf: WPA rules, no duplicates, at most 8", function()
  local out = core.wifiOf({ { ssid = "home", pass = "12345678" }, { ssid = "home", pass = "other123" },
    { ssid = "open" }, { ssid = "short", pass = "1234" }, { ssid = string.rep("x", 33), pass = "12345678" }, 5 })
  eq(#out, 2); eq(out[1].ssid, "home"); eq(out[1].pass, "12345678"); eq(out[2].ssid, "open"); eq(out[2].pass, "")
  local many = {}
  for i = 1, 12 do many[i] = { ssid = "n" .. i, pass = "12345678" } end
  eq(#core.wifiOf(many), core.WIFI_MAX)
  eq(#core.wifiOf(nil), 0)
end)

test("wifiWith: adds first, replaces the same SSID, checks WPA rules", function()
  local list = { { ssid = "home", pass = "12345678" }, { ssid = "cafe", pass = "abcdefgh" } }
  local out = core.wifiWith(list, "cafe", "newpass12")
  eq(#out, 2); eq(out[1].ssid, "cafe"); eq(out[1].pass, "newpass12"); eq(out[2].ssid, "home")
  local _, problem = core.wifiWith(list, "x", "short")
  eq(problem, "a Wi-Fi password is 8–63 characters (or none for an open network)")
  eq(select(2, core.wifiWith(list, "", "12345678")), "the network name must be 1–32 bytes")
  eq(core.commandRefusal("wifi_add", "ws"), "wifi_add needs the bearer token: use POST /api/cmd")
end)

-- feeds_core.lua (the knob's feed apps)
local fc = dofile(DIR .. "../feeds_core.lua")

test("todoItems: top-level open items only, bold title, detail, the given mark", function()
  local text = "# Todo\n\n- [ ] **Queue app** — build it\n  - [ ] Phase 1 — nested\n- [x] **Done** — no\n" ..
    "- [ ] plain item with `code`\n- [ ] **Given** — x " .. fc.MARK .. " 21:05\n"
  local items = fc.todoItems(text)
  eq(#items, 3, "count")
  eq(items[1].title, "Queue app"); eq(items[1].detail, "build it"); eq(items[1].line, 3)
  eq(items[2].title, "plain item with code"); eq(items[2].detail, "")
  eq(items[3].title, "Given"); eq(items[3].given, "21:05"); eq(items[3].detail, "x")
  eq(#fc.todoItems(string.rep("- [ ] a\n", 40)), fc.QUEUE_MAX, "capped")
end)

test("markGiven: marks the line, finds a moved item, replaces an old mark", function()
  local text = "# T\n- [ ] **A** — one\n- [ ] **B** — two\n"
  local out = fc.markGiven(text, 3, "B", "10:00")
  eq(out, "# T\n- [ ] **A** — one\n- [ ] **B** — two " .. fc.MARK .. " 10:00\n")
  local moved = fc.markGiven("new line\n" .. text, 3, "B", "10:01")
  eq(select(2, moved:gsub(fc.MARK, "")), 1, "one mark")
  eq(moved:match("B[^\n]*"), "B** — two " .. fc.MARK .. " 10:01")
  local again = fc.markGiven(out, 3, "B", "11:00")
  eq(again:match("B[^\n]*"), "B** — two " .. fc.MARK .. " 11:00")
  eq(select(2, fc.markGiven(text, 2, "Z", "x")), "item not found")
end)

test("appendItem: at the end, a newline first when missing", function()
  eq(fc.appendItem("# T\n- [ ] **A**", "нова задача"), "# T\n- [ ] **A**\n- [ ] **нова задача**\n")
  eq(fc.appendItem("", "x"), "- [ ] **x**\n")
  eq(select(2, fc.appendItem("a", "  ")), "empty item")
end)

test("gitStatusOf / numstatOf / tokens / pathOf / repoRootOf / chunks", function()
  local s = fc.gitStatusOf("# branch.oid abc\n# branch.head main\n# branch.upstream origin/main\n# branch.ab +2 -1\n" ..
    "1 .M N... 100644 100644 100644 a b f.lua\n? new.txt\n")
  eq(s.branch, "main"); eq(s.ahead, 2); eq(s.behind, 1); eq(s.dirty, 2); eq(s.upstream, "origin/main")
  local files = fc.numstatOf("3\t1\ta.lua\n10\t0\tb.cpp\n-\t-\timg.png\n", "n.txt\n")
  eq(files[1].path, "b.cpp"); eq(#files, 4); eq(files[4].add + files[4].del, 0)
  eq(fc.tokens(357493), "357k"); eq(fc.tokens(1000000), "1M"); eq(fc.tokens(1500000), "1.5M")
  eq(fc.pathOf("uuid::/Users/x/repo"), "/Users/x/repo"); eq(fc.pathOf("nope"), nil)
  eq(fc.repoRootOf("/Users/x/repo/.git\n"), "/Users/x/repo")
  local c = fc.chunks("Один два три. Чотири п'ять шість сім вісім.", 14)
  eq(c[1], "Один два три."); eq(#c >= 2, true)
  eq(fc.duration(47, true), "47 хв"); eq(fc.duration(125, false), "2 h 05")
end)

-- Signed knob requests (.work/plans/knob-device-key.md). hs.hash gives the real HMAC / SHA-256 here.
local KEY = string.rep("ab", 32)
local KID = hs.hash.SHA256(KEY):sub(1, 8)
local function signedReq(over)
  local r = { method = "GET", target = "/api/state", body = "", time = "1000", nonce = "0123456789abcdef" }
  for k, v in pairs(over or {}) do r[k] = v end
  local sig = r.sig or hs.hash.hmacSHA256(KEY, core.signedText(r.method, r.target, r.time, r.nonce, hs.hash.SHA256(r.body)))
  return { method = r.method, target = r.target, body = r.body,
    headers = { ["X-Clawd-Device"] = r.id or KID, ["X-Clawd-Time"] = r.time, ["X-Clawd-Nonce"] = r.nonce, ["x-clawd-sig"] = sig } }
end
local function check(req, seen) return core.signedBy(req, { [KID] = KEY }, 1000, seen or {}, hs.hash.hmacSHA256, hs.hash.SHA256) end

test("signedBy accepts a fresh request from an enrolled knob", function()
  eq(check(signedReq()), KID)
end)
test("signedBy refuses a replayed nonce", function()
  local seen = {}
  eq(check(signedReq(), seen), KID)
  eq(select(2, check(signedReq(), seen)), "replayed")
end)
test("signedBy refuses an old time, a wrong signature, an unknown knob, no headers", function()
  eq(select(2, check(signedReq({ time = "800" }))), "stale time")
  eq(select(2, check(signedReq({ sig = string.rep("0", 64) }))), "bad signature")
  eq(select(2, check(signedReq({ id = "deadbeef" }))), "unknown device")
  eq(select(2, check({ method = "GET", target = "/api/state", headers = {} })), "unsigned")
end)
test("signedBy binds the body and the target", function()
  local req = signedReq({ method = "POST", target = "/api/cmd", body = '{"cmd":"go"}' })
  req.body = '{"cmd":"say","text":"rm -rf"}'
  eq(select(2, check(req)), "bad signature")
  local moved = signedReq()
  moved.target = "/api/firmware"
  eq(select(2, check(moved)), "bad signature")
end)
test("enrolProblem wants 64 hex and the matching id", function()
  eq(core.enrolProblem({ id = KID, key = KEY }, hs.hash.SHA256), nil)
  eq(core.enrolProblem({ id = "00000000", key = KEY }, hs.hash.SHA256), "the id does not match the key")
  eq(core.enrolProblem({ id = KID, key = "short" }, hs.hash.SHA256), "the key must be 64 hex characters")
end)

return string.format("%d passed, %d failed\n%s", passed, failed, table.concat(notes, "\n"))
