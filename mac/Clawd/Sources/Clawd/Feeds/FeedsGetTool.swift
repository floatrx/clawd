import ClawdCore
import Foundation

/// `Clawd --feeds-get`: GET /api/feeds answered in this process by FeedsCenter (no running hub, no ports, no auth),
/// printed as JSON, then exit — to compare Swift with the Lua bridge before the route flag flips.
///
/// The feeds only read caches that refresh in the background (as in Lua), so a fresh process would print empty pages.
/// The tool polls Orca once, loads the PR radar, then builds the feeds and waits for the refreshes they started,
/// round after round (Context reads four sessions a pass), and prints the build after the last round.
enum FeedsGetTool {
    static let maxRounds = 12

    static func runIfAsked() {
        guard CommandLine.arguments.contains("--feeds-get") else { return }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var body: JSON?
        Task.detached {
            await BridgeState.shared.poll()
            _ = await PRRadar.shared.status()
            await PRRadar.shared.settle()
            for _ in 0..<maxRounds {
                _ = await FeedsCenter.shared.status()
                if !(await FeedsCenter.shared.settle()) { break }
            }
            body = await FeedsCenter.shared.status()
            done.signal()
        }
        done.wait()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let body, let data = try? encoder.encode(body) else { exit(1) }
        print(String(decoding: data, as: UTF8.self))
        exit(0)
    }
}
