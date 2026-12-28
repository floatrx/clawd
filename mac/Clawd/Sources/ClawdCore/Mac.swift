import Foundation

/// Claude plan limits, CPU, Now Playing and the Mac's LAN URLs.
extension Core {
    /// Claude plan limits from GET api.anthropic.com/api/oauth/usage (the endpoint Orca's status bar uses):
    /// session / week percents, their reset times, the week's severity, per-model limits and the week's breakdown;
    /// nil when the answer has neither window.
    public static func claudeUsageOf(_ doc: JSON?) -> ClaudeUsage? {
        guard let doc, doc.isTable else { return nil }
        func pct(_ window: JSON?) -> Int? {
            guard let window, window.isTable, let u = window["utilization"].luaNumber else { return nil }
            return Lua.round(u)
        }
        var out = ClaudeUsage(session: pct(doc["five_hour"]), week: pct(doc["seven_day"]))
        if out.session == nil && out.week == nil { return nil }
        out.sessionResets = doc["five_hour"]?["resets_at"]
        out.weekResets = doc["seven_day"]?["resets_at"]
        // The week's severity (normal / warning / critical) and the per-model weekly limits ("Fable 0 %").
        for limit in doc["limits"]?.luaItems ?? [] where limit.isTable {
            let kind = limit["kind"]?.string
            if kind == "weekly_all" { out.weekSeverity = limit["severity"] }
            if kind == "weekly_scoped", let model = limit["scope"]?["model"]?["display_name"]?.string,
                let percent = limit["percent"].luaNumber, let rounded = Lua.round(percent)
            {
                out.models.append(.init(name: model, percent: rounded))
            }
        }
        // What the week went on: Claude Code / Cowork / Chats … (percent of the week's use), the non-zero ones.
        for row in doc["seven_day_breakdown"]?["rows"]?.luaItems ?? [] where row.isTable {
            if let percent = row["percent"].luaNumber, percent > 0, let rounded = Lua.round(percent) {
                out.breakdown.append(.init(name: row["display_name"] ?? row["key"], percent: rounded))
            }
        }
        return out
    }

    /// Keychain services where Claude Code may keep the OAuth credentials of `configDir` (its CLAUDE_CONFIG_DIR):
    /// "Claude Code-credentials-<first 8 hex of sha256(configDir)>" for a custom dir, then the default one.
    public static func credentialServices(_ configDir: String?, _ sha256hex: (String) -> String = Hash.sha256Hex)
        -> [String]
    {
        var out = [String]()
        if let configDir, configDir != "" {
            out.append("Claude Code-credentials-" + Lua.string(sha256hex(configDir).utf8.prefix(8)))
        }
        out.append("Claude Code-credentials")
        return out
    }

    /// CPU busy percent between two CPU tick samples; nil without a previous one or when no ticks passed.
    public static func cpuPercent(_ previous: CPUTicks?, _ current: CPUTicks?) -> Int? {
        guard let previous, let current else { return nil }
        let active = current.active - previous.active
        let idle = current.idle - previous.idle
        if active + idle <= 0 { return nil }
        return Lua.round(100 * active / (active + idle))
    }

    /// "YouTube\t(3) Song - YouTube" → { source = "YouTube", title = "Song" }; nil for an empty answer.
    /// The browser tab title carries a notification count in front and the site's name behind.
    public static func nowPlayingOf(_ raw: String?) -> NowPlaying? {
        guard let raw else { return nil }
        // ^([^\t]+)\t(.-)%s*$ — the source runs to the first tab; the title loses its trailing whitespace.
        let bytes = Array(raw.utf8)
        guard let tab = bytes.firstIndex(of: 9), tab > 0 else { return nil }
        var title = Array(bytes[(tab + 1)...])
        while let last = title.last, Lua.isSpace(last) { title.removeLast() }
        guard !title.isEmpty else { return nil }
        // gsub("^%(%d+%)%s*", ""): a leading "(3) ".
        if title.first == 40, let close = title.firstIndex(of: 41), close > 1,
            title[1..<close].allSatisfy(Lua.isDigit)
        {
            var rest = title[(close + 1)...]
            while let b = rest.first, Lua.isSpace(b) { rest = rest.dropFirst() }
            title = Array(rest)
        }
        // gsub("%s*%- YouTube$", ""): a trailing " - YouTube".
        let suffix = Array("- YouTube".utf8)
        if title.count >= suffix.count, Array(title.suffix(suffix.count)) == suffix {
            title.removeLast(suffix.count)
            while let last = title.last, Lua.isSpace(last) { title.removeLast() }
        }
        return NowPlaying(source: Lua.string(bytes[..<tab]), title: clip(Lua.string(title), 120))
    }

    /// A private IPv4 address (10/8, 172.16/12, 192.168/16) — one a client on the same network can reach.
    static func isPrivateIPv4(_ address: String) -> Bool {
        let parts = address.utf8.split(separator: 46, omittingEmptySubsequences: false)  // "."
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(Lua.isDigit) }),
            let a = Lua.toNumber(Lua.string(parts[0])), let b = Lua.toNumber(Lua.string(parts[1]))
        else { return false }
        return a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168)
    }

    /// The URLs a LAN client can reach the remote API on (`port`): the Mac's private IPv4 addresses on Ethernet and
    /// Wi-Fi (en*) interfaces, the `primary` interface first. `interfaces` maps a name to its addresses; VPN tunnels,
    /// loopback, link-local and IPv6 are skipped. The watch learns the first one from GET /api/state, so a new
    /// network needs no reinstall (protocol.md § Remote access).
    public static func lanURLs(_ interfaces: [String: [String]]?, _ primary: String?, _ port: Int) -> [String] {
        let interfaces = interfaces ?? [:]
        let names = interfaces.keys.filter { name in
            let b = Array(name.utf8)
            return b.count > 2 && b[0] == 101 && b[1] == 110 && b[2...].allSatisfy(Lua.isDigit)  // ^en%d+$
        }.sorted { a, b in
            if a == primary { return true }
            if b == primary { return false }
            return Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8))
        }
        var urls = [String]()
        for name in names {
            for address in interfaces[name] ?? [] where isPrivateIPv4(address) {
                urls.append("http://\(address):\(port)")
            }
        }
        return urls
    }
}

/// Claude plan limits for the knob and the watch.
public struct ClaudeUsage: Codable, Equatable, Sendable {
    public struct Model: Codable, Equatable, Sendable {
        public var name: String
        public var percent: Int
    }

    public struct Row: Codable, Equatable, Sendable {
        /// The row's display_name, else its key, as the API gave it.
        public var name: JSON?
        public var percent: Int
    }

    public var session: Int?
    public var week: Int?
    public var sessionResets: JSON?
    public var weekResets: JSON?
    public var weekSeverity: JSON?
    public var models: [Model] = []
    public var breakdown: [Row] = []
}

/// One `overall` sample of CPU ticks (host_statistics HOST_CPU_LOAD_INFO, or hs.host.cpuUsageTicks()).
public struct CPUTicks: Equatable, Sendable {
    public var active: Double
    public var idle: Double

    public init(active: Double = 0, idle: Double = 0) {
        self.active = active
        self.idle = idle
    }
}

/// What the Mac is playing.
public struct NowPlaying: Codable, Equatable, Sendable {
    public var source: String
    public var title: String
}
