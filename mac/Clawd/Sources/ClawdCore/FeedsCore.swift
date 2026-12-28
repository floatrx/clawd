import Foundation

/// bridge/feeds_core.lua in Swift: the pure part of the knob's feed apps — todo.md items, marking and appending,
/// git status, numstat, token counts, chunks, durations. Lua patterns are byte-level, so the parsing works on UTF-8
/// bytes as Lua does.
public enum FeedsCore {
    public static let QUEUE_MAX = 30
    public static let TITLE_MAX = 90
    public static let DETAIL_MAX = 160
    public static let MARK = "→ віддано агенту"

    /// Cuts text to `limit` code points on one line (feeds_core `fc.clip` = core `clip`).
    public static func clip(_ text: String?, _ limit: Int) -> String { Core.clip(text, limit) }

    // MARK: Lua text helpers the feed apps use

    /// Lua's `tostring(n)` for a JSON number ("12", not "12.0").
    public static func numberText(_ x: Double) -> String { Lua.numberText(x) }
    /// `s:lower()` (ASCII only, as Lua).
    public static func lower(_ s: String) -> String { Lua.lower(s) }
    /// `s:match("^%s*(.-)%s*$")`.
    public static func trim(_ s: String) -> String { Lua.trim(s) }
    /// `s:match("%S") ~= nil`.
    public static func hasNonSpace(_ s: String) -> Bool { Lua.hasNonSpace(s) }
    /// A JSON scalar as Lua's `..` would print it: a string as is, a number without ".0"; nil otherwise.
    public static func text(_ value: JSON?) -> String? {
        switch value {
        case .string(let s): return s
        case .number(let n): return Lua.numberText(n)
        default: return nil
        }
    }
    /// The last path component (`s:match("[^/]+$")`), nil when the text ends with "/" or is empty.
    public static func lastComponent(_ s: String?) -> String? {
        guard let s, let last = s.split(separator: "/", omittingEmptySubsequences: false).last, !last.isEmpty else { return nil }
        return String(last)
    }
    /// `s:match("^(.*)/[^/]+$")`: everything before the last "/", when a non-empty name follows it.
    public static func parentPath(_ s: String) -> String? {
        guard let slash = s.lastIndex(of: "/"), s.index(after: slash) < s.endIndex else { return nil }
        return String(s[..<slash])
    }
    /// `s:match("([^/]+)/[^/]+$")`: the name of the parent folder.
    public static func parentName(_ s: String) -> String? { parentPath(s).flatMap(lastComponent) }
    /// The first run of digits as a number (`tonumber(s:match("%d+"))`).
    public static func firstNumber(_ s: String?) -> Double? {
        let b = Array((s ?? "").utf8)
        guard let start = b.firstIndex(where: Lua.isDigit) else { return nil }
        var end = start
        while end < b.count, Lua.isDigit(b[end]) { end += 1 }
        return Double(str(b[start..<end]))
    }
    /// `s:gsub("\27%[[%d;]*%a", "")`: ANSI colour / cursor codes off.
    public static func stripANSI(_ s: String) -> String {
        let b = Array(s.utf8)
        guard b.contains(27) else { return s }
        var out = [UInt8](), i = 0
        while i < b.count {
            if b[i] == 27, i + 1 < b.count, b[i + 1] == 91 {
                var j = i + 2
                while j < b.count, Lua.isDigit(b[j]) || b[j] == 59 { j += 1 }
                if j < b.count, (b[j] >= 65 && b[j] <= 90) || (b[j] >= 97 && b[j] <= 122) {
                    i = j + 1
                    continue
                }
            }
            out.append(b[i])
            i += 1
        }
        return str(out)
    }
    /// Lua `a < b` for strings: byte order.
    public static func less(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }
    /// `s:sub(1, n)` in bytes.
    public static func prefixBytes(_ s: String, _ n: Int) -> String { str(s.utf8.prefix(n)) }

    // MARK: feed keys

    /// Lua `list[n]` for a number from a command: the 1-based index when `n` is a whole number in 1…count, else nil
    /// (a fraction, out of range, NaN or a huge value — never a trap).
    public static func luaIndex(_ n: Double?, _ count: Int) -> Int? {
        guard let n, let i = Lua.integer(n), i >= 1, i <= count else { return nil }
        return i
    }


    /// `key:match("^(.-)|(%d+)$")`: the part before the first "|" that only digits follow, and those digits.
    public static func splitKey(_ key: String) -> (String, String)? {
        var search = key.startIndex
        while let bar = key[search...].firstIndex(of: "|") {
            let digits = key[key.index(after: bar)...]
            if !digits.isEmpty, digits.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) { return (String(key[..<bar]), String(digits)) }
            search = key.index(after: bar)
        }
        return nil
    }

    /// A shot's label: "HH:MM · App" from "<date>_HHMMSS-App.png", else the file name (feeds.lua's three matches).
    public static func shotLabel(_ name: String) -> String {
        let b = Array(name.utf8)
        func digitsAfterUnderscore(_ count: Int) -> Int? {
            var i = 0
            while i < b.count {
                if b[i] == 95, i + count < b.count,
                   b[(i + 1)...(i + count)].allSatisfy({ $0 >= 48 && $0 <= 57 }) { return i }
                i += 1
            }
            return nil
        }
        guard digitsAfterUnderscore(6) != nil, let at = digitsAfterUnderscore(4) else { return name }
        let hh = String(decoding: b[(at + 1)...(at + 2)], as: UTF8.self), mm = String(decoding: b[(at + 3)...(at + 4)], as: UTF8.self)
        var app = ""
        if name.hasSuffix(".png") {
            let stem = String(name.dropLast(4))
            if let dash = stem.lastIndex(of: "-") {
                let tail = stem[stem.index(after: dash)...]
                if !tail.isEmpty { app = String(tail) }
            }
        }
        return hh + ":" + mm + " · " + app
    }

    // MARK: byte helpers

    static func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }
    static func str(_ b: some Collection<UInt8>) -> String { Lua.string(b) }

    /// The first index of `needle` in `hay` at or after `from`, or nil.
    static func find(_ hay: [UInt8], _ needle: [UInt8], from: Int = 0) -> Int? {
        guard !needle.isEmpty, hay.count >= needle.count, from <= hay.count - needle.count else { return nil }
        var i = from
        while i <= hay.count - needle.count {
            if hay[i] == needle[0] && Array(hay[i..<(i + needle.count)]) == needle { return i }
            i += 1
        }
        return nil
    }

    /// `s:gsub("%s*" .. MARK .. <rest>, "")` where the match runs to the end of the string: the text before the
    /// first MARK, its trailing whitespace cut. Unchanged when there is no MARK.
    static func cutAtMark(_ s: [UInt8]) -> [UInt8] {
        guard let at = find(s, bytes(MARK)) else { return s }
        var end = at
        while end > 0 && Lua.isSpace(s[end - 1]) { end -= 1 }
        return Array(s[..<end])
    }

    /// Markdown inline noise off: `**bold**`, `` `code` ``, `[links](…)` (feeds_core `plain`).
    static func plain(_ s: String) -> String {
        var b = bytes(s)
        // gsub("%*%*(.-)%*%*", "%1")
        b = replacePairs(b, open: [42, 42], close: [42, 42])
        // gsub("`([^`]*)`", "%1")
        b = replacePairs(b, open: [96], close: [96])
        // gsub("%[([^%]]*)%]%([^)]*%)", "%1")
        var out = [UInt8]()
        var i = 0
        while i < b.count {
            if b[i] == 91, let close = b[(i + 1)...].firstIndex(of: 93), close + 1 < b.count, b[close + 1] == 40,
               let paren = b[(close + 2)...].firstIndex(of: 41)
            {
                out.append(contentsOf: b[(i + 1)..<close])
                i = paren + 1
            } else {
                out.append(b[i])
                i += 1
            }
        }
        return Lua.trim(str(out))
    }

    /// A gsub of `open(.-)close` → the inside (lazy, left to right). For the backtick form the inside has no backtick,
    /// which the lazy match to the first closing backtick gives too.
    static func replacePairs(_ b: [UInt8], open: [UInt8], close: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        var i = 0
        while i < b.count {
            if i + open.count <= b.count, Array(b[i..<(i + open.count)]) == open,
               let end = find(b, close, from: i + open.count)
            {
                out.append(contentsOf: b[(i + open.count)..<end])
                i = end + close.count
            } else {
                out.append(b[i])
                i += 1
            }
        }
        return out
    }

    // MARK: todo.md

    public struct TodoItem: Equatable, Sendable {
        public var line: Int
        public var title: String
        public var detail: String
        public var given: String?
    }

    /// `rest:match(MARK .. " (%d%d?:%d%d)")`: the time after the first MARK that has one.
    static func givenStamp(_ rest: [UInt8]) -> String? {
        let mark = bytes(MARK + " ")
        var from = 0
        func digit(_ i: Int) -> Bool { i < rest.count && Lua.isDigit(rest[i]) }
        while let at = find(rest, mark, from: from) {
            let s = at + mark.count
            // %d%d?:%d%d — two digits first; Lua backtracks to one when the colon does not follow.
            for take in [2, 1] {
                let j = s + take
                if digit(s), take == 1 || digit(s + 1), j < rest.count, rest[j] == 58, digit(j + 1), digit(j + 2) {
                    return str(rest[s...(j + 2)])
                }
            }
            from = at + 1
        }
        return nil
    }

    /// Top-level open items of a todo.md: `- [ ] **Title** — goal` at column 0, in file order, at most `max`.
    public static func todoItems(_ text: String?, _ max: Int = QUEUE_MAX) -> [TodoItem] {
        var items = [TodoItem]()
        var n = 0
        for line in Lua.split(text ?? "", on: 10) {
            n += 1
            let b = bytes(line)
            // ^[-*] %[ %] (.+)$
            guard b.count > 6, b[0] == 45 || b[0] == 42, b[1] == 32, b[2] == 91, b[3] == 32, b[4] == 93, b[5] == 32,
                  items.count < max else { continue }
            var rest = Array(b[6...])
            let given = givenStamp(rest)
            rest = cutAtMark(rest)
            var title: [UInt8], after: [UInt8]
            // ^%*%*(.-)%*%*%s*(.*)$
            if rest.count >= 4, rest[0] == 42, rest[1] == 42, let close = find(rest, [42, 42], from: 2) {
                title = Array(rest[2..<close])
                var i = close + 2
                while i < rest.count, Lua.isSpace(rest[i]) { i += 1 }
                after = Array(rest[i...])
            } else {
                title = rest
                after = []
            }
            // gsub("^[—–%-:]+%s*", ""): a byte class (E2 80 94 93 '-' ':'), as Lua reads it.
            let dash: Set<UInt8> = [0xE2, 0x80, 0x94, 0x93, 45, 58]
            var i = 0
            while i < after.count, dash.contains(after[i]) { i += 1 }
            if i > 0 { while i < after.count, Lua.isSpace(after[i]) { i += 1 } }
            after = Array(after[i...])
            items.append(TodoItem(line: n, title: clip(plain(str(title)), TITLE_MAX), detail: clip(plain(str(after)), DETAIL_MAX),
                                  given: given))
        }
        return items
    }

    /// The text's lines without the file's own trailing newline (feeds_core `lines`).
    static func lines(_ text: String?) -> [String] {
        var out = Lua.split(text ?? "", on: 10)
        if out.last == "" { out.removeLast() }
        return out
    }

    /// Marks the item `title` (expected at `lineNo`; searched for when the file moved) as given to an agent at `stamp`.
    /// The new text, or nil and why.
    public static func markGiven(_ text: String?, _ lineNo: Int?, _ title: String, _ stamp: String) -> (text: String?, problem: String?) {
        var all = lines(text)
        func matches(_ i: Int) -> Bool {
            guard i >= 1, i <= all.count else { return false }
            return todoItems(all[i - 1], 1).first?.title == title
        }
        var at: Int? = lineNo.flatMap { matches($0) ? $0 : nil }
        if at == nil { at = (1...max(all.count, 1)).first(where: matches) }
        guard let at, at <= all.count else { return (nil, "item not found") }
        // gsub("%s*" .. MARK .. ".*$", ""): the old mark goes.
        all[at - 1] = str(cutAtMark(bytes(all[at - 1]))) + " " + MARK + " " + stamp
        return (all.joined(separator: "\n") + "\n", nil)
    }

    /// Appends `- [ ] **item**` at the end of a todo.md.
    public static func appendItem(_ text: String?, _ item: String?) -> (text: String?, problem: String?) {
        let clean = clip(item ?? "", 200).replacingOccurrences(of: "*", with: "")
        if clean.isEmpty { return (nil, "empty item") }
        var text = text ?? ""
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        return (text + "- [ ] **" + clean + "**\n", nil)
    }

    // MARK: git

    public struct GitStatus: Equatable, Sendable {
        public var branch = ""
        public var upstream: String?
        public var ahead = 0
        public var behind = 0
        public var dirty = 0
    }

    /// `git status --porcelain=v2 --branch` → branch, upstream, ahead, behind, dirty.
    public static func gitStatusOf(_ out: String?) -> GitStatus {
        var s = GitStatus()
        for line in Lua.split(out ?? "", on: 10) {
            if line.hasPrefix("# branch.head "), line.utf8.count > 14 { s.branch = String(line.dropFirst(14)) }
            if line.hasPrefix("# branch.upstream "), line.utf8.count > 18 { s.upstream = String(line.dropFirst(18)) }
            if line.hasPrefix("# branch.ab +") {
                // ^# branch%.ab %+(%d+) %-(%d+)$
                let parts = line.dropFirst(13).split(separator: " ", omittingEmptySubsequences: false)
                if parts.count == 2, parts[1].hasPrefix("-"), let a = Int(parts[0]), let b = Int(parts[1].dropFirst()),
                   parts[0].utf8.allSatisfy(Lua.isDigit), parts[1].dropFirst().utf8.allSatisfy(Lua.isDigit)
                {
                    s.ahead = a
                    s.behind = b
                }
            }
            let b = Array(line.utf8)
            if b.count >= 2, [49, 50, 117, 63].contains(b[0]), b[1] == 32 { s.dirty += 1 }
        }
        return s
    }

    public struct FileChange: Equatable, Sendable {
        public var path: String
        public var add: Int
        public var del: Int
        public var binary = false
        public var new = false
    }

    /// `git diff --numstat HEAD` (+ untracked paths) → files, biggest first (Lua's own sort, ties as Lua leaves them).
    public static func numstatOf(_ out: String?, _ untracked: String?) -> [FileChange] {
        var files = [FileChange]()
        for line in Lua.split(out ?? "", on: 10) {
            // ^(%S+)\t(%S+)\t(.+)$
            let b = Array(line.utf8)
            var i = 0
            while i < b.count, !Lua.isSpace(b[i]) { i += 1 }
            guard i > 0, i < b.count, b[i] == 9 else { continue }
            let a = str(b[..<i])
            var j = i + 1
            while j < b.count, !Lua.isSpace(b[j]) { j += 1 }
            guard j > i + 1, j < b.count, b[j] == 9, j + 1 < b.count else { continue }
            let d = str(b[(i + 1)..<j])
            files.append(FileChange(path: str(b[(j + 1)...]), add: Lua.toNumber(a).flatMap(Lua.integer) ?? 0,
                                    del: Lua.toNumber(d).flatMap(Lua.integer) ?? 0, binary: a == "-"))
        }
        for line in Lua.split(untracked ?? "", on: 10) where !line.isEmpty {
            files.append(FileChange(path: line, add: 0, del: 0, new: true))
        }
        Lua.sort(&files) { $0.add + $0.del > $1.add + $1.del }
        return files
    }

    // MARK: numbers and text

    /// "357k" / "1M" / "1.5M" / "980".
    public static func tokens(_ n: JSON?) -> String {
        let n = n.luaNumber ?? 0
        if n >= 1_000_000 {
            let m = n / 1_000_000
            return m == m.rounded(.down) ? String(format: "%.0fM", m) : String(format: "%.1fM", m)
        }
        if n >= 1000 { return String(format: "%.0fk", (n / 1000 + 0.5).rounded(.down)) }
        return String(format: "%.0f", n.rounded(.down))
    }

    /// The parent of a `--git-common-dir` (…/repo/.git → …/repo).
    public static func repoRootOf(_ commonDir: String?) -> String? {
        let dir = Lua.trim(commonDir ?? "")
        if dir.isEmpty { return nil }
        if dir.hasSuffix("/.git/") { return String(dir.dropLast(6)) }
        if dir.hasSuffix("/.git") { return String(dir.dropLast(5)) }
        return dir
    }

    /// The worktree path in a bridge worktree id (`<uuid>::<path>`).
    public static func pathOf(_ worktreeId: String?) -> String? {
        guard let id = worktreeId, let range = id.range(of: "::/") else { return nil }
        let path = String(id[id.index(range.lowerBound, offsetBy: 2)...])
        return path.utf8.count >= 2 ? path : nil
    }

    /// Splits a long answer into chunks of about `size` code points at sentence or word ends.
    public static func chunks(_ text: String?, _ size: Int) -> [String] {
        var out = [String](), current = ""
        let words = Lua.trim(Core.clip(text ?? "", Int.max)).split(separator: " ").map(String.init)
        for word in words {
            let next = current.isEmpty ? word : current + " " + word
            if Lua.length(next) > size && !current.isEmpty {
                out.append(current)
                current = word
            } else {
                current = next
            }
            if let last = current.utf8.last, last == 46 || last == 33 || last == 63, Double(Lua.length(current)) > Double(size) * 0.6 {
                out.append(current)
                current = ""
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// The minutes between two epoch ms values, at least 0.
    public static func minutes(_ fromMs: Double?, _ toMs: Double?) -> Int {
        let m = (((toMs ?? 0) - (fromMs ?? 0)) / 60000).rounded(.down)
        guard m.isFinite, m > 0 else { return 0 }
        return m < 1e12 ? Int(m) : 1_000_000_000_000
    }

    /// "47 хв" / "2 год 05" / "4 дн" (Ukrainian) or "47 m" / "2 h 05" / "4 d".
    public static func duration(_ minutes: Int, _ ua: Bool) -> String {
        if minutes >= 2880 { return "\(Int((Double(minutes) / 1440).rounded(.down)))" + (ua ? " дн" : " d") }
        if minutes < 60 { return "\(minutes)" + (ua ? " хв" : " m") }
        let h = Int((Double(minutes) / 60).rounded(.down)), m = minutes - h * 60
        return String(format: ua ? "%d год %02d" : "%d h %02d", h, m)
    }

    /// An ISO-8601 UTC time ("2026-11-16T22:10:00Z" / "+00:00") → epoch ms; 0 when it does not parse. The fields are
    /// read as UTC (Lua gets there through os.time and the local offset).
    public static func isoMs(_ iso: String?) -> Double {
        let b = Array((iso ?? "").utf8)
        var fields = [Int](), i = 0
        let seps: [UInt8] = [45, 45, 84, 58, 58]  // - - T : :
        for k in 0..<6 {
            var digits = [UInt8]()
            while i < b.count, Lua.isDigit(b[i]) { digits.append(b[i]); i += 1 }
            guard !digits.isEmpty, let v = Int(str(digits)) else { return 0 }
            fields.append(v)
            if k < 5 {
                guard i < b.count, b[i] == seps[k] else { return 0 }
                i += 1
            }
        }
        guard fields.allSatisfy({ $0 < 100_000 }) else { return 0 }
        var t = tm()
        t.tm_year = Int32(fields[0] - 1900)
        t.tm_mon = Int32(fields[1] - 1)
        t.tm_mday = Int32(fields[2])
        t.tm_hour = Int32(fields[3])
        t.tm_min = Int32(fields[4])
        t.tm_sec = Int32(fields[5])
        return Double(timegm(&t)) * 1000
    }
}

extension Lua {
    /// Lua 5.4's `table.sort` (ltablib.c `auxsort`): a quicksort, not stable. The feeds sort with comparators that
    /// tie (equal minutes, equal badges), and Lua's order for those ties is what the knob saw — so the same algorithm
    /// runs here. Below 100 elements Lua picks the middle pivot and never randomises, so the order is deterministic.
    public static func sort<T>(_ a: inout [T], _ lt: (T, T) -> Bool) {
        guard a.count > 1 else { return }
        // 1-based indices, as in ltablib.c.
        func get(_ i: Int) -> T { a[i - 1] }
        func set(_ i: Int, _ v: T) { a[i - 1] = v }
        func swap(_ i: Int, _ j: Int) { a.swapAt(i - 1, j - 1) }

        func partition(_ lo: Int, _ up: Int, _ pivot: T) -> Int {
            var i = lo, j = up - 1
            while true {
                i += 1
                while lt(get(i), pivot) {
                    if i == up - 1 { break }  // an invalid order function: Lua errors; stop instead
                    i += 1
                }
                j -= 1
                while lt(pivot, get(j)) {
                    if j < i { break }
                    j -= 1
                }
                if j < i {
                    // a[up - 1] = a[i]; a[i] = P
                    set(up - 1, get(i))
                    set(i, pivot)
                    return i
                }
                swap(i, j)
            }
        }

        func auxsort(_ loIn: Int, _ upIn: Int) {
            var lo = loIn, up = upIn
            while lo < up {
                if lt(get(up), get(lo)) { swap(lo, up) }
                if up - lo == 1 { break }
                var p = (lo + up) / 2
                if lt(get(p), get(lo)) {
                    swap(p, lo)
                } else if lt(get(up), get(p)) {
                    swap(p, up)
                }
                if up - lo == 2 { break }
                let pivot = get(p)
                swap(p, up - 1)  // a[p] = a[up - 1]; a[up - 1] = P
                p = partition(lo, up, pivot)
                if p - lo < up - p {
                    auxsort(lo, p - 1)
                    lo = p + 1
                } else {
                    auxsort(p + 1, up)
                    up = p - 1
                }
            }
        }
        auxsort(1, a.count)
    }
}
