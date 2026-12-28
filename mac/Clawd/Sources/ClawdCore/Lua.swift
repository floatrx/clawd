import Foundation

/// Lua string and number semantics that core.lua relies on. Lua strings are bytes and its pattern classes
/// (`%s %d %x %w`) are ASCII only, so these helpers work on UTF-8 bytes, never on Swift `Character`s
/// (a Swift "\r\n" is one Character and would not split on "\n").
public enum Lua {
    /// Lua `%s` in the C locale: space, \t, \n, \v, \f, \r.
    @inline(__always) static func isSpace(_ b: UInt8) -> Bool { b == 32 || (b >= 9 && b <= 13) }
    /// Lua `%d`.
    @inline(__always) static func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }
    /// Lua `%x`.
    @inline(__always) static func isHex(_ b: UInt8) -> Bool {
        isDigit(b) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
    }
    /// Lua `%w`.
    @inline(__always) static func isAlnum(_ b: UInt8) -> Bool {
        isDigit(b) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
    }

    static func string<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
        String(decoding: bytes, as: UTF8.self)
    }

    /// `s:match("^%s*(.-)%s*$")`.
    static func trim(_ s: String) -> String {
        let bytes = Array(s.utf8)
        guard let first = bytes.firstIndex(where: { !isSpace($0) }),
            let last = bytes.lastIndex(where: { !isSpace($0) })
        else { return "" }
        return string(bytes[first...last])
    }

    /// `s:match("%S") ~= nil`.
    static func hasNonSpace(_ s: String) -> Bool { s.utf8.contains { !isSpace($0) } }

    /// `s:lower()`: ASCII letters only.
    static func lower(_ s: String) -> String {
        string(s.utf8.map { ($0 >= 65 && $0 <= 90) ? $0 + 32 : $0 })
    }

    /// Splits on one byte, keeping empty pieces (`(s .. "\n"):gmatch("(.-)\n")`).
    static func split(_ s: String, on byte: UInt8) -> [String] {
        s.utf8.split(separator: byte, omittingEmptySubsequences: false).map { string($0) }
    }

    /// Lua `utf8.len(s)`: the count of code points.
    static func length(_ s: String) -> Int { s.unicodeScalars.count }

    /// Lua `tonumber(s)` for a string: decimal (with an exponent) or hex integer, surrounding spaces allowed.
    /// Hex floats ("0x1p4") are not read.
    public static func toNumber(_ s: String) -> Double? {
        let bytes = Array(trim(s).utf8)
        guard !bytes.isEmpty else { return nil }
        // Hex integer: an optional sign, then 0x / 0X and at least one hex digit.
        let signed = bytes[0] == 45 || bytes[0] == 43
        let body = signed ? Array(bytes.dropFirst()) : bytes
        if body.count >= 2, body[0] == 48, (body[1] | 32) == 120 {
            let digits = body.dropFirst(2)
            guard !digits.isEmpty, digits.allSatisfy(isHex), let v = UInt64(string(digits), radix: 16) else { return nil }
            return bytes[0] == 45 ? -Double(v) : Double(v)
        }
        // Only what Lua's decimal syntax allows: no "inf", "nan" or "0b…".
        let allowed: Set<UInt8> = Set("0123456789.eE+-".utf8)
        guard bytes.allSatisfy({ allowed.contains($0) }), bytes.contains(where: isDigit),
            let v = Double(string(bytes)), v.isFinite
        else { return nil }
        return v
    }

    /// Lua `math.floor(x + 0.5)` as an Int; nil when it does not fit.
    static func round(_ x: Double) -> Int? { integer((x + 0.5).rounded(.down)) }

    /// The Int a whole Double holds, or nil (a fraction, NaN, out of range).
    static func integer(_ x: Double) -> Int? {
        guard x.isFinite, x == x.rounded(.down), abs(x) < 9.2e18 else { return nil }
        return Int(x)
    }

    /// Lua's `tostring(n)` for a number that came from JSON: "12" for a whole one, else Swift's description.
    static func numberText(_ x: Double) -> String {
        if let whole = integer(x) { return String(whole) }
        return String(x)
    }
}
