import Foundation
import Testing

@testable import ClawdCore

// FeedsCore beyond the feeds_core.lua cases in CoreTests: Lua's sort, the key parsers the feed commands use, and the
// byte-level pattern ports.

@Test("Lua.sort: ties come out in Lua 5.4's order, not a stable sort's") func luaSortTies() {
    var a = [("a", 1), ("b", 5), ("c", 5)]
    Lua.sort(&a) { $0.1 > $1.1 }
    #expect(a.map(\.0) == ["c", "b", "a"])  // ltablib.c: a[up] < a[lo] swaps first; three elements stop there
    var b = [("a", 5), ("b", 5), ("c", 1), ("d", 1)]
    Lua.sort(&b) { $0.1 > $1.1 }
    #expect(b.map(\.0) == ["a", "b", "c", "d"])
}

@Test("Lua.sort: always a sorted permutation") func luaSortSorts() {
    var rng = SystemRandomNumberGenerator()
    for n in 0..<60 {
        let values = (0..<n).map { _ in Int.random(in: 0..<8, using: &rng) }
        var sorted = values
        Lua.sort(&sorted) { $0 < $1 }
        #expect(sorted == values.sorted())
    }
}

@Test("splitKey: file and line of a Queue key; nil without digits") func splitKeyParses() {
    #expect(FeedsCore.splitKey("todo.md|12")! == ("todo.md", "12"))
    #expect(FeedsCore.splitKey("a|b|3")! == ("a|b", "3"))  // the first "|" that only digits follow
    #expect(FeedsCore.splitKey("todo.md|x") == nil)
    #expect(FeedsCore.splitKey("todo.md") == nil)
}

@Test("shotLabel: HH:MM · app from a shot name, else the name") func shotLabelParses() {
    #expect(FeedsCore.shotLabel("2026-12-28_143005-Orca.png") == "14:30 · Orca")
    #expect(FeedsCore.shotLabel("2026-12-28_143005-Google-Chrome.png") == "14:30 · Chrome")
    #expect(FeedsCore.shotLabel("random.png") == "random.png")
}

@Test("todoItems: the detail's leading dash is a byte class, as in Lua") func todoDash() {
    let items = FeedsCore.todoItems("- [ ] **T** --: goal\n- [ ] **U** – x\n- [ ] **V** - : y\n")
    #expect(items.map(\.detail) == ["goal", "x", ": y"])
}

@Test("stripANSI, firstNumber, parentName, isoMs, tokens below 1000") func feedsHelpers() {
    #expect(FeedsCore.stripANSI("\u{1B}[31merror\u{1B}[0m here") == "error here")
    #expect(FeedsCore.firstNumber("42.5%") == 42); #expect(FeedsCore.firstNumber("…") == nil)
    #expect(FeedsCore.parentName("/Users/x/Projects/repo") == "Projects"); #expect(FeedsCore.parentName("repo") == nil)
    #expect(FeedsCore.parentPath("src/a/b.swift") == "src/a"); #expect(FeedsCore.parentPath("b.swift") == nil)
    #expect(FeedsCore.isoMs("2026-11-16T22:10:00Z") == 1_794_867_000_000); #expect(FeedsCore.isoMs("nope") == 0)
    #expect(FeedsCore.tokens(980) == "980"); #expect(FeedsCore.tokens(nil) == "0")
    #expect(FeedsCore.duration(4 * 1440, true) == "4 дн")
    #expect(FeedsCore.minutes(0, 59_999) == 0); #expect(FeedsCore.minutes(120_000, 0) == 0)
}

@Test("luaIndex: whole numbers in range only; fractions, huge values and NaN give nil") func luaIndexBounds() {
    #expect(FeedsCore.luaIndex(1, 3) == 1); #expect(FeedsCore.luaIndex(3, 3) == 3)
    #expect(FeedsCore.luaIndex(0, 3) == nil); #expect(FeedsCore.luaIndex(4, 3) == nil); #expect(FeedsCore.luaIndex(1.5, 3) == nil)
    #expect(FeedsCore.luaIndex(1e30, 3) == nil); #expect(FeedsCore.luaIndex(-1e30, 3) == nil); #expect(FeedsCore.luaIndex(.nan, 3) == nil)
    #expect(FeedsCore.luaIndex(nil, 3) == nil)
    #expect(FeedsCore.minutes(0, 1e300) > 0); #expect(FeedsCore.tokens(1e300).hasSuffix("M"))
    #expect(FeedsCore.isoMs("99999999999-01-01T00:00:00Z") == 0)
}
