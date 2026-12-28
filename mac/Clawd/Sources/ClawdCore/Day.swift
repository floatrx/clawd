import Foundation

/// The knob's Agent Day Timeline: per worktree, today's minutes of working and needs-you as spans
/// [from, to, "w" | "a"] (minutes of the local day). `done` and idle are not kept: a done lingers for hours until the
/// next prompt and would paint the whole day. Plus two unions over all worktrees: `waiting` (any agent needs you —
/// the minutes the user held the work up) and `working`.
extension Core {
    /// A span grows while its state holds and the gap is at most 2 min (polls skip; the Mac sleeps).
    static func grow(_ spans: inout [Span], _ minute: Int, _ kind: String) {
        if let last = spans.last, last.kind == kind, minute - last.to <= 2, minute >= last.to {
            spans[spans.count - 1].to = minute
        } else {
            spans.append(Span(minute, minute, kind))
        }
    }

    /// Adds this minute's state of `worktrees` to `day`.
    public static func dayUpdate(_ day: inout Day, _ worktrees: [Worktree]?, _ minute: Int) {
        var anyWaiting = false
        var anyWorking = false
        for worktree in worktrees ?? [] {
            var lead = "idle"
            for agent in worktree.agents {
                if agent.bucket == "attention" {
                    lead = "attention"
                } else if agent.bucket == "working" && lead != "attention" {
                    lead = "working"
                }
            }
            guard lead != "idle" else { continue }
            // Lua indexes rows by worktree.id; a worktree without one is keyed "" here.
            let key = worktree.id ?? ""
            var row = day.rows[key] ?? DayRow(
                // Lua `repo ~= "" and repo or name`: a missing or empty repo falls back to the name.
                name: (worktree.repo ?? "") != "" ? worktree.repo : worktree.name,
                branch: worktree.name,
                spans: []
            )
            grow(&row.spans, minute, lead == "attention" ? "a" : "w")
            day.rows[key] = row
            anyWaiting = anyWaiting || lead == "attention"
            anyWorking = anyWorking || lead == "working"
        }
        if anyWaiting { grow(&day.waiting, minute, "a") }
        if anyWorking { grow(&day.working, minute, "w") }
    }

    /// Minutes covered by a list of spans (each span counts its end minute).
    public static func spanMinutes(_ spans: [Span]?) -> Int {
        (spans ?? []).reduce(0) { $0 + $1.to - $1.from + 1 }
    }

    /// The day for GET /api/day: the busiest `limit` rows first, and the two totals. Lua's order for rows with equal
    /// minutes is undefined (pairs + an unstable sort); here ties go by row name, then branch.
    public static func dayView(_ day: Day, _ minute: Int, _ limit: Int) -> DayView {
        let rows = day.rows.values.sorted { a, b in
            let ma = spanMinutes(a.spans), mb = spanMinutes(b.spans)
            if ma != mb { return ma > mb }
            if a.name != b.name { return (a.name ?? "") < (b.name ?? "") }
            return (a.branch ?? "") < (b.branch ?? "")
        }
        return DayView(date: day.date, now: minute, waited: spanMinutes(day.waiting), worked: spanMinutes(day.working),
                       rows: Array(rows.prefix(max(limit, 0))))
    }
}

/// One span of a day: minutes `from`…`to` in state `kind` ("w" working, "a" needs you). In JSON a 3-element
/// array [from, to, kind], as Lua stores it.
public struct Span: Codable, Equatable, Sendable {
    public var from: Int
    public var to: Int
    public var kind: String

    public init(_ from: Int, _ to: Int, _ kind: String) {
        self.from = from
        self.to = to
        self.kind = kind
    }

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        guard let from = Lua.integer(try c.decode(Double.self)), let to = Lua.integer(try c.decode(Double.self)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "a span's minute is not whole"))
        }
        self.from = from
        self.to = to
        kind = try c.decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(from)
        try c.encode(to)
        try c.encode(kind)
    }
}

/// One worktree's row of the day.
public struct DayRow: Codable, Equatable, Sendable {
    public var name: String?
    public var branch: String?
    public var spans: [Span]

    public init(name: String?, branch: String?, spans: [Span]) {
        self.name = name
        self.branch = branch
        self.spans = spans
    }
}

/// A day as the bridge keeps it and saves it to <date>.json: `date`, `rows` (worktree id → row), `waiting`, `working`.
public struct Day: Codable, Equatable, Sendable {
    public var date: String?
    public var rows: [String: DayRow]
    public var waiting: [Span]
    public var working: [Span]

    public init(date: String? = nil, rows: [String: DayRow] = [:], waiting: [Span] = [], working: [Span] = []) {
        self.date = date
        self.rows = rows
        self.waiting = waiting
        self.working = working
    }

    enum CodingKeys: String, CodingKey { case date, rows, waiting, working }

    /// Reads a saved day leniently: a missing list is empty, and an empty table that Lua's JSON wrote as `[]` is
    /// accepted where an object is expected.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try? c.decodeIfPresent(String.self, forKey: .date)
        rows = (try? c.decodeIfPresent([String: DayRow].self, forKey: .rows)) ?? [:]
        waiting = (try? c.decodeIfPresent([Span].self, forKey: .waiting)) ?? []
        working = (try? c.decodeIfPresent([Span].self, forKey: .working)) ?? []
    }
}

/// GET /api/day.
public struct DayView: Codable, Equatable, Sendable {
    public var date: String?
    public var now: Int
    public var waited: Int
    public var worked: Int
    public var rows: [DayRow]
}
