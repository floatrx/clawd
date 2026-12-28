import AppKit
import IOKit.pwr_mgt
import AsyncHTTPClient
import ClawdCore
import Foundation
import NIOCore

/// Step 8.6 (.work/plans/clawd-hub-bridge.md): `/api/cmd` and `/api/agent` in Swift. They move together because `say` /
/// `answer` record their progress ("sending" → sent ✓ / failed) and `/api/agent` shows it to the knob and the watch.
/// Commands move one at a time: those in `swiftCommands` run here, every other one is forwarded unchanged to the Lua
/// bridge's own /api/cmd. `go` / `enter` stay with Lua until the user agrees to a test (they switch the screen).
actor CommandCenter {
    static let shared = CommandCenter()
    static let swiftCommands: Set<String> = ["say", "answer", "go", "enter", "mac", "turn", "tab", "next", "send", "jog",
                                             "focus", "stay_awake", "pr", "meeting", "wifi_add", "app"]
    /// Commands that post key / scroll / media events: Swift runs them only once Clawd has Accessibility (else Lua does).
    static let keyCommands: Set<String> = ["tab", "next", "send", "jog"]
    static let detailTTL = 3.0
    static let historyBackoff = 30.0
    static let pendingDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/hooks/next-pending")

    struct Progress { var at: Int; var ok: Bool?; var note: String? }
    struct Detail { var message: String?; var question: Question?; var at: Date; var since: JSON? }

    private var sends: [String: Progress] = [:]
    private var answers: [String: Progress] = [:]
    private var details: [String: Detail] = [:]
    private var fetching: Set<String> = []
    private var failedAt: [String: Date] = [:]

    // MARK: /api/cmd

    /// Runs one command and returns the ack JSON, or nil when Lua should take it (the caller forwards the request).
    func run(_ message: JSON, via: String) async -> JSON? {
        let cmd = message["cmd"]?.string
        let luaUp = Shell.portOpen(UInt16(BridgeFront.luaLocalPort))
        guard let cmd, Self.swiftCommands.contains(cmd) else {
            // Lua's run(): the refusal first, then "unknown command". The Lua bridge, while loaded, still takes it.
            if luaUp { return nil }
            return Self.ack(cmd ?? "nil", Core.commandRefusal(cmd ?? "nil", via) ?? "unknown command")
        }
        let needsKeys = Self.keyCommands.contains(cmd) || (cmd == "mac" && Input.mediaKeys[message["action"]?.string ?? ""] != nil)
        if needsKeys && !Input.trusted {
            Input.askForTrust()  // macOS lists Clawd under Accessibility; until it is on, a loaded Lua bridge presses the keys
            if luaUp { return nil }
            return Self.ack(cmd, "Clawd needs Accessibility to press keys (System Settings → Privacy → Accessibility)")
        }
        let front = await MainActor.run { NSWorkspace.shared.frontmostApplication?.localizedName ?? "?" }
        SwiftRoutes.trail("cmd \(cmd) via \(via) · front=\(front) [swift]")
        if let refusal = Core.commandRefusal(cmd, via) { return Self.ack(cmd, refusal) }
        switch cmd {
        case "say":
            let problem = await say(message)
            return Self.ack(cmd, problem, problem == nil ? "sending" : nil)
        case "answer":
            let problem = await answer(message)
            return Self.ack(cmd, problem, problem == nil ? "answering" : nil)
        case "go":
            return Self.ack(cmd, await go(message["id"]?.string, message["pane"]?.string))
        case "enter":
            return Self.ack(cmd, await MainActor.run { () -> String? in
                guard let app = Input.orca else { return "Orca is not running" }
                app.activate()
                return nil
            })
        case "turn":
            // Orca's RPC, not its Next / Previous worktree chord: a posted chord acked but Orca (Electron) ignored it,
            // in front and in the background (2026-12-29). worktree.ps lists by recent activity, so that order moves on
            // every switch and −1 did not undo +1; a stable order (repo, branch, id) does. Wraps like Orca.
            let back = (message["step"]?.luaNumber ?? 1) < 0
            let list = await BridgeState.shared.worktrees.filter { $0.id != nil }
                .sorted { ($0.repo ?? "", $0.name ?? "", $0.id ?? "") < ($1.repo ?? "", $1.name ?? "", $1.id ?? "") }
            guard !list.isEmpty else { return Self.ack(cmd, "no worktrees yet") }
            let at = list.firstIndex { $0.active } ?? 0
            let next = list[(at + (back ? -1 : 1) + list.count) % list.count]
            return Self.ack(cmd, await go(next.id, nil))
        case "tab":
            return Self.ack(cmd, await pressInOrca(Input.nextTab, background: false))
        case "next":
            return Self.ack(cmd, await pressInOrca(Input.right, background: false))
        case "send":
            return Self.ack(cmd, await pressInOrca(Input.returnKey, background: false))
        case "jog":
            return Self.ack(cmd, await Self.jog(message))
        case "mac":
            return Self.ack(cmd, await Self.mac(message))
        case "focus":
            return Self.ack(cmd, Self.focus(message))
        case "stay_awake":
            let on = message["on"].isTrue
            await Self.stayAwake(on)
            return Self.ack(cmd, nil, on ? "the Mac stays awake" : "the Mac may sleep")
        case "pr":
            return Self.ack(cmd, await Self.pr(message))
        case "app":
            return Self.ack(cmd, await FeedsCenter.shared.command(message))
        case "meeting":
            return Self.ack(cmd, await LocalRoutes.shared.meetingCommand(message))
        case "wifi_add":
            let problem = await LocalRoutes.shared.wifiAdd()
            return Self.ack(cmd, problem, problem == nil ? "asking on the Mac" : nil)
        default:
            return nil
        }
    }

    /// go: Orca opens the worktree (`worktree.activate`, navigation "host") or reveals a terminal pane
    /// (`terminal.reveal`) — the RPCs bridge/reveal.cjs called. Answers at once; the outcome goes to the trail.
    private func go(_ id: String?, _ pane: String?) async -> String? {
        guard let id, !id.isEmpty else { return "go needs an id" }
        guard await Self.orcaRunning() else { return "Orca is not running" }
        let method: String, params: JSON, label: String
        if let pane, !pane.isEmpty {
            let parts = pane.split(separator: ":", maxSplits: 1).map(String.init)
            var fields: [String: JSON] = ["worktreeId": .string(id), "tabId": .string(parts[0])]
            if parts.count > 1 { fields["leafId"] = .string(parts[1]) }
            (method, params, label) = ("terminal.reveal", .object(fields), "reveal")
        } else {
            (method, params, label) = ("worktree.activate", ["worktree": .string("id:" + id), "navigation": "host"], "activate")
        }
        Task {
            do {
                let result = try await OrcaClient().call(method, params)
                let verdict = result["navigated"] ?? result["activated"] ?? .null
                SwiftRoutes.trail("\(label) → \(verdict == .bool(true) ? "true" : verdict == .bool(false) ? "false" : "\(verdict)") [swift]")
            } catch {
                SwiftRoutes.trail("\(label) → failed: \(error) [swift]")
            }
            try? await Task.sleep(for: .milliseconds(120))
            await BridgeState.shared.poll()
        }
        return nil
    }

    private func pressInOrca(_ chord: Input.Chord, background: Bool) async -> String? {
        let problem = await Input.pressInOrca(chord, background: background)
        if problem == nil {
            Task {
                try? await Task.sleep(for: .milliseconds(120))  // REPOLL_SECONDS: the state follows the press
                await BridgeState.shared.poll()
            }
        }
        return problem
    }

    /// focus: the Focus mode through the user's Shortcuts ("Knob Focus On" / "Off"); a failure shows in /api/mac.
    private static func focus(_ message: JSON) -> String? {
        let (name, problem) = Core.focusShortcut(message)
        if let problem { return problem }
        guard let name else { return "no shortcut for that" }
        let on = message["on"].isTrue
        Task {
            let result = await Proc.run("/usr/bin/shortcuts", ["run", name], timeout: 30)
            let error: String? = switch result {
            case .none: "Shortcut \"\(name)\": cannot run shortcuts"
            case .some(let r) where r.code != 0:
                "Shortcut \"\(name)\": " + (r.err.split(separator: "\n").first.map(String.init) ?? "exit \(r.code)")
            default: nil
            }
            await MacStatus.shared.setFocusError(error)
            SwiftRoutes.trail("focus \(on) → \(error ?? "ok") [swift]")
        }
        return nil
    }

    /// stay_awake: hs.caffeinate.set("systemIdle", on) = an IOPM assertion against idle system sleep. The first time Swift
    /// takes it, the Lua bridge is told "off" too, so a hold it took before the move does not linger.
    @MainActor private static var assertion: IOPMAssertionID = 0
    @MainActor private static var toldLua = false

    @MainActor
    private static func stayAwake(_ on: Bool) async {
        if !toldLua {
            toldLua = true
            let token = BridgeFront.config()["token"] as? String ?? ""
            _ = await LuaCommand.forward(headers: ["Authorization": "Bearer " + token, "Content-Type": "application/json"],
                                         body: Data(#"{"cmd":"stay_awake","on":false}"#.utf8))
        }
        if on, assertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Clawd: the knob keeps the Mac awake" as CFString,
                                        &assertion)
        } else if !on, assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
        SwiftRoutes.trail("stay awake \(on ? "on" : "off") [swift]")
    }

    /// pr: open a PR in the browser, or rerun its failed workflow runs (gh run rerun --failed).
    private static func pr(_ message: JSON) async -> String? {
        let (problem, found) = Core.prProblem(message, await PRRadar.shared.prs)
        if let problem { return problem }
        guard let found else { return "unknown PR" }
        if message["action"]?.string == "open" {
            guard let link = found.url.flatMap(URL.init(string:)) else { return "the PR has no URL" }
            _ = await MainActor.run { NSWorkspace.shared.open(link) }
            return nil
        }
        for run in found.failedRuns {
            Task {
                let result = await Proc.run(PRRadar.gh, ["run", "rerun", "\(run)", "--failed", "-R", found.repo], timeout: 60)
                let verdict = result.map { $0.code == 0 ? "ok" : ($0.err.split(separator: "\n").first.map(String.init) ?? "exit \($0.code)") }
                SwiftRoutes.trail("pr rerun \(found.key) run \(run) → \(verdict ?? "gh not found") [swift]")
                await PRRadar.shared.expire()  // the next GET refreshes: the checks are running again
            }
        }
        return nil
    }

    /// jog: the knob's Jog Wheel acts on the front app, as the keyboard would (bridge.lua jogCommand).
    @MainActor
    private static func jog(_ message: JSON) -> String? {
        if let problem = Core.jogProblem(message) { return problem }
        if message["reset"].isTruthy {
            Input.press(Input.resetZoom)
            return nil
        }
        let value = Int(message["value"]?.luaNumber ?? 0)
        if message["mode"]?.string == "scroll" {
            Input.scroll(lines: Int32(value * 3))  // 3 lines a detent, down for +
            return nil
        }
        guard let chords = Input.jog[message["mode"]?.string ?? ""] else { return "unknown jog mode" }
        for _ in 0..<abs(value) { Input.press(value > 0 ? chords.up : chords.down) }
        return nil
    }

    /// mac: media keys to whatever player has them; the output volume / mute; the mic mute / level (bridge.lua macCommand).
    @MainActor
    private static func mac(_ message: JSON) -> String? {
        if let problem = Core.macProblem(message) { return problem }
        let action = message["action"]?.string ?? ""
        if let key = Input.mediaKeys[action] {
            Input.mediaKey(key)
            return nil
        }
        if action == "inmute" || action == "involume" {
            guard let mic = Audio.defaultDevice(input: true) else { return "no microphone" }
            if action == "inmute" {
                let want = message["value"]?.bool ?? !(Audio.muted(mic, input: true) ?? false)
                guard Input.setMuted(mic, input: true, want) else { return "the microphone cannot mute" }
                SwiftRoutes.trail("mic \(want ? "muted" : "live") [swift]")
            } else {
                let level = max(0, min(100, (Audio.volume(mic, input: true) ?? 0) * 100 + (message["value"]?.luaNumber ?? 0)))
                _ = Input.setVolume(mic, input: true, level / 100)
            }
            return nil
        }
        guard let device = Audio.defaultDevice(input: false) else { return "no output device" }
        if action == "mute" {
            _ = Input.setMuted(device, input: false, !(Audio.muted(device, input: false) ?? false))
        } else {
            let volume = max(0, min(100, (Audio.volume(device, input: false) ?? 0) * 100 + (message["value"]?.luaNumber ?? 0)))
            _ = Input.setVolume(device, input: false, volume / 100)
            if volume > 0, Audio.muted(device, input: false) == true { _ = Input.setMuted(device, input: false, false) }
        }
        return nil
    }

    static func ack(_ cmd: String, _ problem: String?, _ note: String? = nil) -> JSON {
        var out: [String: JSON] = ["type": "ack", "v": .number(Double(Core.PROTOCOL)), "cmd": .string(cmd), "ok": .bool(problem == nil)]
        if let text = problem ?? note { out["note"] = .string(text) }
        return .object(out)
    }

    private static func orcaRunning() async -> Bool {
        await MainActor.run { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca").isEmpty }
    }

    private static func nowMs() -> Int { Int(Date().timeIntervalSince1970 * 1000) }

    /// `say`: a prompt into a chat session (agent.send). Answers at once; the send runs on and records its outcome.
    private func say(_ message: JSON) async -> String? {
        if let problem = Core.sayProblem(message) { return problem }
        let worktrees = await BridgeState.shared.worktrees
        guard let (agent, _) = Core.agentById(worktrees, message["id"]?.string) else { return "unknown agent" }
        guard let sessionId = Core.sessionIdOf(agent.id) else { return "only chat agents take text" }
        guard await Self.orcaRunning() else { return "Orca is not running" }
        let text = (message["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let started = Date()
        sends[agent.id] = Progress(at: Self.nowMs(), note: "sending")
        let agentId = agent.id
        Task {
            do {
                _ = try await OrcaAgent(sessionId: sessionId).say(text)
                await self.record(send: agentId, Progress(at: Self.nowMs(), ok: true))
                let pending = Self.pendingDir.appendingPathComponent(sessionId)
                let variants = Core.parseVariants(try? String(contentsOf: pending, encoding: .utf8))
                if Core.usesVariants(text, variants) { try? FileManager.default.removeItem(at: pending) }
                SwiftRoutes.trail("say \(sessionId) (\(text.count) chars) → sent in \(Int(Date().timeIntervalSince(started) * 1000)) ms [swift]")
                await BridgeState.shared.poll()
            } catch {
                await self.record(send: agentId, Progress(at: Self.nowMs(), ok: false, note: "\(error)"))
                SwiftRoutes.trail("say \(sessionId) (\(text.count) chars) → failed: \(error) [swift]")
            }
        }
        return nil
    }

    /// `answer`: a pick for the agent's pending question (agentSession.respondToQuestion, or the stop-then-send fallback).
    private func answer(_ message: JSON) async -> String? {
        if let problem = Core.answerProblem(message) { return problem }
        let worktrees = await BridgeState.shared.worktrees
        guard let (agent, _) = Core.agentById(worktrees, message["id"]?.string) else { return "unknown agent" }
        guard let sessionId = Core.sessionIdOf(agent.id) else { return "only chat agents ask questions" }
        guard await Self.orcaRunning() else { return "Orca is not running" }
        var request: [String: JSON] = ["itemId": message["itemId"] ?? .null,
                                       "revision": .number((message["revision"]?.number ?? 0).rounded(.down))]
        if let option = message["optionId"] { request["optionId"] = option }
        if let picks = message["answers"] { request["answers"] = picks }
        let started = Date()
        answers[agent.id] = Progress(at: Self.nowMs(), note: "answering")
        let agentId = agent.id
        Task {
            let ms = { Int(Date().timeIntervalSince(started) * 1000) }
            do {
                _ = try await OrcaAgent(sessionId: sessionId).answer(.object(request))
                await self.record(answer: agentId, Progress(at: Self.nowMs(), ok: true), clearDetail: true)
                SwiftRoutes.trail("answer \(sessionId) → answered in \(ms()) ms [swift]")
                await BridgeState.shared.poll()
            } catch {
                await self.record(answer: agentId, Progress(at: Self.nowMs(), ok: false, note: "\(error)"))
                SwiftRoutes.trail("answer \(sessionId) → failed in \(ms()) ms: \(error) [swift]")
            }
        }
        return nil
    }

    private func record(send id: String, _ progress: Progress) { sends[id] = progress }
    private func record(answer id: String, _ progress: Progress, clearDetail: Bool = false) {
        answers[id] = progress
        if clearDetail { details[id] = nil }  // the answered question must not linger in GET /api/agent
    }

    // MARK: /api/agent

    /// GET /api/agent?id= — Lua's agentDetail: the full last message (history, refreshed in the background), the Next
    /// variants, the pending question, and the send / answer progress. nil = unknown agent.
    func detail(_ id: String?) async -> JSON? {
        let (worktrees, rawLast) = await (BridgeState.shared.worktrees, BridgeState.shared.rawLast)
        guard let (agent, worktree) = Core.agentById(worktrees, id) else { return nil }
        let sessionId = Core.sessionIdOf(agent.id)
        let cached = details[agent.id]
        if let sessionId, cached == nil || cached?.since != agent.since || Date().timeIntervalSince(cached!.at) > Self.detailTTL {
            refresh(agent, sessionId)
        }
        // An empty history text (40 items of tool calls) counts as missing: Orca's 200-character cut is better.
        let fresh = cached != nil && cached?.since == agent.since && !(cached?.message ?? "").isEmpty
        var out: [String: JSON] = [
            "v": .number(Double(Core.PROTOCOL)), "id": .string(agent.id), "chat": .bool(agent.chat), "bucket": .string(agent.bucket),
            "message": .string(Core.stripNextLines(fresh ? cached?.message : rawLast[agent.id] ?? "")),
            "full": .bool(fresh || sessionId == nil),
            "next": .array((sessionId.map { Core.parseVariants(try? String(contentsOf: Self.pendingDir.appendingPathComponent($0), encoding: .utf8)) } ?? [])
                .map { .string($0) }),
        ]
        if let value = worktree.id { out["worktreeId"] = .string(value) }
        if let value = worktree.name { out["worktree"] = .string(value) }
        if let value = agent.kind { out["kind"] = .string(value) }
        if let value = agent.state { out["state"] = .string(value) }
        if let value = agent.since { out["since"] = value }
        if cached?.since == agent.since, let question = cached?.question,
           let data = try? JSONEncoder().encode(question), let json = try? JSONDecoder().decode(JSON.self, from: data) {
            out["question"] = json
        }
        if let send = sends[agent.id] { out["send"] = Self.json(send) }
        if let answer = answers[agent.id] { out["answer"] = Self.json(answer) }
        return .object(out)
    }

    private static func json(_ progress: Progress) -> JSON {
        var out: [String: JSON] = ["at": .number(Double(progress.at))]
        if let ok = progress.ok { out["ok"] = .bool(ok) }
        if let note = progress.note { out["note"] = .string(note) }
        return .object(out)
    }

    private func refresh(_ agent: Agent, _ sessionId: String) {
        guard !fetching.contains(agent.id) else { return }
        if let failed = failedAt[agent.id], Date().timeIntervalSince(failed) < Self.historyBackoff { return }
        fetching.insert(agent.id)
        let id = agent.id, since = agent.since
        Task {
            do {
                let history = try await OrcaAgent(sessionId: sessionId).history()
                await self.store(id, Detail(message: history["message"]?.string, question: Core.questionOf(history["question"]),
                                            at: Date(), since: since))
            } catch {
                await self.failed(id)
                SwiftRoutes.trail("history \(sessionId) failed: \(error) [swift]")
            }
        }
    }

    private func store(_ id: String, _ detail: Detail) { fetching.remove(id); failedAt[id] = nil; details[id] = detail }
    private func failed(_ id: String) { fetching.remove(id); failedAt[id] = Date() }
}

/// Forwards a command Swift does not run yet to the Lua bridge's /api/cmd, unchanged (its auth runs there again).
enum LuaCommand {
    static func forward(headers: [String: String], body: Data) async -> SwiftRoutes.Reply {
        var request = HTTPClientRequest(url: "http://127.0.0.1:\(BridgeFront.luaLocalPort)/api/cmd")
        request.method = .POST
        let skipped: Set<String> = ["host", "content-length", "connection", "transfer-encoding"]
        for (name, value) in headers where !skipped.contains(name.lowercased()) { request.headers.add(name: name, value: value) }
        request.body = .bytes(ByteBuffer(bytes: body))
        do {
            let answer = try await HTTPClient.shared.execute(request, timeout: .seconds(30))
            let data = try await answer.body.collect(upTo: 1 << 20)
            return SwiftRoutes.Reply(status: Int(answer.status.code), body: Data(buffer: data))
        } catch {
            // The Lua bridge is off (step 9): only a key command lands here, and only while Clawd lacks Accessibility.
            return SwiftRoutes.json(502, ["error": "Clawd needs Accessibility to press keys (System Settings → Privacy → Accessibility)"])
        }
    }
}
