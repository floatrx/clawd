--- orca-deck bridge — protocol v1 (../protocol.md is the contract). Streams Orca's worktree and agent
--- state to clients and turns their commands into Orca's own key presses and RPCs.
--- Autoloaded by ~/.hammerspoon/init.lua (guarded dofile); after editing, reload it with the line below.
---
--- Grown from a snapshot of the spike bridge (owned by another session; never edit the original):
---   /Users/floatrx/orca/workspaces/generic/nursehound/spike/orca-deck/  copied 2026-10-22 22:31
---   (that worktree was deleted 2026-10-26; the spike now lives in ../.work/spike/orca-deck/, local only)
---   bridge.lua 68695f02…  index.html 70460db1… (sha256); reveal.cjs re-copied 23:05 (85cb8874…) and
---   go() ported from the spike's bridge.lua dbecf6b8… (runtime RPCs instead of the Cmd+1…9 search)
---
---   load / reload:  hs -c 'dofile("/Users/floatrx/Projects/Floatrx/clawd/bridge/bridge.lua")' </dev/null
---   stop:           hs -c 'deckBridge.stop()' </dev/null
---   mock:           http://localhost:7352/   floating panel: hs -c 'deckBridge.panel()' </dev/null
---   remote API:     http://<host>:7353/api/*  — /api/* only, never the WebSocket or the mock; the only
---                   port a LAN client or a tunnel may reach. Port 7352 always binds localhost.
---   config:         ~/.config/orca-deck/bridge.json (token, ntfy topic, interface), created on first load
---   tests:          bridge/test/run.sh
---
--- The spike bridge (global orcaDeck, port 7351) presses the same keys: this bridge refuses to start
--- while the spike's server runs.

local DIR = debug.getinfo(1, "S").source:match("^@(.*/)")
local core = dofile(DIR .. "core.lua")
local demo = dofile(DIR .. "demo.lua")
local feedsCore = dofile(DIR .. "feeds_core.lua")
local feedsModule = dofile(DIR .. "feeds.lua")

local ORCA_CLI = "/opt/homebrew/bin/orca"
local PS_FILE = "/tmp/orca-deck-ps.json"
local ORCA_BUNDLE = "com.stablyai.orca"
local PORT = 7352
local REMOTE_PORT = 7353
local POLL_SECONDS = 1.5
--- After a key press, read the state again this soon so the clients follow Orca.
local REPOLL_SECONDS = 0.12
--- Orca needs a moment after activate() before it takes key presses.
local ACTIVATE_SECONDS = 0.08
local EVENT_CAPACITY = 100
local NTFY_URL = "https://ntfy.sh/"
local CONFIG_DIR = os.getenv("HOME") .. "/.config/orca-deck"
local CONFIG = CONFIG_DIR .. "/bridge.json"
--- agent.cjs reads a chat session's history and sends prompts through Orca's runtime RPCs.
local AGENT_SCRIPT = DIR .. "agent.cjs"
--- The Next variants the Stop hook (~/.claude/hooks/next-prefill.sh) queues per chat session;
--- Hammerspoon's → deletes a file when it inserts its text, and so does a successful `say` that used one.
local PENDING_DIR = os.getenv("HOME") .. "/.claude/hooks/next-pending/"
--- How long a fetched full message stays fresh for GET /api/agent.
local DETAIL_TTL_SECONDS = 3
--- After a failed history fetch, wait this long before the next one (each fetch starts an Electron process).
local HISTORY_BACKOFF_SECONDS = 30

--- Orca's own shortcuts (shared/keybindings/definitions-core-*.js). Orca's default worktree chords
--- are Cmd+Shift+↓/↑, but a focused chat composer keeps those as text selection
--- (`allowInTextField: 'non-default-chords'`), so "Next/Previous worktree" are remapped in Orca
--- (Settings → Keyboard) to Ctrl+Opt+Cmd+↓/↑. A remapped chord works inside the composer too.
local NEXT_WORKTREE = { mods = { "ctrl", "alt", "cmd" }, key = "down" }
local PREVIOUS_WORKTREE = { mods = { "ctrl", "alt", "cmd" }, key = "up" }
local NEXT_TAB = { mods = { "cmd", "shift" }, key = "]" }
--- reveal.cjs calls Orca's own runtime RPCs, run by Orca's Electron in node mode like the CLI.
local ORCA_ELECTRON = "/Applications/Orca.app/Contents/MacOS/Orca"
--- The mock's floating panel: it never takes focus, so Orca keeps receiving the keys — like the board.
local PANEL = { w = 560, h = 540 }

--- Test trail: every command, event and change of Orca's active workspace, for reading while testing.
--- Millisecond stamps, so "tap → Orca focus within 1 s" can be read off the trail.
local LOG = "/tmp/orca-deck-bridge.log"
local trailDay = nil  -- the trail has times only: a date line opens each new day (three days once read as one evening)

local function trail(message)
  local file = io.open(LOG, "a")
  if not file then return end
  local now = hs.timer.secondsSinceEpoch()
  local day = os.date("%Y-%m-%d", math.floor(now))
  if day ~= trailDay then
    trailDay = day
    file:write("── " .. day .. " ──\n")
  end
  file:write(string.format("%s.%03d %s\n", os.date("%H:%M:%S", math.floor(now)), math.floor((now % 1) * 1000), message))
  file:close()
end

local function nowMs() return math.floor(hs.timer.secondsSinceEpoch() * 1000) end

local LAN_REFRESH_SECONDS = 10

--- Re-reads the Mac's LAN addresses at most every LAN_REFRESH_SECONDS. Only when the remote API listens on the
--- LAN ("interface": "lan"): otherwise no LAN client can use them.
local function refreshLanURLs()
  if not deckBridge.lan or hs.timer.secondsSinceEpoch() - deckBridge.lanAt < LAN_REFRESH_SECONDS then return end
  deckBridge.lanAt = hs.timer.secondsSinceEpoch()
  local interfaces = {}
  for _, name in ipairs(hs.network.interfaces() or {}) do interfaces[name] = hs.network.addresses(name) or {} end
  local urls = core.lanURLs(interfaces, hs.network.primaryInterfaces(), REMOTE_PORT)
  if table.concat(urls, " ") ~= table.concat(deckBridge.lanURLs, " ") then
    if #deckBridge.lanURLs > 0 or #urls > 0 then trail("lan → " .. (#urls > 0 and table.concat(urls, " ") or "none")) end
    deckBridge.lanURLs = urls
  end
end

--- The state's `lan` field: nil when empty — an empty Lua table could encode as {} and break a client's decode.
local function lanField()
  return #deckBridge.lanURLs > 0 and deckBridge.lanURLs or nil
end

if orcaDeck and orcaDeck.server then
  hs.alert.show("orca-deck: the spike bridge runs on 7351 — stop it first", 4)
  return "refused: the spike bridge (global orcaDeck, port 7351) is running. Stop it first: hs -c 'orcaDeck.stop()'"
end

if deckBridge then deckBridge.stop() end

local function randomHex(bytes)
  local file = assert(io.open("/dev/urandom", "rb"))
  local raw = file:read(bytes)
  file:close()
  return (raw:gsub(".", function(char) return string.format("%02x", char:byte()) end))
end

--- Reads ~/.config/orca-deck/bridge.json, or creates it (mode 600) with a fresh token and ntfy topic.
--- A file that exists but does not parse is an error: overwriting it would lose the token.
local function loadConfig()
  local file = io.open(CONFIG, "r")
  if file then
    local raw = file:read("a")
    file:close()
    local ok, config = pcall(hs.json.decode, raw)
    if not ok or type(config) ~= "table" then return nil, CONFIG .. " is not valid JSON" end
    return config
  end
  local config = { token = randomHex(24), ntfyTopic = "orca-deck-" .. randomHex(12), ntfy = true, interface = "localhost" }
  hs.fs.mkdir(CONFIG_DIR)
  os.execute("chmod 700 '" .. CONFIG_DIR .. "'")
  local out = assert(io.open(CONFIG, "w"))
  out:write(hs.json.encode(config, true), "\n")
  out:close()
  os.execute("chmod 600 '" .. CONFIG .. "'")
  trail("config created: " .. CONFIG)
  return config
end

local config, problem = loadConfig()
if not config then
  hs.alert.show("orca-deck: " .. problem, 4)
  return "refused: " .. problem
end

deckBridge = {
  config = config,
  lan = config.interface == "lan",
  -- The Clawd hub fronts the remote port (.work/plans/clawd-hub-bridge.md phase 8.1): the hub listens on 7353 and
  -- proxies here, so this bridge takes 17353 on localhost only and leaves mDNS to the hub. `lan` URLs still say 7353.
  -- The local port follows (7352 → 17352): the hub serves 7352, the WebSocket included.
  behindHub = config.behindHub == true,
  worktrees = {},
  payload = nil,
  buckets = nil,
  events = core.newEventLog(nowMs(), EVENT_CAPACITY),
  polling = false,
  again = false,
  timers = {},
  tasks = {},
  --- agentId → {message, question, at, since}: the full last message and the pending question from agent.cjs.
  details = {},
  --- agentId → true while a history fetch runs.
  fetching = {},
  --- agentId → when the last history fetch failed; no new fetch for HISTORY_BACKOFF_SECONDS after it.
  failedAt = {},
  --- agentId → {at, ok, note}: the last say for that agent; ok is nil while it is sending.
  sends = {},
  --- agentId → {at, ok, note}: the last answer to that agent's question; ok is nil while it runs.
  answers = {},
  --- The Mac's current LAN URLs for the remote API (core.lanURLs), refreshed every LAN_REFRESH_SECONDS; the
  --- state carries them so the watch learns a new network's address by itself.
  lanURLs = {},
  lanAt = 0,
  --- agentId → Orca's lastAssistantMessage (cut at 200 characters) — the fallback message.
  rawLast = {},
}

--- Defers `fn`; the timer is kept because an unreferenced hs.timer can be collected before it fires.
local function later(seconds, fn)
  if #deckBridge.timers > 32 then table.remove(deckBridge.timers, 1) end
  deckBridge.timers[#deckBridge.timers + 1] = hs.timer.doAfter(seconds, fn)
end

local function repoOf(worktreeId)
  for _, worktree in ipairs(deckBridge.worktrees) do
    if worktree.id == worktreeId then return worktree.repo end
  end
  return nil
end

--- Sends an event to the websocket client and to ntfy. `hs.httpserver:send()` reaches one websocket
--- client only, so websocket clients also collect events with `hello {since}`.
local function announce(event)
  local raw = "?"
  for _, worktree in ipairs(deckBridge.worktrees) do
    for _, agent in ipairs(worktree.agents) do
      if agent.id == event.agentId then raw = tostring(agent.state) end
    end
  end
  -- The raw Orca state is logged so the first live `blocked` / `waiting` can be recorded in protocol.md.
  trail(string.format("event %s (orca state %s) · %s · seq %d", event.kind, raw, event.worktree, event.seq))
  if deckBridge.server then deckBridge.server:send(hs.json.encode(event)) end
  local topic = deckBridge.config.ntfyTopic
  if deckBridge.config.ntfy == false or type(topic) ~= "string" or topic == "" then return end
  local body = hs.json.encode(core.ntfyMessage(event, repoOf(event.worktreeId), topic))
  hs.http.asyncPost(NTFY_URL, body, { ["Content-Type"] = "application/json" }, function(status, answer)
    if status ~= 200 then trail(string.format("ntfy failed: %s %s", status, core.clip(answer, 120))) end
  end)
end

--- Runs `orca worktree ps --json` off the main thread, emits events for bucket changes, and pushes
--- the list when it changed. A poll asked for while one runs is remembered and runs right after it.
-- The knob's Agent Day Timeline: today's working / needs-you spans per worktree, kept in
-- ~/.config/orca-deck/day/<date>.json so a reload or a restart keeps the day. Updated once a minute from poll().
local DAY_DIR = os.getenv("HOME") .. "/.config/orca-deck/day/"

local function today()
  local t = os.date("*t")
  return os.date("%Y-%m-%d"), t.hour * 60 + t.min
end

local function loadDay(date)
  local file = io.open(DAY_DIR .. date .. ".json", "r")
  if not file then return { date = date } end
  local ok, day = pcall(hs.json.decode, file:read("a"))
  file:close()
  return ok and type(day) == "table" and day or { date = date }
end

local function trackDay(worktrees)
  local date, minute = today()
  if deckBridge.dayMinute == minute and deckBridge.day and deckBridge.day.date == date then return end
  if not deckBridge.day or deckBridge.day.date ~= date then
    hs.fs.mkdir(DAY_DIR)
    deckBridge.day = loadDay(date)
  end
  deckBridge.dayMinute = minute
  core.dayUpdate(deckBridge.day, worktrees, minute)
  local file = io.open(DAY_DIR .. date .. ".json", "w")
  if file then
    file:write(hs.json.encode(deckBridge.day))
    file:close()
  end
end

--- bridge.json `hubPolls` (Clawd hub step 9): the hub polls Orca, publishes ntfy and writes the day file, so this
--- bridge does not. Read on every poll, so `Clawd --cmd poller hub|lua` takes effect without a reload.
local function hubPolls()
  local config = loadConfig()
  return type(config) == "table" and config.hubPolls == true
end

local function poll()
  if hubPolls() then
    if not deckBridge.idleLogged then trail("poller idle: the Clawd hub polls (bridge.json hubPolls)") end
    deckBridge.idleLogged = true
    return
  end
  deckBridge.idleLogged = false
  if deckBridge.polling then
    deckBridge.again = true
    return
  end
  deckBridge.polling = true
  -- `ps --json` outgrows the 64 KB pipe buffer and hs.task does not drain the pipe while the task
  -- runs, so the CLI blocked forever on write. The shell sends stdout to a file instead.
  deckBridge.task = hs.task.new("/bin/sh", function(code)
    deckBridge.polling = false
    local file = io.open(PS_FILE)
    local out = file and file:read("a")
    if file then file:close() end
    local ok, doc = pcall(hs.json.decode, out or "")
    if code == 0 and ok and type(doc) == "table" then
      local worktrees = core.worktreesOf(doc)
      local rawLast = {}
      for _, worktree in ipairs(doc.result and doc.result.worktrees or {}) do
        for _, agent in ipairs(worktree.agents or {}) do
          if agent.paneKey then rawLast[agent.paneKey] = agent.lastAssistantMessage end
        end
      end
      deckBridge.rawLast = rawLast
      local fresh, seen = core.transitions(deckBridge.buckets or {}, worktrees)
      deckBridge.buckets = seen
      for _, worktree in ipairs(worktrees) do
        if worktree.active and worktree.id ~= deckBridge.activeId then
          deckBridge.activeId = worktree.id
          trail("orca active → " .. worktree.name .. " (" .. worktree.repo .. ")")
        end
      end
      deckBridge.worktrees = worktrees
      trackDay(worktrees)
      for _, event in ipairs(fresh) do announce(deckBridge.events:add(event, nowMs())) end
      refreshLanURLs()
      local payload = hs.json.encode({ type = "state", v = core.PROTOCOL, seq = deckBridge.events.seq, worktrees = worktrees,
        lan = lanField() })
      if payload ~= deckBridge.payload then
        deckBridge.payload = payload
        if deckBridge.server then deckBridge.server:send(payload) end
      end
    end
    if deckBridge.again then
      deckBridge.again = false
      poll()
    end
  end, { "-c", '"$0" worktree ps --json > "$1"', ORCA_CLI, PS_FILE })
  deckBridge.task:start()
end

--- Presses `chord` in Orca. When Orca is frontmost it is a plain key press. Otherwise `background`
--- posts the key to Orca's process without raising it (the knob turning while you are elsewhere),
--- and without it Orca is brought forward first.
local function press(chord, background)
  local app = hs.application.get(ORCA_BUNDLE)
  if not app then return "Orca is not running" end
  local fire = function(target)
    hs.eventtap.keyStroke(chord.mods, chord.key, 0, target)
    later(REPOLL_SECONDS, poll)
  end
  if app:isFrontmost() then
    fire()
  elseif background then
    fire(app)
  else
    app:activate()
    later(ACTIVATE_SECONDS, fire)
  end
  return nil
end

--- Runs reveal.cjs (Orca's own runtime RPCs) with `args`, logs the runtime's verdict, then reads the
--- state again so the clients follow Orca.
local function runtime(args, label)
  local task = hs.task.new(ORCA_ELECTRON, function(code, out)
    local verdict = (out or ""):match('"navigated":(%a+)') or (out or ""):match('"activated":(%a+)')
    trail(string.format("%s → %s", label, verdict or ("failed, exit " .. code .. " " .. (out or ""))))
    later(REPOLL_SECONDS, poll)
  end, args)
  task:setEnvironment({
    ELECTRON_RUN_AS_NODE = "1",
    HOME = os.getenv("HOME"),
    USER = os.getenv("USER"),
    TMPDIR = os.getenv("TMPDIR"),
    PATH = "/usr/bin:/bin",
  })
  if #deckBridge.tasks > 8 then table.remove(deckBridge.tasks, 1) end
  deckBridge.tasks[#deckBridge.tasks + 1] = task  -- held so a running task is not collected
  task:start()
  return nil
end

--- Jumps Orca to the workspace `id`: straight to the agent `pane` (terminal.reveal) when there is one,
--- otherwise the workspace as it was last left (worktree.activate). Exact for any workspace, no key
--- presses, and keyboard focus stays where it is. A pane key is "<tabId>:<leafId>".
local function go(id, pane)
  if type(id) ~= "string" or id == "" then return "go needs an id" end
  -- reveal.cjs runs after the ack, so a closed Orca must be caught here or the tap fails silently.
  if not hs.application.get(ORCA_BUNDLE) then return "Orca is not running" end
  if type(pane) == "string" and pane ~= "" then
    local tabId, leafId = pane:match("^(.-):(.+)$")
    return runtime({ DIR .. "reveal.cjs", "pane", id, tabId or pane, leafId }, "reveal")
  end
  return runtime({ DIR .. "reveal.cjs", "worktree", id }, "activate")
end

--- "Enter" the workspace the knob is on: bring Orca forward. Orca puts focus back where it was,
--- which in a chat workspace is the composer — ready for typing or a → for the Next prompt.
local function enter()
  local app = hs.application.get(ORCA_BUNDLE)
  if not app then return "Orca is not running" end
  app:activate()
  return nil
end

--- Runs agent.cjs with `args` (and `input` on stdin), then calls back with its decoded JSON line.
local function agentScript(args, input, done)
  local task = hs.task.new(ORCA_ELECTRON, function(code, out)
    local ok, result = pcall(hs.json.decode, (out or ""):match("[^\n]*") or "")
    done(code == 0 and ok and type(result) == "table" and result or nil,
      ok and type(result) == "table" and result.error or ("exit " .. code))
  end, { AGENT_SCRIPT, table.unpack(args) })
  task:setEnvironment({
    ELECTRON_RUN_AS_NODE = "1",
    HOME = os.getenv("HOME"),
    USER = os.getenv("USER"),
    TMPDIR = os.getenv("TMPDIR"),
    PATH = "/usr/bin:/bin",
  })
  if #deckBridge.tasks > 8 then table.remove(deckBridge.tasks, 1) end
  deckBridge.tasks[#deckBridge.tasks + 1] = task  -- held so a running task is not collected
  -- Before start(): stdin is written once the task runs and then closed (no streaming callback).
  if input then task:setInput(input) end
  task:start()
end

local function readFile(path)
  local file = io.open(path, "r")
  if not file then return nil end
  local text = file:read("a")
  file:close()
  return text
end

--- Fetches the full last message of a chat agent in the background; the next GET /api/agent sees it.
local function refreshDetail(agent, sessionId)
  if deckBridge.fetching[agent.id] then return end
  local failedAt = deckBridge.failedAt[agent.id]
  if failedAt and hs.timer.secondsSinceEpoch() - failedAt < HISTORY_BACKOFF_SECONDS then return end
  deckBridge.fetching[agent.id] = true
  agentScript({ "history", sessionId }, nil, function(result, problem)
    deckBridge.fetching[agent.id] = nil
    if result then
      deckBridge.failedAt[agent.id] = nil
      deckBridge.details[agent.id] = { message = result.message, question = core.questionOf(result.question),
        at = hs.timer.secondsSinceEpoch(), since = agent.since }
    else
      deckBridge.failedAt[agent.id] = hs.timer.secondsSinceEpoch()
      trail("history " .. sessionId .. " failed: " .. tostring(problem))
    end
  end)
end

--- GET /api/agent: the agent, its full last message (or Orca's 200-character cut while the full one is
--- fetched) without the trailing Next lines, the pending Next variants, the pending question, and the last
--- say's and answer's outcomes.
local function agentDetail(id)
  local agent, worktree = core.agentById(deckBridge.worktrees, id)
  if not agent then return nil end
  local sessionId = core.sessionIdOf(id)
  local cached = deckBridge.details[id]
  if sessionId and (not cached or cached.since ~= agent.since
      or hs.timer.secondsSinceEpoch() - cached.at > DETAIL_TTL_SECONDS) then
    refreshDetail(agent, sessionId)
  end
  -- An empty history text (40 items of tool calls) counts as missing: Orca's 200-character cut is better.
  local fresh = cached and cached.since == agent.since and type(cached.message) == "string" and cached.message ~= ""
  return {
    v = core.PROTOCOL,
    id = agent.id,
    worktreeId = worktree.id,
    worktree = worktree.name,
    kind = agent.kind,
    chat = agent.chat,
    state = agent.state,
    bucket = agent.bucket,
    since = agent.since,
    message = core.stripNextLines(fresh and cached.message or deckBridge.rawLast[id] or ""),
    -- A terminal agent has no history to fetch: its 200-character cut is all there is.
    full = fresh == true or sessionId == nil,
    next = sessionId and core.parseVariants(readFile(PENDING_DIR .. sessionId)) or {},
    -- The question the agent waits on (an AskUserQuestion); while it is pending, the Next variants are stale.
    question = cached and cached.since == agent.since and cached.question or nil,
    send = deckBridge.sends[id],
    answer = deckBridge.answers[id],
  }
end

--- Sends `text` to a chat agent as a user prompt (agent.cjs say). Returns a problem, or nil when the send
--- started; the outcome lands in deckBridge.sends and GET /api/agent. The text never goes to the trail.
local function say(message)
  local problem = core.sayProblem(message)
  if problem then return problem end
  local agent = core.agentById(deckBridge.worktrees, message.id)
  if not agent then return "unknown agent" end
  local sessionId = core.sessionIdOf(agent.id)
  if not sessionId then return "only chat agents take text" end
  if not hs.application.get(ORCA_BUNDLE) then return "Orca is not running" end
  local text = message.text:match("^%s*(.-)%s*$")
  local started = hs.timer.secondsSinceEpoch()
  deckBridge.sends[agent.id] = { at = math.floor(started * 1000), note = "sending" }
  agentScript({ "say", sessionId }, text, function(result, failure)
    local at = math.floor(hs.timer.secondsSinceEpoch() * 1000)
    if result and result.sent then
      deckBridge.sends[agent.id] = { at = at, ok = true }
      local pending = PENDING_DIR .. sessionId
      if core.usesVariants(text, core.parseVariants(readFile(pending))) then os.remove(pending) end
      trail(string.format("say %s (%d chars) → sent in %d ms", sessionId, utf8.len(text) or #text, math.floor((hs.timer.secondsSinceEpoch() - started) * 1000)))
      later(REPOLL_SECONDS, poll)
    else
      deckBridge.sends[agent.id] = { at = at, ok = false, note = tostring(failure) }
      trail(string.format("say %s (%d chars) → failed: %s", sessionId, utf8.len(text) or #text, tostring(failure)))
    end
  end)
  return nil
end

--- Answers the agent's pending question with one option (agent.cjs answer → agentSession.respondToQuestion).
--- Returns a problem, or nil when the answer started; the outcome lands in deckBridge.answers and GET /api/agent.
--- The trail names the session only: never the question or the option.
local function answer(message)
  local problem = core.answerProblem(message)
  if problem then return problem end
  local agent = core.agentById(deckBridge.worktrees, message.id)
  if not agent then return "unknown agent" end
  local sessionId = core.sessionIdOf(agent.id)
  if not sessionId then return "only chat agents ask questions" end
  if not hs.application.get(ORCA_BUNDLE) then return "Orca is not running" end
  local started = hs.timer.secondsSinceEpoch()
  deckBridge.answers[agent.id] = { at = math.floor(started * 1000), note = "answering" }
  local input = hs.json.encode({ itemId = message.itemId, revision = math.floor(message.revision), optionId = message.optionId,
    answers = message.answers })
  agentScript({ "answer", sessionId }, input, function(result, failure)
    local at = math.floor(hs.timer.secondsSinceEpoch() * 1000)
    local ms = math.floor((hs.timer.secondsSinceEpoch() - started) * 1000)
    if result and result.answered then
      deckBridge.answers[agent.id] = { at = at, ok = true }
      deckBridge.details[agent.id] = nil  -- the answered question must not linger in GET /api/agent
      trail(string.format("answer %s → answered in %d ms", sessionId, ms))
      later(REPOLL_SECONDS, poll)
    else
      deckBridge.answers[agent.id] = { at = at, ok = false, note = tostring(failure) }
      trail(string.format("answer %s → failed in %d ms: %s", sessionId, ms, tostring(failure)))
    end
  end)
  return nil
end

-- What plays (macOS 15+ closed MediaRemote, so the players are asked directly): Music, Spotify, then a YouTube
-- watch tab in Chrome or Safari. Asked in the background every 5 s, only while a client reads /api/mac. The first
-- ask of a browser makes macOS ask once to let Hammerspoon control it.
local NOW_PLAYING_SCRIPT = [[
set out to ""
if application "Music" is running then
  tell application "Music" to if player state is playing then set out to "Music" & tab & (name of current track) & " — " & (artist of current track)
end if
if out is "" and application "Spotify" is running then
  tell application "Spotify" to if player state is playing then set out to "Spotify" & tab & (name of current track) & " — " & (artist of current track)
end if
if out is "" and application "Google Chrome" is running then
  tell application "Google Chrome"
    repeat with w in windows
      repeat with t in tabs of w
        if URL of t contains "youtube.com/watch" then
          set out to "YouTube" & tab & (title of t)
          exit repeat
        end if
      end repeat
      if out is not "" then exit repeat
    end repeat
  end tell
end if
if out is "" and application "Safari" is running then
  tell application "Safari"
    repeat with w in windows
      repeat with t in tabs of w
        if URL of t contains "youtube.com/watch" then
          set out to "YouTube" & tab & (name of t)
          exit repeat
        end if
      end repeat
      if out is not "" then exit repeat
    end repeat
  end tell
end if
return out
]]

local function askNowPlaying()
  if deckBridge.nowPlayingTask and deckBridge.nowPlayingTask:isRunning() then return end
  deckBridge.nowPlayingTask = hs.task.new("/usr/bin/osascript", function(code, out)
    deckBridge.nowPlaying = code == 0 and core.nowPlayingOf(out) or nil
  end, { "-e", NOW_PLAYING_SCRIPT })
  deckBridge.nowPlayingTask:start()
end

-- Claude plan limits for the knob (user, 2026-11-14): the same GET api.anthropic.com/api/oauth/usage Orca's status
-- bar makes, with the OAuth token of Orca's active Claude account, read from the Keychain by `security` here in
-- Hammerspoon. The token never leaves this function: not logged, not stored, not sent to the knob — only percents.
-- macOS may ask once to let `security` read the item. Every 5 min, only while /api/mac is read.
local ORCA_CLI = "/Applications/Orca.app/Contents/Resources/bin/orca"
local CLAUDE_USAGE_SECONDS = 300

local function activeClaudeHome(done)
  hs.task.new(ORCA_CLI, function(_, out)
    local ok, doc = pcall(hs.json.decode, out or "")
    local claude = ok and type(doc) == "table" and doc.result and doc.result.claude or nil
    local home
    for _, account in ipairs(claude and claude.accounts or {}) do
      if account.id == claude.activeAccountId then home = account.home end
    end
    done(home)
  end, { "account", "list", "--json" }):start()
end

local function claudeToken(services, i, done)
  if i > #services then return done(nil) end
  hs.task.new("/usr/bin/security", function(code, out)
    local ok, doc = pcall(hs.json.decode, code == 0 and out or "")
    local token = ok and type(doc) == "table" and type(doc.claudeAiOauth) == "table" and doc.claudeAiOauth.accessToken
    if type(token) == "string" and token ~= "" then return done(token) end
    claudeToken(services, i + 1, done)
  end, { "find-generic-password", "-s", services[i], "-w" }):start()
end

local function refreshClaudeUsage()
  if deckBridge.claudeUsageBusy then return end
  deckBridge.claudeUsageBusy = true
  activeClaudeHome(function(home)
    local services = core.credentialServices(home, function(text) return hs.hash.SHA256(text) end)
    claudeToken(services, 1, function(token)
      if not token then
        deckBridge.claudeUsageBusy = false
        deckBridge.claudeUsageError = "no Claude credentials"
        return
      end
      hs.http.asyncGet("https://api.anthropic.com/api/oauth/usage",
        { Authorization = "Bearer " .. token, ["anthropic-beta"] = "oauth-2025-04-20" }, function(status, body)
          deckBridge.claudeUsageBusy = false
          if status == 200 then
            local ok, doc = pcall(hs.json.decode, body or "")
            deckBridge.claudeUsageRaw = ok and doc or nil  -- percents and reset times only: no token in this answer
            deckBridge.claudeUsage = ok and core.claudeUsageOf(doc) or nil
            deckBridge.claudeUsageError = nil
            if not deckBridge.claudeUsage then deckBridge.claudeUsageError = "usage: unexpected answer" end
          else
            deckBridge.claudeUsageError = "usage HTTP " .. tostring(status)
          end
          trail("claude usage: " .. (deckBridge.claudeUsageError or string.format("5h %s%% · week %s%%",
            tostring(deckBridge.claudeUsage.session), tostring(deckBridge.claudeUsage.week))))
        end)
    end)
  end)
end

--- GET /api/mac: what the knob's Clock and Mac remote show. CPU is measured between two calls (the relay polls
--- every 2 s), so the first answer has none.
local function macStatus()
  local out = { v = core.PROTOCOL, at = nowMs() }
  local device = hs.audiodevice.defaultOutputDevice()
  if device then
    local volume = device:outputVolume() or device:volume()
    out.volume = volume and math.floor(volume + 0.5) or nil
    out.muted = device:outputMuted() or device:muted() or false
    out.output = device:name()
  end
  local mic = hs.audiodevice.defaultInputDevice()
  if mic then  -- the knob's Mic Mute
    out.micMuted = mic:inputMuted() or false
    local level = mic:inputVolume()
    out.micVolume = level and math.floor(level + 0.5) or nil
    out.mic = mic:name()
  end
  out.battery = hs.battery.percentage() and math.floor(hs.battery.percentage() + 0.5) or nil
  out.charging = hs.battery.isCharging() or hs.battery.powerSource() == "AC Power"
  local ticks = hs.host.cpuUsageTicks()
  local current = ticks and ticks.overall
  out.cpu = core.cpuPercent(deckBridge.cpuTicks, current)
  deckBridge.cpuTicks = current
  out.playing = deckBridge.nowPlaying
  out.focusError = deckBridge.focusError
  out.claude = deckBridge.claudeUsage
  out.claudeError = deckBridge.claudeUsageError
  local seconds = hs.timer.secondsSinceEpoch()
  if seconds - (deckBridge.claudeUsageAt or 0) >= CLAUDE_USAGE_SECONDS then
    deckBridge.claudeUsageAt = seconds
    refreshClaudeUsage()
  end
  local now = hs.timer.secondsSinceEpoch()
  if now - (deckBridge.nowPlayingAt or 0) >= 5 then
    deckBridge.nowPlayingAt = now
    askNowPlaying()
  end
  return out
end

-- cmd "jog": keys for each mode, { forward, back } (forward = a positive value).
local JOG_KEYS = {
  undo = { { mods = { "cmd", "shift" }, key = "z" }, { mods = { "cmd" }, key = "z" } },
  tab = { { mods = { "ctrl" }, key = "tab" }, { mods = { "ctrl", "shift" }, key = "tab" } },
  zoom = { { mods = { "cmd" }, key = "=" }, { mods = { "cmd" }, key = "-" } },
  frame = { { mods = {}, key = "right" }, { mods = {}, key = "left" } },
}

--- The knob's Jog Wheel: the crown acts on whatever app is in front (not Orca), like the keyboard would.
local function jogCommand(message)
  local problem = core.jogProblem(message)
  if problem then return problem end
  if message.reset then
    hs.eventtap.keyStroke({ "cmd" }, "0", 0)
    return nil
  end
  local value = tonumber(message.value)
  if message.mode == "scroll" then
    hs.eventtap.event.newScrollEvent({ 0, -value * 3 }, {}, "line"):post()  -- 3 lines a detent, down for +
    return nil
  end
  local chord = JOG_KEYS[message.mode][value > 0 and 1 or 2]
  for _ = 1, math.abs(value) do hs.eventtap.keyStroke(chord.mods, chord.key, 0) end
  return nil
end

--- cmd "focus": runs the user's Shortcut in the background; a missing one comes back in the ack's note on the next
--- poll (`focusError`), since `shortcuts run` reports it only when it ends.
local function focusCommand(message)
  local name, problem = core.focusShortcut(message)
  if problem then return problem end
  hs.task.new("/usr/bin/shortcuts", function(code, _, err)
    deckBridge.focusError = code ~= 0 and ("Shortcut \"" .. name .. "\": " .. ((err or ""):match("[^\n]+") or ("exit " .. code))) or nil
    if code == 0 then deckBridge.focusOn = message.on end
    trail("focus " .. tostring(message.on) .. " → " .. (deckBridge.focusError or "ok"))
  end, { "run", name }):start()
  return nil
end

local MEDIA_KEYS = { play = "PLAY", next = "NEXT", prev = "PREVIOUS" }

--- cmd "mac": the knob's Mac remote. Media keys go to whatever player has them, as the keyboard's would.
local function macCommand(message)
  local problem = core.macProblem(message)
  if problem then return problem end
  if MEDIA_KEYS[message.action] then
    local key = MEDIA_KEYS[message.action]
    hs.eventtap.event.newSystemKeyEvent(key, true):post()
    hs.eventtap.event.newSystemKeyEvent(key, false):post()
    return nil
  end
  if message.action == "inmute" or message.action == "involume" then
    local mic = hs.audiodevice.defaultInputDevice()
    if not mic then return "no microphone" end
    if message.action == "inmute" then
      local want = message.value
      if want == nil then want = not mic:inputMuted() end
      if not mic:setInputMuted(want) then return "the microphone cannot mute" end
      trail("mic " .. (want and "muted" or "live"))
    else
      local level = math.max(0, math.min(100, (mic:inputVolume() or 0) + tonumber(message.value)))
      mic:setInputVolume(level)
    end
    return nil
  end
  local device = hs.audiodevice.defaultOutputDevice()
  if not device then return "no output device" end
  if message.action == "mute" then
    device:setOutputMuted(not device:outputMuted())
  else
    local now = device:outputVolume() or device:volume() or 0
    local volume = math.max(0, math.min(100, now + tonumber(message.value)))
    device:setOutputVolume(volume)
    if volume > 0 and device:outputMuted() then device:setOutputMuted(false) end
  end
  return nil
end

-- The knob's Prompt Palette: ~/.config/orca-deck/prompts.json, read on every GET (the relay asks every 30 s), so an
-- edit shows up without a reload; the defaults in core.lua when the file is missing or broken.
local PROMPTS_FILE = os.getenv("HOME") .. "/.config/orca-deck/prompts.json"

local function promptGroups()
  local text = readFile(PROMPTS_FILE)
  local ok, doc = pcall(hs.json.decode, text or "")
  return core.promptsOf(ok and doc or nil)
end

-- PR Radar: the user's open PRs and their review requests, from `gh api graphql` (gh's own login), every 60 s while
-- /api/prs is read. Titles and check states only go to the knob; a tap opens a PR the radar itself listed.
local GH = "/opt/homebrew/bin/gh"
local PRS_SECONDS = 60

local function refreshPrs()
  if deckBridge.prsBusy then return end
  deckBridge.prsBusy = true
  local task = hs.task.new(GH, function(code, out, err)
    deckBridge.prsBusy = false
    local ok, doc = pcall(hs.json.decode, code == 0 and out or "")
    local prs = ok and core.prsOf(doc) or nil
    if prs then
      deckBridge.prs, deckBridge.prsError = prs, nil
    else
      deckBridge.prsError = code ~= 0 and ("gh: " .. ((err or ""):match("[^\n]+") or ("exit " .. code))) or "gh: unexpected answer"
    end
    trail("prs: " .. (deckBridge.prsError or (#prs .. " open")))
  end, { "api", "graphql", "-f", "query=" .. core.PR_QUERY })
  if not task or not task:start() then  -- no gh at that path: say so instead of "asking GitHub…" forever
    deckBridge.prsBusy = false
    deckBridge.prsError = "gh not found at " .. GH
  end
end

local function prsStatus()
  local now = hs.timer.secondsSinceEpoch()
  if now - (deckBridge.prsAt or 0) >= PRS_SECONDS then
    deckBridge.prsAt = now
    refreshPrs()
  end
  local out = {}
  for _, pr in ipairs(deckBridge.prs or {}) do
    out[#out + 1] = { key = pr.key, repo = pr.repo, number = pr.number, title = pr.title, checks = pr.checks,
      mine = pr.mine, draft = pr.draft, review = pr.review, rerun = #pr.failedRuns > 0 }
  end
  return { v = core.PROTOCOL, at = nowMs(), prs = out, error = deckBridge.prsError, loaded = deckBridge.prs ~= nil }
end

--- cmd "pr": open a PR the radar listed, or re-run its failed workflow runs (`gh run rerun --failed`).
local function prCommand(message)
  local problem, pr = core.prProblem(message, deckBridge.prs)
  if problem then return problem end
  if message.action == "open" then
    hs.urlevent.openURL(pr.url)
    return nil
  end
  for _, run in ipairs(pr.failedRuns) do
    hs.task.new(GH, function(code, _, err)
      trail(string.format("pr rerun %s run %d → %s", pr.key, run, code == 0 and "ok" or ((err or ""):match("[^\n]+") or ("exit " .. code))))
      deckBridge.prsAt = 0  -- the next GET refreshes: the checks are running again
    end, { "run", "rerun", tostring(run), "--failed", "-R", pr.repo }):start()
  end
  return nil
end

-- Meetings (.work/plans/knob-next-meeting.md): the Mac's calendars through Clawd Calendar.app (EventKit; build it with
-- bridge/calendar/build.sh). It runs every 2 min while /api/meetings is read and writes meetings.json. Titles go to
-- the knob only — the trail gets a count, never a title (meetings are private; the repo is public).
local CALENDAR_APP = os.getenv("HOME") .. "/.config/orca-deck/bin/Clawd Calendar.app"
local MEETINGS_FILE = os.getenv("HOME") .. "/.config/orca-deck/meetings.json"
local MEETINGS_SECONDS = 120

local function refreshMeetings()
  if deckBridge.meetingsBusy then return end
  if not hs.fs.attributes(CALENDAR_APP) then
    deckBridge.meetingsError = "run bridge/calendar/build.sh"
    return
  end
  deckBridge.meetingsBusy = true
  local task = hs.task.new("/usr/bin/open", function()
    deckBridge.meetingsBusy = false
    local ok, doc = pcall(hs.json.decode, readFile(MEETINGS_FILE) or "")
    if not ok or type(doc) ~= "table" then
      deckBridge.meetingsError = "calendar: no answer"
    elseif doc.ok ~= true then
      deckBridge.meetingsError = doc.error == "no access" and "no calendar access" or tostring(doc.error)
    else
      deckBridge.meetings, deckBridge.meetingsError = type(doc.events) == "table" and doc.events or {}, nil
    end
    trail("meetings: " .. (deckBridge.meetingsError or (#deckBridge.meetings .. " ahead")))
  end, { "-g", "-W", CALENDAR_APP, "--args", "--out", MEETINGS_FILE })
  if not task or not task:start() then deckBridge.meetingsBusy = false end
end

local function meetingsStatus()
  local now = hs.timer.secondsSinceEpoch()
  if now - (deckBridge.meetingsAt or 0) >= MEETINGS_SECONDS then
    deckBridge.meetingsAt = now
    refreshMeetings()
  end
  local out = {}
  for _, e in ipairs(deckBridge.meetings or {}) do
    out[#out + 1] = { id = e.id, title = e.title, start = e.start, ["end"] = e["end"], calendar = e.calendar,
      link = type(e.url) == "string" }
  end
  return { v = core.PROTOCOL, at = nowMs(), meetings = out, error = deckBridge.meetingsError,
    loaded = deckBridge.meetings ~= nil }
end

--- cmd "meeting" {id, action = "join" | "show"}: joins a meeting the list itself holds (its link), or shows it in
--- Calendar.app. Only events from the cache: a knob cannot make the Mac open an arbitrary URL.
local function meetingCommand(message)
  if type(message.id) ~= "string" then return "meeting needs an id" end
  for _, e in ipairs(deckBridge.meetings or {}) do
    if e.id == message.id then
      if message.action ~= "show" and type(e.url) == "string" and e.url:match("^https://") then
        hs.urlevent.openURL(e.url)
      else
        hs.urlevent.openURL("ical://ekevent/" .. hs.http.encodeForQuery(e.id) .. "?method=show&options=more")
      end
      return nil
    end
  end
  return "unknown meeting"
end

-- The knob's Wi-Fi networks (.work/plans/knob-wifi.md): ~/.config/orca-deck/wifi.json, served on this localhost port
-- only — it carries passwords, so never on 7353 (LAN, tunnel). The relay brings it to the knob over BLE.
local WIFI_FILE = os.getenv("HOME") .. "/.config/orca-deck/wifi.json"

local function wifiNetworks()
  local ok, doc = pcall(hs.json.decode, readFile(WIFI_FILE) or "")
  return core.wifiOf(ok and doc or nil)
end

local WIFI_APP = os.getenv("HOME") .. "/.config/orca-deck/bin/Clawd Wi-Fi.app"
local WIFI_PICK_FILE = os.getenv("HOME") .. "/.config/orca-deck/wifi-current.json"

--- Writes the network first in wifi.json (mode 600); the relay's next W line takes it to the knob. Returns a problem.
local function wifiSave(ssid, pass)
  local current = select(2, pcall(hs.json.decode, readFile(WIFI_FILE) or ""))
  local list, why = core.wifiWith(type(current) == "table" and current or {}, ssid, pass)
  if not list then return why end
  local file = io.open(WIFI_FILE, "w")
  if not file then return "cannot write wifi.json" end
  file:write(hs.json.encode(list, true))
  file:close()
  os.execute("chmod 600 '" .. WIFI_FILE .. "'")
  return nil
end

--- The typed route: Hammerspoon's own dialogs for the network (prefilled when known) and its password (a secure field).
local function wifiAskTyped(ssid)
  hs.focus()
  local button, typed = hs.dialog.textPrompt("Knob: add a Wi-Fi network",
    "The network for the knob (2.4 GHz).", ssid or "", "Next", "Cancel")
  if button ~= "Next" then return "cancelled" end
  ssid = typed:match("^%s*(.-)%s*$")
  local saved, pass = hs.dialog.textPrompt("Knob: Wi-Fi password", "For \"" .. ssid .. "\". It stays on this Mac and the knob.",
    "", "Save", "Cancel", true)
  if saved ~= "Save" then return "cancelled" end
  local why = wifiSave(ssid, pass)
  if why then hs.dialog.blockAlert("Knob: not saved", why) end
  return why
end

--- cmd "wifi_add" (the knob's Settings → "Add the Mac's Wi-Fi"): syncs the Mac's current network with nothing typed
--- (.work/plans/knob-wifi-auto.md § A). Clawd Wi-Fi.app (bridge/wifi/) reads the SSID (Location access) and its password
--- from the System keychain (macOS asks for an admin password). When it cannot, the typed dialogs open, prefilled with
--- the SSID if it got one. Neither the name nor the password goes to the trail.
local function wifiAdd()
  if deckBridge.wifiAsking then return "the Mac is asking already" end
  deckBridge.wifiAsking = true
  local function finish(problem)
    deckBridge.wifiAsking = false
    trail("wifi_add → " .. (problem or "saved"))
  end
  local function typed(ssid)
    hs.timer.doAfter(0.2, function()  -- the dialogs are modal: never inside a callback that must return
      local ok, problem = pcall(wifiAskTyped, ssid)
      finish(not ok and tostring(problem) or problem)
    end)
  end
  if not hs.fs.attributes(WIFI_APP) then
    typed(nil)
    return nil
  end
  os.remove(WIFI_PICK_FILE)
  local task = hs.task.new("/usr/bin/open", function()
    local ok, doc = pcall(hs.json.decode, readFile(WIFI_PICK_FILE) or "")
    os.remove(WIFI_PICK_FILE)  -- it held the password
    if ok and type(doc) == "table" and doc.ok == true and type(doc.ssid) == "string" and type(doc.pass) == "string" then
      local why = wifiSave(doc.ssid, doc.pass)
      if not why then
        hs.alert.show("Knob: Wi-Fi network saved" .. (doc.band == "5" and " · the Mac is on 5 GHz: the knob joins it where it also runs on 2.4 GHz" or ""), 3)
        return finish(nil)
      end
      trail("wifi_add: helper network not saved: " .. why)
    else
      trail("wifi_add: helper → " .. tostring(ok and type(doc) == "table" and doc.error or "no answer") .. ", asking typed")
    end
    typed(ok and type(doc) == "table" and type(doc.ssid) == "string" and doc.ssid or nil)
  end, { "-g", "-W", WIFI_APP, "--args", "--out", WIFI_PICK_FILE, "--password" })
  if not task or not task:start() then typed(nil) end
  return nil
end

-- The knob's feed apps (bridge/feeds.lua, .work/plans/knob-dev-apps.md): Queue, Turns, Git Pulse, Context, …
-- bridge.json is read again at most every 30 s, so a token added there (togglToken) needs no reload.
local function freshConfig()
  local now = hs.timer.secondsSinceEpoch()
  if now - (deckBridge.configAt or 0) >= 30 then
    deckBridge.configAt = now
    local ok, doc = pcall(hs.json.decode, readFile(CONFIG) or "")
    if ok and type(doc) == "table" and doc.token == deckBridge.config.token then deckBridge.config = doc end
  end
  return deckBridge.config
end

deckBridge.feeds = feedsModule.new({
  fc = feedsCore, trail = trail, readFile = readFile, nowMs = nowMs, later = later, poll = poll, go = go,
  say = say, agentScript = agentScript, sessionIdOf = core.sessionIdOf, config = freshConfig,
  worktrees = function() return deckBridge.worktrees end,
  events = function() return deckBridge.events.events end,
  prs = function() return deckBridge.prs end,
  day = function() return deckBridge.day end,
})

local function ack(cmd, problem, note)
  return { type = "ack", v = core.PROTOCOL, cmd = cmd, ok = problem == nil, note = problem or note }
end

--- Runs one client command (both transports) and returns its ack.
-- Remote mode (.work/plans/knob-remote.md): the tunnel's base URL for the knob's W line, read from cloudflared's config —
-- never compiled into the knob, never in the repo.
local function tunnelURL()
  local config = readFile(os.getenv("HOME") .. "/.cloudflared/config.yml") or ""
  local host = config:match("hostname:%s*([%w%.%-]+)")
  return host and ("https://" .. host) or nil
end

-- A remote dictation: the knob POSTs its ADPCM recording (signed), knob/knob_dictation.py transcribes it with the relay's
-- code, the knob polls GET /api/voice?id= for the text and sends it as it does after a BLE dictation. Text never logged.
local VOICE_DIR = CONFIG_DIR .. "/voice"
local DICTATION_PY = DIR .. "../knob/knob_dictation.py"
deckBridge.voices = deckBridge.voices or {}
deckBridge.voiceSeq = deckBridge.voiceSeq or 0

local function startVoice(audio)
  if type(audio) ~= "string" or #audio < 800 or #audio > 600000 then return nil, "the recording must be 0.1–75 s" end
  hs.fs.mkdir(VOICE_DIR)
  deckBridge.voiceSeq = deckBridge.voiceSeq + 1
  local id = tostring(deckBridge.voiceSeq)
  local path = VOICE_DIR .. "/" .. id .. ".adpcm"
  local file = io.open(path, "wb")
  if not file then return nil, "cannot write the recording" end
  file:write(audio)
  file:close()
  local now = hs.timer.secondsSinceEpoch()
  for old, voice in pairs(deckBridge.voices) do  -- forget results nobody fetched
    if now - voice.at > 600 then deckBridge.voices[old] = nil end
  end
  deckBridge.voices[id] = { at = now }
  local started = now
  local task = hs.task.new("/usr/bin/python3", function(_, out)
    os.remove(path)
    local ok, result = pcall(hs.json.decode, out or "")
    local voice = deckBridge.voices[id] or { at = started }
    voice.done = true
    if ok and type(result) == "table" and type(result.text) == "string" then voice.text = result.text
    else voice.error = ok and type(result) == "table" and tostring(result.error) or "transcription failed" end
    deckBridge.voices[id] = voice
    trail(string.format("voice %s (%.1f s) → %s in %.1f s", id, #audio * 2 / 16000,
      voice.error or (utf8.len(voice.text) or #voice.text) .. " chars", hs.timer.secondsSinceEpoch() - started))
  end, { "-I", DICTATION_PY, path })
  if not task or not task:start() then
    os.remove(path)
    deckBridge.voices[id] = nil
    return nil, "cannot start the transcription"
  end
  return id
end

--- cmd "stay_awake" {on}: keeps the Mac from idle sleep while the knob may work remotely (the display may sleep).
local function stayAwake(message)
  local on = message.on == true
  hs.caffeinate.set("systemIdle", on, true)
  trail("stay awake " .. (on and "on" or "off"))
  return nil
end

local function run(message, via)
  local cmd = message.cmd
  local front = hs.application.frontmostApplication()
  trail(string.format("cmd %s%s via %s · front=%s", tostring(cmd), message.step and (" " .. message.step) or "", via,
    front and front:name() or "?"))
  local refusal = core.commandRefusal(cmd, via)
  if refusal then return ack(tostring(cmd), refusal) end
  if demo.active() then return demo.cmd(message) end  -- demo mode: nothing outside demo.lua moves
  if cmd == "go" then
    return ack(cmd, go(message.id, message.pane))
  elseif cmd == "turn" then
    return ack(cmd, press((tonumber(message.step) or 1) < 0 and PREVIOUS_WORKTREE or NEXT_WORKTREE, true))
  elseif cmd == "enter" then
    return ack(cmd, enter())
  elseif cmd == "tab" then
    return ack(cmd, press(NEXT_TAB))
  elseif cmd == "next" then
    return ack(cmd, press({ mods = {}, key = "right" }))
  elseif cmd == "say" then
    local problem = say(message)
    return ack(cmd, problem, problem == nil and "sending" or nil)
  elseif cmd == "answer" then
    local problem = answer(message)
    return ack(cmd, problem, problem == nil and "answering" or nil)
  elseif cmd == "send" then
    return ack(cmd, press({ mods = {}, key = "return" }))
  elseif cmd == "mac" then
    return ack(cmd, macCommand(message))
  elseif cmd == "jog" then
    return ack(cmd, jogCommand(message))
  elseif cmd == "focus" then
    return ack(cmd, focusCommand(message))
  elseif cmd == "pr" then
    return ack(cmd, prCommand(message))
  elseif cmd == "meeting" then
    return ack(cmd, meetingCommand(message))
  elseif cmd == "app" then
    return ack(cmd, deckBridge.feeds.command(message))
  elseif cmd == "stay_awake" then
    return ack(cmd, stayAwake(message), message.on == true and "the Mac stays awake" or "the Mac may sleep")
  elseif cmd == "wifi_add" then
    local problem = wifiAdd()
    return ack(cmd, problem, problem == nil and "asking on the Mac" or nil)
  end
  return ack(tostring(cmd), "unknown command")
end

--- The state message; with `since`, it also carries the events after it.
local function stateMessage(since)
  if since == nil then return deckBridge.payload or hs.json.encode({ type = "state", v = core.PROTOCOL, seq = deckBridge.events.seq, worktrees = {} }) end
  return hs.json.encode({ type = "state", v = core.PROTOCOL, seq = deckBridge.events.seq, worktrees = deckBridge.worktrees,
    events = deckBridge.events:after(since), lan = lanField() })
end

local function onMessage(raw)
  local ok, message = pcall(hs.json.decode, raw or "")
  if not ok or type(message) ~= "table" then message = {} end
  if message.cmd == "hello" then return stateMessage(message.since) end
  return hs.json.encode(run(message, "ws"))
end

local JSON_HEADERS = { ["Content-Type"] = "application/json", ["Cache-Control"] = "no-store" }

local function json(code, value) return hs.json.encode(value), code, JSON_HEADERS end

--- The token-protected /api/* (protocol.md § HTTP), served on both ports. The callback must answer
--- synchronously — hs.httpserver has no deferred response, hence no long-poll.
local function apiRoutes(method, route, query, headers, body, from)
  if demo.active() then  -- demo mode (bridge/demo.lua): invented workspaces for a recording
    local code, value = demo.api(method, route, query, route == "/api/mac" and macStatus() or nil)
    if code then return json(code, value) end
  end
  if method == "GET" and route == "/api/ping" then
    return json(200, { v = core.PROTOCOL, ok = true, at = nowMs() })
  elseif method == "GET" and route == "/api/state" then
    return json(200, { v = core.PROTOCOL, seq = deckBridge.events.seq, worktrees = deckBridge.worktrees,
      events = deckBridge.events:after(query.since), lan = lanField() })
  elseif method == "POST" and route == "/api/cmd" then
    local ok, message = pcall(hs.json.decode, body or "")
    if not ok or type(message) ~= "table" or type(message.cmd) ~= "string" or message.cmd == "hello" then
      return json(400, { error = "bad command" })
    end
    return json(200, run(message, "http " .. from))
  elseif method == "GET" and route == "/api/day" then
    local date, minute = today()
    if not deckBridge.day or deckBridge.day.date ~= date then deckBridge.day = loadDay(date) end
    return json(200, core.dayView(deckBridge.day, minute, 6))
  elseif method == "GET" and route == "/api/mac" then
    return json(200, macStatus())
  elseif method == "GET" and route == "/api/prompts" then
    return json(200, { v = core.PROTOCOL, groups = promptGroups() })
  elseif method == "GET" and route == "/api/prs" then
    return json(200, prsStatus())
  elseif method == "GET" and route == "/api/meetings" then
    return json(200, meetingsStatus())
  elseif method == "GET" and route == "/api/feeds" then
    return json(200, { v = core.PROTOCOL, feeds = deckBridge.feeds.all() })
  elseif method == "POST" and route == "/api/voice" then
    local id, problem = startVoice(body)
    if not id then return json(400, { error = problem }) end
    return json(202, { id = id })
  elseif method == "GET" and route == "/api/voice" then
    local voice = deckBridge.voices[query.id or ""]
    if not voice then return json(404, { error = "unknown recording" }) end
    if not voice.done then return json(200, { pending = true }) end
    deckBridge.voices[query.id] = nil  -- one read: the text does not linger on the Mac
    return json(200, voice.error and { error = voice.error } or { text = voice.text })
  elseif method == "GET" and route == "/api/agent" then
    local detail = agentDetail(query.id)
    if not detail then return json(404, { error = "unknown agent" }) end
    return json(200, detail)
  elseif method == "GET" and route == "/api/firmware" then  -- the staged OTA image (build.sh ota), behind the token
    local file = io.open(os.getenv("HOME") .. "/.config/orca-deck/firmware/deck.bin", "rb")
    if not file then return json(404, { error = "no firmware staged" }) end
    local bytes = file:read("a")
    file:close()
    trail(string.format("firmware %d bytes to %s", #bytes, from))
    return bytes, 200, { ["Content-Type"] = "application/octet-stream", ["Cache-Control"] = "no-store" }
  elseif method == "POST" and route == "/api/log" then
    local ok, message = pcall(hs.json.decode, body or "")
    if not ok or type(message) ~= "table" or type(message.text) ~= "string" then return json(400, { error = "bad log" }) end
    trail(string.format("client log from %s: %s", from, message.text:sub(1, 4000)))
    return json(200, { v = core.PROTOCOL, ok = true })
  end
  return json(404, { error = "not found" })
end

-- The knobs' own keys (.work/plans/knob-device-key.md): id → key (hex), enrolled over the bonded BLE link through the relay.
-- A knob signs each Wi-Fi request with its key and never holds the bridge token. Mode 600; never in the trail.
local DEVICES_FILE = CONFIG_DIR .. "/devices.json"
deckBridge.nonces = deckBridge.nonces or {}
deckBridge.rates = deckBridge.rates or {}
deckBridge.remoteAt = deckBridge.remoteAt or {}

local function knobDevices()
  local raw = readFile(DEVICES_FILE)
  if not raw or raw == "" then return {} end
  local ok, doc = pcall(hs.json.decode, raw)
  return ok and type(doc) == "table" and doc or {}
end

local function saveDevices(devices)
  local file = io.open(DEVICES_FILE, "w")
  if not file then return "cannot write devices.json" end
  file:write(next(devices) and hs.json.encode(devices, true) or "{}")
  file:close()
  os.execute("chmod 600 '" .. DEVICES_FILE .. "'")
  return nil
end

--- POST /api/enrol on 7352 only (the relay, from the knob's E line over bonded BLE): trusts the knob's key at once
--- (user, 2026-12-24: no dialog — the bonded link is the trust). Returns a problem or nil.
local function enrolKnob(message)
  local problem = core.enrolProblem(message, hs.hash.SHA256)
  if problem then return problem end
  local devices = knobDevices()
  if devices[message.id] == message.key then return nil end
  devices[message.id] = message.key
  problem = saveDevices(devices)
  if not problem then trail("knob " .. message.id .. " enrolled") end
  return problem
end

--- Revokes a knob's key: hs -c 'deckBridge.revokeKnob("<id>")'. The knob is BLE-only until it enrols again.
function deckBridge.revokeKnob(id)
  local devices = knobDevices()
  if not devices[id] then return "no knob " .. tostring(id) end
  devices[id] = nil
  local problem = saveDevices(devices)
  trail("knob " .. id .. " revoked")
  return problem or ("knob " .. id .. " revoked")
end

--- /api/* on both ports: the bearer token (watch, relay) or a knob's signature. A signed request gets a signed answer
--- (hmac(key, nonce \n sha256(body))), so a knob can tell the real bridge from an mDNS look-alike.
local function onApi(method, route, query, headers, body, target)
  local from = (headers or {})["X-Remote-Addr"] or "?"
  -- Behind the hub every request comes from localhost; the hub names the real peer. Trusted only from localhost.
  if deckBridge.behindHub and (from == "127.0.0.1" or from == "::1") and core.header(headers, "X-Clawd-Peer") then
    from = core.header(headers, "X-Clawd-Peer")
  end
  local device, key
  if not core.authorized(headers, deckBridge.config.token) then
    local now = os.time()
    local devices = knobDevices()
    local id, why = core.signedBy({ method = method, target = target or route, headers = headers, body = body },
      devices, now, deckBridge.nonces, hs.hash.hmacSHA256, hs.hash.SHA256)
    if not id then
      trail(string.format("401 %s %s from %s (%s)", method, route, from, why))
      return json(401, { error = "unauthorized" })
    end
    device, key = id, devices[id]
    if math.random(50) == 1 then core.pruneNonces(deckBridge.nonces, now) end
    -- A signed knob gets at most 300 requests a minute (it polls ~2 a second): a runaway or a stolen key cannot flood Orca.
    local rate = deckBridge.rates[id]
    if not rate or now - rate.start >= 60 then rate = { start = now, n = 0 } end
    rate.n = rate.n + 1
    deckBridge.rates[id] = rate
    if rate.n > 300 then return json(429, { error = "too many requests" }) end
    -- Through the tunnel (Cloudflare adds Cf-Ray): tell the owner once per remote session, so a stranger's use shows up.
    if core.header(headers, "Cf-Ray") then
      if now - (deckBridge.remoteAt[id] or 0) > 1800 then
        local country = core.header(headers, "Cf-Ipcountry") or "?"
        local notify = hs.task.new(os.getenv("HOME") .. "/.claude/tg-send.sh", nil,
          { "🛰 <b>Clawd</b>: шайба " .. id .. " на зв’язку віддалено (" .. country .. ")" })
        if notify then
          notify:setEnvironment({ HOME = os.getenv("HOME"),
            PATH = os.getenv("HOME") .. "/Library/pnpm/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" })
          notify:start()
        end
        trail("knob " .. id .. " remote session from " .. country)
      end
      deckBridge.remoteAt[id] = now
    end
  end
  local out, code, outHeaders = apiRoutes(method, route, query, headers, body, from)
  if not device or route == "/api/firmware" then return out, code, outHeaders end  -- the image: its md5 came over BLE
  local signed = {}
  for name, value in pairs(outHeaders or {}) do signed[name] = value end
  signed["X-Clawd-Sig"] = hs.hash.hmacSHA256(key, core.header(headers, "X-Clawd-Nonce") .. "\n" .. hs.hash.SHA256(out or ""))
  return out, code, signed
end

--- Port 7353, the only port a LAN client or a tunnel may reach: /api/* and nothing else.
local function onRemoteRequest(method, target, headers, body)
  local route, query = core.parseTarget(target)
  if route:sub(1, 5) == "/api/" then return onApi(method, route, query, headers, body, target) end
  return json(404, { error = "not found" })
end

--- Port 7352, localhost only: /api/* and the mock page (the WebSocket is attached in serve()).
local function onLocalRequest(method, target, headers, body)
  local route, query = core.parseTarget(target)
  if method == "GET" and route == "/api/wifi" then
    if not core.authorized(headers, deckBridge.config.token) then return json(401, { error = "unauthorized" }) end
    return json(200, { v = core.PROTOCOL, networks = wifiNetworks(), lan = deckBridge.lanURLs, remote = tunnelURL() })
  end
  if method == "POST" and route == "/api/enrol" then  -- localhost only: a key never arrives over the LAN or the tunnel
    if not core.authorized(headers, deckBridge.config.token) then return json(401, { error = "unauthorized" }) end
    local ok, message = pcall(hs.json.decode, body or "")
    local problem = enrolKnob(ok and message or nil)
    return json(problem and 400 or 200, { ok = problem == nil, error = problem })
  end
  if route:sub(1, 5) == "/api/" then return onApi(method, route, query, headers, body, target) end
  if method ~= "GET" or (route ~= "/" and route ~= "/index.html") then return "not found", 404, {} end
  local file = io.open(DIR .. "index.html", "r")
  if not file then return "index.html missing", 500, {} end
  local page = file:read("a")
  file:close()
  return page, 200, { ["Content-Type"] = "text/html; charset=utf-8", ["Cache-Control"] = "no-store" }
end

deckBridge.poller = hs.timer.doEvery(POLL_SECONDS, poll)
poll()

--- The screen for the panel: one without Orca's window when there is one, so the "device" sits
--- beside Orca instead of on top of it.
local function panelScreen()
  local app = hs.application.get(ORCA_BUNDLE)
  local orcaScreen = app and app:mainWindow() and app:mainWindow():screen()
  for _, screen in ipairs(hs.screen.allScreens()) do
    if screen ~= orcaScreen then return screen end
  end
  return hs.screen.mainScreen()
end

--- Opens the mock in a floating panel at the bottom-right of a screen. It stays above other windows
--- (full-screen Spaces too) and clicking it does not activate Hammerspoon, so focus stays in Orca.
function deckBridge.panel()
  if deckBridge.view then deckBridge.view:delete() end
  local screen = panelScreen():frame()
  local frame = { x = screen.x + screen.w - PANEL.w - 24, y = screen.y + screen.h - PANEL.h - 24, w = PANEL.w, h = PANEL.h }
  deckBridge.view = hs.webview.new(frame)
    :windowStyle({ "titled", "utility", "closable", "nonactivating" })
    :windowTitle("orca-deck")
    :level(hs.drawing.windowLevels.floating)
    :behaviorAsLabels({ "canJoinAllSpaces", "fullScreenAuxiliary" })
    :allowTextEntry(false)
    :url(string.format("http://127.0.0.1:%d/", PORT))
    :show()
  return "panel open"
end

--- Emits a synthetic event for the active worktree, to check ntfy and the clients' haptics:
---   hs -c 'return deckBridge.testEvent("attention")' </dev/null
function deckBridge.testEvent(kind)
  kind = kind == "done" and "done" or "attention"
  local target = deckBridge.worktrees[1] or { id = "test", name = "test" }
  for _, worktree in ipairs(deckBridge.worktrees) do
    if worktree.active then target = worktree end
  end
  local event = deckBridge.events:add({ kind = kind, worktreeId = target.id, worktree = target.name, agentId = "test" }, nowMs())
  announce(event)
  return string.format("test %s event for %s, seq %d", kind, target.name, event.seq)
end

function deckBridge.stop()
  if deckBridge.view then deckBridge.view:delete() end
  deckBridge.view = nil
  if deckBridge.poller then deckBridge.poller:stop() end
  if deckBridge.task and deckBridge.task:isRunning() then deckBridge.task:terminate() end
  for _, timer in ipairs(deckBridge.timers) do timer:stop() end
  if deckBridge.server then deckBridge.server:stop() end
  if deckBridge.remote then deckBridge.remote:stop() end
  if deckBridge.bonjour then deckBridge.bonjour:stop() end
  deckBridge.server, deckBridge.remote, deckBridge.bonjour = nil, nil, nil
  return "orca-deck bridge stopped"
end

--- Starts one listener under deckBridge[slot]. A reload can find the port still held by the instance
--- it just stopped (start() then reports port 0), so it retries for a few seconds.
local function listen(slot, port, interface, callback, websocket, attempt)
  attempt = attempt or 1
  local server = hs.httpserver.new(false, false):setInterface(interface):setPort(port):setCallback(callback)
  if websocket then server:websocket("/ws", websocket) end
  server:start()
  if server:getPort() == port then
    deckBridge[slot] = server
    trail(string.format("listening on port %d, interface %s", port, interface or "all"))
    return
  end
  server:stop()
  if attempt < 10 then
    later(0.5, function() listen(slot, port, interface, callback, websocket, attempt + 1) end)
  else
    hs.alert.show("orca-deck: port " .. port .. " stays busy", 3)
  end
end

-- Behind the Clawd hub the local port moves too (step 8.4a): the hub serves 7352 (HTTP + /ws) and proxies to 17352.
local HUB_LOCAL_PORT = 17352
listen("server", deckBridge.behindHub and HUB_LOCAL_PORT or PORT, "localhost", onLocalRequest, onMessage)
local HUB_REMOTE_PORT = 17353  -- the remote API behind the Clawd hub (localhost only)
if deckBridge.behindHub then
  listen("remote", HUB_REMOTE_PORT, "localhost", onRemoteRequest)
else
  listen("remote", REMOTE_PORT, not deckBridge.lan and "localhost" or nil, onRemoteRequest)
end

-- The knob finds the bridge on any network by mDNS (.work/plans/knob-wifi-auto.md § B): `_clawd._tcp` on the
-- remote port. The record carries no secret; the bearer token still guards /api/*. Only while 7353 is on the LAN.
if deckBridge.lan and not deckBridge.behindHub then
  local ok, service = pcall(hs.bonjour.service.new, "clawd-bridge", "_clawd._tcp", REMOTE_PORT)
  if ok and service then
    deckBridge.bonjour = service:publish(true, function(_, message, problem)
      if message == "error" then trail("mdns: publish failed " .. tostring(problem)) end
    end)
  else
    trail("mdns: cannot create the service")
  end
end

return string.format("orca-deck bridge starting: local http://localhost:%d/, remote API %s:%d", PORT,
  deckBridge.behindHub and "behind the Clawd hub, localhost" or deckBridge.lan and "all interfaces" or "localhost",
  deckBridge.behindHub and HUB_REMOTE_PORT or REMOTE_PORT)
