import Foundation

/// feeds.lua `run`: a program with Lua's fixed environment (HOME, USER, TMPDIR, a Homebrew PATH, LANG), an optional
/// working directory and stdin; stdout goes to a temp file (as in Lua: a pipe would wait for every process holding it,
/// so a macro that leaves a background child would never report), stderr is dropped. `Proc.run` inherits the hub's environment instead —
/// under launchd that PATH has no /opt/homebrew/bin, and `vercel` / `claude` (node scripts) would not start.
enum FeedsShell {
    struct Result: Sendable {
        var code: Int32
        var out: String
    }

    static let environment: [String: String] = {
        let env = ProcessInfo.processInfo.environment
        var out = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        for key in ["HOME", "USER", "TMPDIR"] { out[key] = env[key] }
        if out["HOME"] == nil { out["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path }
        return out
    }()

    /// Runs `program` with `args`. A program that cannot start answers 127, as Lua's `/bin/sh -c` wrapper did.
    static func run(_ program: String, _ args: [String], cwd: String? = nil, input: String? = nil,
                    timeout: TimeInterval = 60) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: program)
                process.arguments = args
                process.environment = environment
                if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
                let outPath = FileManager.default.temporaryDirectory.appendingPathComponent("clawd-feed-\(UUID().uuidString).out").path
                guard FileManager.default.createFile(atPath: outPath, contents: nil, attributes: [.posixPermissions: 0o600]),
                      let outFile = FileHandle(forWritingAtPath: outPath) else {
                    continuation.resume(returning: Result(code: 127, out: ""))
                    return
                }
                process.standardOutput = outFile
                process.standardError = FileHandle.nullDevice
                let stdin = input.map { _ in Pipe() }
                process.standardInput = stdin ?? FileHandle.nullDevice
                do { try process.run() } catch {
                    try? outFile.close()
                    try? FileManager.default.removeItem(atPath: outPath)
                    continuation.resume(returning: Result(code: 127, out: ""))
                    return
                }
                if let stdin, let input {
                    DispatchQueue.global(qos: .utility).async {
                        try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
                        try? stdin.fileHandleForWriting.close()
                    }
                }
                let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                process.waitUntilExit()
                timer.cancel()
                try? outFile.close()
                let data = FileManager.default.contents(atPath: outPath) ?? Data()
                try? FileManager.default.removeItem(atPath: outPath)
                continuation.resume(returning: Result(code: process.terminationStatus, out: String(decoding: data, as: UTF8.self)))
            }
        }
    }
}
