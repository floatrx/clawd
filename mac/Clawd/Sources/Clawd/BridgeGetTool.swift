import Foundation

/// `Clawd --bridge-get /api/<route> [--no-claude] [--no-playing]`: a ported GET route's JSON, answered in this process
/// by the same handler the hub serves (no running hub, no ports, no auth), then exit. For comparing Swift with Lua
/// before a route flag flips.
///
/// The handlers never wait for their background refreshes (as in Lua), so a fresh process would always print no cpu,
/// no claude and `loaded: false`. The tool asks once, waits for the refreshes that started plus 1 s (the CPU interval),
/// asks again and prints that. `--no-claude` / `--no-playing` skip those refreshes (the usage endpoint is the user's
/// account; the Now Playing AppleScript may raise an Automation prompt for whoever runs this).
enum BridgeGetTool {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--bridge-get") else { return }
        guard flag + 1 < args.count, SwiftRoutes.handles(args[flag + 1]) else {
            print("usage: Clawd --bridge-get <\(SwiftRoutes.ported.sorted().joined(separator: "|"))> [--no-claude] [--no-playing]")
            exit(2)
        }
        let path = args[flag + 1]
        let claude = !args.contains("--no-claude"), playing = !args.contains("--no-playing")
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var reply: SwiftRoutes.Reply?
        Task.detached {
            await MacStatus.shared.configure(nowPlaying: playing, claudeUsage: claude)
            reply = await SwiftRoutes.get(path)
            if path == "/api/mac" || path == "/api/prs" {
                await MacStatus.shared.settle()
                await PRRadar.shared.settle()
                try? await Task.sleep(for: .seconds(1))
                reply = await SwiftRoutes.get(path)
            }
            done.signal()
        }
        done.wait()
        guard let reply else { exit(1) }
        print(String(decoding: reply.body, as: UTF8.self))
        exit(reply.status == 200 ? 0 : 1)
    }
}
