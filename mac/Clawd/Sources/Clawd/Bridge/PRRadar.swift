import ClawdCore
import Foundation

/// GET /api/prs in Swift (bridge.lua `prsStatus` / `refreshPrs`, step 8.4b): the user's open PRs and their review
/// requests from `gh api graphql` (gh's own login), refreshed in the background at most every 60 s while the route is
/// read. The answer is built from the last result at once, so the very first one has `loaded: false`, as in Lua.
actor PRRadar {
    static let shared = PRRadar()
    static let gh = "/opt/homebrew/bin/gh"
    static let refreshSeconds = 60.0  // PRS_SECONDS

    /// One PR as the knob and the watch get it (no url, no run ids: `rerun` says whether a failed run exists).
    struct Item: Encodable {
        let key: String
        let repo: String
        let number: Int
        let title: String
        let checks: String
        let mine: Bool
        let draft: Bool
        let review: String
        let rerun: Bool
    }

    struct Answer: Encodable {
        let v: Int
        let at: Int
        let prs: [Item]
        let error: String?
        let loaded: Bool
    }

    private(set) var prs: [PR]?
    private var error: String?
    private var refreshedAt = 0.0
    /// After a rerun: the next GET asks GitHub again (the checks are running).
    func expire() { refreshedAt = 0 }
    private var task: Task<Void, Never>?

    func status() -> Answer {
        let now = Date().timeIntervalSince1970
        if now - refreshedAt >= Self.refreshSeconds {
            refreshedAt = now
            refresh()
        }
        let items = (prs ?? []).map {
            Item(key: $0.key, repo: $0.repo, number: $0.number, title: $0.title, checks: $0.checks, mine: $0.mine,
                 draft: $0.draft, review: $0.review, rerun: !$0.failedRuns.isEmpty)
        }
        return Answer(v: Core.PROTOCOL, at: Int(SwiftRoutes.nowMs()), prs: items, error: error, loaded: prs != nil)
    }

    /// Waits for a refresh a request started (for `Clawd --bridge-get` only; the route never waits).
    func settle() async { await task?.value }

    private func refresh() {
        if task != nil { return }
        task = Task {
            let result = await Proc.run(Self.gh, ["api", "graphql", "-f", "query=" + Core.PR_QUERY], timeout: 60)
            self.finish(result)
        }
    }

    private func finish(_ result: Proc.Result?) {
        task = nil
        guard let result else {  // no gh at that path: say so instead of "asking GitHub…" forever
            error = "gh not found at " + Self.gh
            return
        }
        let doc = result.code == 0 ? try? JSONDecoder().decode(JSON.self, from: Data(result.out.utf8)) : nil
        if let fresh = Core.prsOf(doc) {
            prs = fresh
            error = nil
        } else if result.code != 0 {
            let line = result.err.split(whereSeparator: \.isNewline).first.map(String.init)
            error = "gh: " + (line ?? "exit \(result.code)")
        } else {
            error = "gh: unexpected answer"
        }
        SwiftRoutes.trail("prs: \(error ?? "\(prs?.count ?? 0) open") [swift]")
    }
}
