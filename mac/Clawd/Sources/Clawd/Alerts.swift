import AppKit
import Foundation
import UserNotifications

/// Failure signals (.work/plans/clawd-hub.md § Signals): one macOS notification when a service fails and one when it
/// recovers; a failure that lasts TELEGRAM_AFTER goes to Telegram once. The episode state lives in
/// ~/.config/orca-deck/hub-alerts.json, so a hub restart neither repeats nor forgets an alert.
@MainActor
final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Alerts()

    /// A failure must hold for this many checks (5 s each) before it is announced: a bridge reload or a launchd restart
    /// blips red for a moment and is not news.
    static let confirmChecks = 2
    static let telegramAfter: TimeInterval = 5 * 60
    private static let stateURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/orca-deck/hub-alerts.json")
    private static let telegram = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/tg-send.sh")
    private static let openLog = "open-log"

    struct Episode: Codable {
        var since: Date
        var summary: String
        var notified = false
        var telegrammed = false
    }

    private var episodes: [String: Episode] = [:]
    private var failedChecks: [String: Int] = [:]
    private var canNotify = false

    override private init() {
        super.init()
        if let data = try? Data(contentsOf: Self.stateURL),
           let saved = try? JSONDecoder().decode([String: Episode].self, from: data) {
            episodes = saved
        }
    }

    func start() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let open = UNNotificationAction(identifier: Self.openLog, title: "Відкрити лог")
        center.setNotificationCategories([UNNotificationCategory(identifier: "service", actions: [open], intentIdentifiers: [])])
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in Alerts.shared.canNotify = granted }
        }
    }

    /// Called after each check with every service's health.
    func update(_ health: [String: Health]) {
        var changed = false
        for service in Catalogue.services {
            guard let now = health[service.id] else { continue }
            if now.level == .failed {
                failedChecks[service.id, default: 0] += 1
                if episodes[service.id] == nil, failedChecks[service.id, default: 0] >= Self.confirmChecks {
                    episodes[service.id] = Episode(since: Date(), summary: now.summary)
                    changed = true
                }
                guard var episode = episodes[service.id] else { continue }
                if !episode.notified, canNotify {  // waits for the user's Allow: a banner never shown is not "notified"
                    notify(service, title: "\(service.name): збій", body: now.summary)
                    episode.notified = true
                    changed = true
                }
                if !episode.telegrammed, Date().timeIntervalSince(episode.since) >= Self.telegramAfter {
                    sendTelegram(service, summary: now.summary, since: episode.since)
                    episode.telegrammed = true
                    changed = true
                }
                episodes[service.id] = episode
            } else if now.level == .paused {
                // Paused on purpose: an open failure is frozen, not closed — after the pause it either goes on (no
                // second banner or Telegram) or recovers. Closing it here re-announced a two-month-old failure.
                failedChecks[service.id] = 0
            } else if now.level != .unknown {
                failedChecks[service.id] = 0
                if let episode = episodes.removeValue(forKey: service.id) {
                    if episode.notified {
                        let lasted = Format.duration(Int(Date().timeIntervalSince(episode.since)))
                        notify(service, title: "\(service.name): відновився", body: "\(now.summary) · збій тривав \(lasted)")
                    }
                    if episode.telegrammed { sendTelegram(service, recovered: now.summary) }
                    changed = true
                }
            }
        }
        if changed { save() }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(episodes) else { return }
        try? data.write(to: Self.stateURL, options: .atomic)
    }

    // MARK: macOS notifications

    private func notify(_ service: ServiceInfo, title: String, body: String) {
        guard canNotify else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = "service"
        content.userInfo = ["service": service.id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "\(service.id)-\(Date().timeIntervalSince1970)",
                                                                     content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["service"] as? String
        done()
        Task { @MainActor in
            // A click on the banner or on «Відкрити лог»: the service's log in Console (phase 6 brings an own log view).
            if let log = Catalogue.services.first(where: { $0.id == id })?.log {
                NSWorkspace.shared.open([log], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"),
                                        configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    // MARK: Telegram

    private func sendTelegram(_ service: ServiceInfo, summary: String, since: Date) {
        telegram("<b>Clawd: \(escape(service.name)) — збій</b>\n\(escape(summary))\nтриває з \(escape(Format.date(since.timeIntervalSince1970)))")
    }

    private func sendTelegram(_ service: ServiceInfo, recovered summary: String) {
        telegram("<b>Clawd: \(escape(service.name)) відновився</b>\n\(escape(summary))")
    }

    /// The owner's tg-send.sh, as the relay's crash reports use it. Summaries never carry a host or a token.
    private func telegram(_ html: String) {
        let script = Self.telegram.path
        guard FileManager.default.isExecutableFile(atPath: script) else { return }
        Task.detached {
            // launchd gives the hub a bare PATH; tg-send.sh needs node / pnpm (the relay hit the same, 2026-12-23).
            let path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            let (status, _) = await Shell.run("/usr/bin/env", ["PATH=\(path)", script, html], timeout: 30)
            if status != 0 { FileHandle.standardError.write("telegram failed: exit \(status)\n".data(using: .utf8)!) }
        }
    }

    private func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
