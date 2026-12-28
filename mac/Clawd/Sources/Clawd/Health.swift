import Foundation

/// A service's health as the hub shows it: a level for the dot and a one-line summary.
struct Health: Equatable {
    enum Level: Int, Comparable {
        case unknown, ok, paused, warning, failed
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    var level: Level
    var summary: String
    /// Extra facts for the dashboard (label → value), in display order.
    var facts: [(String, String)] = []

    static let unknown = Health(level: .unknown, summary: "перевіряю…")

    static func == (a: Health, b: Health) -> Bool {
        a.level == b.level && a.summary == b.summary && a.facts.map { "\($0.0)=\($0.1)" } == b.facts.map { "\($0.0)=\($0.1)" }
    }
}

/// The knob's state written by the relay (`knob/knob-bridge-relay.py`, KnobStatus): ~/.config/orca-deck/knob-status.json.
struct KnobStatus: Decodable, Equatable {
    struct Battery: Decodable, Equatable { let mv: Int; let usb: Bool; let percent: Int? }
    struct Ble: Decodable, Equatable { let rssi: Int?; let drops: Int?; let lastDrop: String? }
    struct Firmware: Decodable, Equatable { let sha: String; let slot: String }
    struct Boot: Decodable, Equatable { let n: Int; let reason: String; let at: TimeInterval }
    struct Crash: Decodable, Equatable { let note: String; let symbols: [String]; let at: TimeInterval }

    let link: String?
    let lastLineAt: TimeInterval?
    let battery: Battery?
    let uptime: Int?
    let ble: Ble?
    let fw: Firmware?
    let boot: Boot?
    let crash: Crash?

    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/orca-deck/knob-status.json")

    static func load() -> KnobStatus? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(KnobStatus.self, from: data)
    }

    /// Seconds since the knob's last line reached the relay.
    var silence: TimeInterval? { lastLineAt.map { Date().timeIntervalSince1970 - $0 } }

    /// The knob sends a battery line every minute: two missed minutes = it is not on this link.
    var isLinked: Bool { (silence ?? .infinity) < 150 }
}

enum Format {
    static func ago(_ seconds: TimeInterval) -> String {
        let s = Int(max(0, seconds))
        if s < 60 { return "\(s) с тому" }
        if s < 3600 { return "\(s / 60) хв тому" }
        if s < 86400 { return "\(s / 3600) год тому" }
        return "\(s / 86400) дн тому"
    }

    static func duration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) с" }
        if seconds < 3600 { return "\(seconds / 60) хв" }
        return "\(seconds / 3600) год \(seconds % 3600 / 60) хв"
    }

    static func date(_ epoch: TimeInterval) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM HH:mm"
        formatter.locale = Locale(identifier: "uk_UA")
        return formatter.string(from: Date(timeIntervalSince1970: epoch))
    }
}
