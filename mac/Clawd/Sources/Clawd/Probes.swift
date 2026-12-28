import Foundation

/// The health checks, one per service (.work/plans/clawd-hub.md § Design). Each runs off the main thread and never
/// prints a host, a token or a password into a summary.
enum Probes {
    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let config = home.appendingPathComponent(".config/orca-deck")

    /// A child of the hub (phase 5): its state and last exit, read on the main actor before the probes run.
    struct Child: Sendable { var state: Supervisor.State; var lastExit: Int32? }

    static func check(_ service: ServiceInfo, knob: KnobStatus?, pause: Pauses.Entry?, child: Child? = nil) async -> Health {
        if let pause { return paused(pause) }
        if let child, service.id != "renew", let failure = childFailure(child) { return failure }
        switch service.id {
        case "relay": return await relay(service, knob: knob, child: child)
        case "bridge": return await bridge()
        case "tunnel": return await tunnel(service, child: child)
        case "renew": return await renew(service, child: child)
        case "calendar": return helper("Clawd Calendar.app", build: "bridge/calendar/build.sh")
        case "wifi": return helper("Clawd Wi-Fi.app", build: "bridge/wifi/build.sh")
        default: return .unknown
        }
    }

    /// A paused service is not probed: stopped on purpose is not a failure.
    private static func paused(_ entry: Pauses.Entry) -> Health {
        var summary = "на паузі"
        if let until = entry.until {
            let formatter = DateFormatter()
            formatter.dateFormat = Calendar.current.isDateInToday(until) ? "HH:mm" : "d MMM HH:mm"
            formatter.locale = Locale(identifier: "uk_UA")
            summary += " до \(formatter.string(from: until))"
        }
        if entry.reason == .battery { summary += " · Мак на батареї" }
        return Health(level: .paused, summary: summary)
    }

    /// nil while the child runs; otherwise why it does not.
    private static func childFailure(_ child: Child) -> Health? {
        let facts = childFacts(child)
        switch child.state {
        case .running, .waiting: return nil
        case .stopped: return Health(level: .failed, summary: "не запущений", facts: facts)
        case .restarting(_, let exit): return Health(level: .warning, summary: "перезапускається · вийшов з кодом \(exit)", facts: facts)
        case .flapping(let exit): return Health(level: .failed, summary: "рестарти по колу · вихід \(exit) · перезапусти вручну", facts: facts)
        }
    }

    private static func childFacts(_ child: Child) -> [(String, String)] {
        var facts: [(String, String)] = [("Запущений", "хабом (дочірній процес)")]
        switch child.state {
        case .running(let pid, let since): facts += [("PID", "\(pid)"), ("Працює з", Format.date(since.timeIntervalSince1970))]
        case .waiting(let until): facts.append(("Наступний запуск", Format.date(until.timeIntervalSince1970)))
        default: break
        }
        if let exit = child.lastExit { facts.append(("Останній вихід", "\(exit)")) }
        return facts
    }

    // MARK: launchd

    struct Job { var running: Bool; var pid: Int?; var lastExit: Int?; var loaded: Bool }

    /// `launchctl print gui/<uid>/<label>`: state, pid and last exit code. Not loaded → `loaded: false`.
    static func job(_ label: String) async -> Job {
        let (status, out) = await Shell.run("/bin/launchctl", ["print", "gui/\(getuid())/\(label)"])
        guard status == 0 else { return Job(running: false, pid: nil, lastExit: nil, loaded: false) }
        func value(_ key: String) -> String? {
            out.split(separator: "\n").lazy
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { $0.hasPrefix(key + " = ") }
                .map { String($0.dropFirst(key.count + 3)) }
        }
        let running = value("state") == "running"
        return Job(running: running, pid: value("pid").flatMap { Int($0) },
                   lastExit: value("last exit code").flatMap { Int($0.prefix { $0 == "-" || $0.isNumber }) },
                   loaded: true)
    }

    private static func jobFacts(_ service: ServiceInfo, _ job: Job) -> [(String, String)] {
        var facts: [(String, String)] = [("launchd", service.label ?? "—")]
        if let pid = job.pid { facts.append(("PID", "\(pid)")) }
        if let exit = job.lastExit { facts.append(("Останній вихід", "\(exit)")) }
        return facts
    }

    // MARK: services

    private static func relay(_ service: ServiceInfo, knob: KnobStatus?, child: Child?) async -> Health {
        var facts: [(String, String)]
        if let child {
            facts = childFacts(child)
        } else {
            let job = await job(service.label ?? "")
            facts = jobFacts(service, job)
            guard job.loaded else { return Health(level: .failed, summary: "LaunchAgent не завантажений", facts: facts) }
            guard job.running else {
                return Health(level: .failed, summary: "не запущений" + (job.lastExit.map { " · вихід \($0)" } ?? ""), facts: facts)
            }
        }
        guard let knob, let silence = knob.silence else {
            return Health(level: .warning, summary: "працює · шайба ще нічого не надіслала", facts: facts)
        }
        facts.append(("Останній рядок шайби", Format.ago(silence)))
        if knob.isLinked {
            return Health(level: .ok, summary: "працює · шайба на \(knob.link?.uppercased() ?? "?")", facts: facts)
        }
        // Not a relay failure: the knob may be away, asleep or in remote mode (it then talks to the bridge directly).
        return Health(level: .warning, summary: "працює · шайба мовчить \(Format.ago(silence))", facts: facts)
    }

    private static func bridge() async -> Health {
        let local = Shell.portOpen(7352), lan = Shell.portOpen(7353)
        let behindHub = await MainActor.run { BridgeFront.shared.isOn }
        var facts: [(String, String)] = [("7352 (localhost)", local ? "слухає" : "закритий"),
                                         ("7353 (LAN, тунель)", lan ? (behindHub ? "слухає хаб" : "слухає") : "закритий")]
        // Since step 9 the hub answers every route and (hubPolls) writes ntfy and the day file. The Lua bridge is only the
        // key presser while Clawd has no Accessibility; without either, the knob's crown and keys do nothing.
        var keysProblem: String?
        if behindHub {
            let lua = Shell.portOpen(UInt16(BridgeFront.luaLocalPort))
            let trusted = Input.trusted
            let hubPolls = BridgeState.hubPolls
            facts.append(("Поллер (ntfy, файл дня)", hubPolls ? "хаб" : "Lua"))
            facts.append(("Accessibility для Clawd", trusted ? "є" : "немає"))
            facts.append(("Lua-міст (17352)", lua ? "слухає" : "вимкнений"))
            if !hubPolls && !lua { return Health(level: .failed, summary: "поллер на Lua, а Lua-міст не слухає", facts: facts) }
            if !trusted && !lua { keysProblem = "клавіші шайби не працюють: дай Clawd Accessibility" }
        }
        guard local else {
            return Health(level: .failed, summary: "не відповідає · перезапусти міст у дашборді", facts: facts)
        }
        let started = Date()
        guard let state = await bridgeState() else {
            return Health(level: .failed, summary: "порт відкритий, але /api/state не відповідає", facts: facts)
        }
        facts.append(("/api/state", "\(Int(Date().timeIntervalSince(started) * 1000)) мс · \(state) сесій"))
        if !lan { return Health(level: .warning, summary: "працює, але 7353 закритий: годинник і тунель без мосту", facts: facts) }
        if let keysProblem { return Health(level: .warning, summary: keysProblem, facts: facts) }
        return Health(level: .ok, summary: "працює · \(state) сесій", facts: facts)
    }

    /// `GET /api/state` on localhost with the bridge's own token (read here, never shown). Returns the worktree count.
    private static func bridgeState() async -> Int? {
        guard let data = try? Data(contentsOf: config.appendingPathComponent("bridge.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String,
              let url = URL(string: "http://127.0.0.1:7352/api/state") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (body, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let state = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return (state["worktrees"] as? [Any])?.count ?? 0
    }

    private static func tunnel(_ service: ServiceInfo, child: Child?) async -> Health {
        let facts: [(String, String)]
        if let child {
            facts = childFacts(child)
        } else {
            let job = await job(service.label ?? "")
            facts = jobFacts(service, job)
            guard job.loaded else { return Health(level: .failed, summary: "LaunchAgent не завантажений", facts: facts) }
            guard job.running else { return Health(level: .failed, summary: "не запущений", facts: facts) }
        }
        // cloudflared keeps a few connections; the last word in its log says whether one is up.
        let tail = Shell.tail(service.log, bytes: 64_000)
        let up = tail.range(of: "Registered tunnel connection", options: .backwards)?.lowerBound
        let down = ["Connection terminated", "Unregistered tunnel connection", " ERR "]
            .compactMap { tail.range(of: $0, options: .backwards)?.lowerBound }.max()
        if let up, down.map({ up > $0 }) ?? true { return Health(level: .ok, summary: "з'єднання є", facts: facts) }
        if up == nil && down == nil { return Health(level: .ok, summary: "працює", facts: facts) }
        return Health(level: .warning, summary: "працює, але останнє з'єднання обірвалось", facts: facts)
    }

    private static func renew(_ service: ServiceInfo, child: Child?) async -> Health {
        var facts: [(String, String)]
        if let child {
            facts = childFacts(child)
            if case .flapping = child.state { return Health(level: .failed, summary: "не запускається", facts: facts) }
        } else {
            let job = await job(service.label ?? "")
            facts = jobFacts(service, job)
            guard job.loaded else { return Health(level: .failed, summary: "LaunchAgent не завантажений", facts: facts) }
        }
        let raw = (try? String(contentsOf: config.appendingPathComponent("apex-signed-until"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let until = ISO8601DateFormatter().date(from: raw) else {
            return Health(level: .warning, summary: "не знаю, до коли підписаний годинник", facts: facts)
        }
        facts.append(("Підписаний до", Format.date(until.timeIntervalSince1970)))
        let lastLine = Shell.tail(service.log, bytes: 4_000).split(separator: "\n").last.map(String.init) ?? ""
        if !lastLine.isEmpty { facts.append(("Останній запуск", String(lastLine.prefix(120)))) }
        let left = until.timeIntervalSinceNow
        if left <= 0 {
            return Health(level: .failed, summary: "підпис закінчився \(Format.date(until.timeIntervalSince1970))", facts: facts)
        }
        if left < 2 * 86400 {
            return Health(level: .warning, summary: "підпис до \(Format.date(until.timeIntervalSince1970)) — скоро", facts: facts)
        }
        return Health(level: .ok, summary: "підписаний до \(Format.date(until.timeIntervalSince1970))", facts: facts)
    }

    private static func helper(_ bundle: String, build: String) -> Health {
        let path = config.appendingPathComponent("bin/\(bundle)").path
        let facts = [("Бандл", path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))]
        guard FileManager.default.fileExists(atPath: path) else {
            return Health(level: .failed, summary: "не зібраний · \(build)", facts: facts)
        }
        return Health(level: .ok, summary: "готовий", facts: facts)
    }
}
