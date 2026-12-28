import AppKit
import ClawdCore
import Foundation

/// Step 8.7 (.work/plans/clawd-hub-bridge.md): meetings, the knob's Wi-Fi list, enrolment, and the meeting / wifi_add
/// commands. The Calendar and Wi-Fi helpers stay app bundles of their own, launched with `open -g -W` as Lua did, so the
/// Calendar and Location grants stay theirs.
actor LocalRoutes {
    static let shared = LocalRoutes()

    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let config = home.appendingPathComponent(".config/orca-deck")
    static let calendarApp = config.appendingPathComponent("bin/Clawd Calendar.app")
    static let wifiApp = config.appendingPathComponent("bin/Clawd Wi-Fi.app")
    private static let meetingsFile = config.appendingPathComponent("meetings.json")
    private static let wifiFile = config.appendingPathComponent("wifi.json")
    private static let wifiPickFile = config.appendingPathComponent("wifi-current.json")
    private static let devicesFile = config.appendingPathComponent("devices.json")
    static let meetingsSeconds = 120.0

    // MARK: meetings

    private var meetings: [JSON]?
    private var meetingsError: String?
    private var meetingsAt: Date = .distantPast
    private var meetingsBusy = false

    /// GET /api/meetings: the cached events (refreshed in the background at most every 2 min, as Lua does). Titles go
    /// to the knob only; the trail gets a count, never a title.
    func meetingsStatus() -> JSON {
        if Date().timeIntervalSince(meetingsAt) >= Self.meetingsSeconds {
            meetingsAt = Date()
            refreshMeetings()
        }
        let list: [JSON] = (meetings ?? []).map { event in
            var out: [String: JSON] = ["link": .bool(event["url"]?.string != nil)]
            for key in ["id", "title", "start", "end", "calendar"] { if let value = event[key], value != .null { out[key] = value } }
            return .object(out)
        }
        var out: [String: JSON] = ["v": .number(Double(Core.PROTOCOL)), "at": .number(SwiftRoutes.nowMs()),
                                   "meetings": .array(list), "loaded": .bool(meetings != nil)]
        if let meetingsError { out["error"] = .string(meetingsError) }
        return .object(out)
    }

    private func refreshMeetings() {
        guard !meetingsBusy else { return }
        guard FileManager.default.fileExists(atPath: Self.calendarApp.path) else {
            meetingsError = "run bridge/calendar/build.sh"
            return
        }
        meetingsBusy = true
        Task {
            _ = await Proc.run("/usr/bin/open", ["-g", "-W", Self.calendarApp.path, "--args", "--out", Self.meetingsFile.path], timeout: 60)
            self.finishMeetings()
        }
    }

    private func finishMeetings() {
        meetingsBusy = false
        let doc = (try? Data(contentsOf: Self.meetingsFile)).flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
        if let doc, doc.isTable {
            if doc["ok"].isTrue {
                meetings = doc["events"]?.luaItems ?? []
                meetingsError = nil
            } else {
                meetingsError = doc["error"]?.string == "no access" ? "no calendar access" : (doc["error"]?.string ?? "nil")
            }
        } else {
            meetingsError = "calendar: no answer"
        }
        SwiftRoutes.trail("meetings: \(meetingsError ?? "\(meetings?.count ?? 0) ahead") [swift]")
    }

    /// cmd "meeting" {id, action: join | show}: joins a meeting the list itself holds (its https link) or shows it in
    /// Calendar — only events from the cache, so a knob cannot make the Mac open an arbitrary URL.
    func meetingCommand(_ message: JSON) async -> String? {
        guard let id = message["id"]?.string else { return "meeting needs an id" }
        guard let event = (meetings ?? []).first(where: { $0["id"]?.string == id }) else { return "unknown meeting" }
        let link: URL?
        if message["action"]?.string != "show", let url = event["url"]?.string, url.hasPrefix("https://") {
            link = URL(string: url)
        } else {
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            let encoded = id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
            link = URL(string: "ical://ekevent/\(encoded)?method=show&options=more")
        }
        guard let link else { return "bad meeting link" }
        _ = await MainActor.run { NSWorkspace.shared.open(link) }
        return nil
    }

    // MARK: Wi-Fi (localhost only: it carries passwords)

    /// GET /api/wifi on 7352: the knob's networks (with passwords — the relay takes them to the knob over BLE / USB),
    /// the LAN URLs and the tunnel base for remote mode.
    func wifiStatus() async -> JSON {
        let doc = (try? Data(contentsOf: Self.wifiFile)).flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
        let networks = (try? JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(Core.wifiOf(doc)))) ?? .array([])
        var out: [String: JSON] = ["v": .number(Double(Core.PROTOCOL)), "networks": networks,
                                   "lan": .array(await BridgeState.shared.lanList().map { .string($0) })]
        if let remote = Self.tunnelURL() { out["remote"] = .string(remote) }
        return .object(out)
    }

    /// The tunnel's base URL, read from cloudflared's config — never compiled into the knob, never in the repo.
    static func tunnelURL() -> String? {
        guard let config = try? String(contentsOf: home.appendingPathComponent(".cloudflared/config.yml"), encoding: .utf8),
              let line = config.split(separator: "\n").first(where: { $0.contains("hostname:") }),
              let host = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces),
              !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
        return "https://" + host
    }

    /// Writes the network first in wifi.json (mode 600); the relay's next W line takes it to the knob. Returns a problem.
    static func wifiSave(_ ssid: String, _ pass: String) -> String? {
        let current = (try? Data(contentsOf: wifiFile)).flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
        let (list, problem) = Core.wifiWith(current?.isTable == true ? current : .array([]), ssid, pass)
        guard let list else { return problem }
        guard let data = try? JSONEncoder().encode(list),
              FileManager.default.createFile(atPath: wifiFile.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { return "cannot write wifi.json" }
        return nil
    }

    private var wifiAsking = false

    /// cmd "wifi_add": the Mac's current network with nothing typed (Clawd Wi-Fi.app: CoreWLAN SSID + the keychain
    /// password); when it cannot, two dialogs ask for the network and its password. Neither goes to the trail.
    func wifiAdd() -> String? {
        guard !wifiAsking else { return "the Mac is asking already" }
        wifiAsking = true
        Task {
            let problem = await self.addNetwork()
            self.wifiAsking = false
            SwiftRoutes.trail("wifi_add → \(problem ?? "saved") [swift]")
        }
        return nil
    }

    private func addNetwork() async -> String? {
        guard FileManager.default.fileExists(atPath: Self.wifiApp.path) else { return await Self.askTyped(nil) }
        try? FileManager.default.removeItem(at: Self.wifiPickFile)
        _ = await Proc.run("/usr/bin/open", ["-g", "-W", Self.wifiApp.path, "--args", "--out", Self.wifiPickFile.path, "--password"],
                           timeout: 180)
        let doc = (try? Data(contentsOf: Self.wifiPickFile)).flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
        try? FileManager.default.removeItem(at: Self.wifiPickFile)  // it held the password
        if let doc, doc["ok"].isTrue, let ssid = doc["ssid"]?.string, let pass = doc["pass"]?.string {
            if let why = Self.wifiSave(ssid, pass) {
                SwiftRoutes.trail("wifi_add: helper network not saved: \(why) [swift]")
            } else {
                return nil
            }
        } else {
            SwiftRoutes.trail("wifi_add: helper → \(doc?["error"]?.string ?? "no answer"), asking typed [swift]")
        }
        return await Self.askTyped(doc?["ssid"]?.string)
    }

    /// The typed route: the network (prefilled when known), then its password in a secure field.
    @MainActor
    private static func askTyped(_ ssid: String?) -> String? {
        NSApp.activate()
        let name = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        name.stringValue = ssid ?? ""
        guard prompt("Knob: add a Wi-Fi network", "The network for the knob (2.4 GHz).", name, "Next") else { return "cancelled" }
        let network = name.stringValue.trimmingCharacters(in: .whitespaces)
        let secret = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        guard prompt("Knob: Wi-Fi password", "For \"\(network)\". It stays on this Mac and the knob.", secret, "Save") else {
            return "cancelled"
        }
        return wifiSave(network, secret.stringValue)
    }

    @MainActor
    private static func prompt(_ title: String, _ text: String, _ field: NSTextField, _ ok: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: ok)
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: enrolment (localhost only: a key never arrives over the LAN or the tunnel)

    /// POST /api/enrol {id, key}: a knob's device key, from the relay (BLE / USB E line). Same key again = no change.
    func enrol(_ message: JSON?) -> String? {
        if let problem = Core.enrolProblem(message) { return problem }
        guard let id = message?["id"]?.string, let key = message?["key"]?.string else { return "bad enrolment" }
        var devices = SwiftRoutes.knobDevices()
        if devices[id] == key { return nil }
        devices[id] = key
        guard let data = try? JSONEncoder().encode(devices),
              FileManager.default.createFile(atPath: Self.devicesFile.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { return "cannot write devices.json" }
        SwiftRoutes.trail("knob \(id) enrolled [swift]")
        return nil
    }
}
