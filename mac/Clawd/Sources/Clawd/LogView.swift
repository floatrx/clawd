import AppKit
import SwiftUI

/// The tail of a log file, refreshed while shown (.work/plans/clawd-hub.md phase 6). Secrets are masked before display:
/// the tunnel hosts, the bridge token and the stored Wi-Fi passwords (none should be in a log; this is the safety net).
@MainActor
@Observable
final class LogTail {
    nonisolated static let maxBytes = 400_000
    nonisolated static let maxLines = 2_000

    private(set) var lines: [String] = []
    private(set) var size: UInt64 = 0
    private let url: URL
    private let only: String?
    private var loop: Task<Void, Never>?

    /// `only`: keep the lines that contain it (the knob's own lines in the relay log).
    init(url: URL, only: String? = nil) {
        self.url = url
        self.only = only
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.reload()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    private func reload() async {
        let url = url, only = only
        let current = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        guard current != size || lines.isEmpty else { return }
        let read = await Task.detached(priority: .utility) { () -> [String] in
            let text = Redactor.shared.mask(Shell.tail(url, bytes: LogTail.maxBytes))
            var all = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            if current > UInt64(LogTail.maxBytes), !all.isEmpty { all.removeFirst() }  // a line cut by the byte window
            if let only { all = all.filter { $0.contains(only) } }
            return Array(all.suffix(LogTail.maxLines))
        }.value
        size = current
        lines = read
    }
}

/// Masks what must never show on screen. Read once; the values themselves are never logged or kept elsewhere.
final class Redactor: Sendable {
    static let shared = Redactor()
    private let secrets: [(String, String)]

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var found: [(String, String)] = []
        if let config = try? String(contentsOf: home.appendingPathComponent(".cloudflared/config.yml"), encoding: .utf8) {
            for line in config.split(separator: "\n") where line.contains("hostname:") {
                if let host = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces), host.count > 3 {
                    found.append((host, "<tunnel-host>"))
                }
            }
        }
        if let data = try? Data(contentsOf: home.appendingPathComponent(".config/orca-deck/bridge.json")),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let token = json["token"] as? String,
           token.count > 8 {
            found.append((token, "<token>"))
        }
        if let data = try? Data(contentsOf: home.appendingPathComponent(".config/orca-deck/wifi.json")),
           let nets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for net in nets { if let pass = net["pass"] as? String, pass.count >= 6 { found.append((pass, "<password>")) } }
        }
        secrets = found
    }

    func mask(_ text: String) -> String {
        secrets.reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
}

/// A log on screen: search, «тільки помилки», follow the end, open in Console.
struct LogPanel: View {
    let url: URL
    var only: String? = nil
    @State private var tail: LogTail?
    @State private var query = ""
    @State private var errorsOnly = false
    @State private var follow = true

    private static let errorWords = ["error", "fail", " ERR ", "E (", "crash", "exited", "refused", "збій", "не вдалося"]

    static func isError(_ line: String) -> Bool {
        let lower = line.lowercased()
        return errorWords.contains { lower.contains($0.lowercased()) }
    }

    private var shown: [String] {
        let lines = tail?.lines ?? []
        return lines.filter { line in
            (!errorsOnly || Self.isError(line)) && (query.isEmpty || line.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("Пошук", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Toggle("Тільки помилки", isOn: $errorsOnly).toggleStyle(.checkbox)
                Toggle("Слідкувати", isOn: $follow).toggleStyle(.checkbox)
                Spacer()
                Button("Console") {
                    NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"),
                                            configuration: NSWorkspace.OpenConfiguration())
                }
                .help("Відкрити лог у Console")
            }
            .padding(10)
            Divider()
            let lines = shown
            if lines.isEmpty {
                Text(tail?.lines.isEmpty ?? true ? "Лог порожній або ще читається" : "Нічого не знайдено")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView(.vertical) {  // long lines wrap: a sideways scroll hid the start of every line
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(Self.isError(line) ? Color.red : Color.primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(index)
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: lines.count, initial: true) { _, count in
                        if follow, count > 0 { reader.scrollTo(count - 1, anchor: .bottom) }
                    }
                }
            }
            Divider()
            Text("\(lines.count) з \(tail?.lines.count ?? 0) рядків · \(url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .onAppear {
            let fresh = LogTail(url: url, only: only)
            tail = fresh
            fresh.start()
        }
        .onDisappear { tail?.stop() }
        .id(url.path + (only ?? ""))
    }
}
