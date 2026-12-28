import ClawdCore
import Foundation

/// `Clawd --agent history|context|stop|say|answer <sessionId>` — bridge/agent.cjs's interface in Swift (step 8.3):
/// the text (say) or the JSON request (answer) on stdin, one JSON line on stdout, `{"error": …}` and exit 1 on failure.
enum AgentTool {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--agent") else { return }
        let rest = Array(args.dropFirst(flag + 1))
        guard rest.count >= 2 else { fail("usage: Clawd --agent history|context|stop|say|answer <sessionId>") }
        let mode = rest[0], agent = OrcaAgent(sessionId: rest[1])
        let input = ["say", "answer"].contains(mode)
            ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) : ""
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: Result<JSON, any Error> = .failure(OrcaAgent.Failure.message("not run"))
        Task.detached {
            outcome = await Result(catching: {
                switch mode {
                case "history": return try await agent.history()
                case "context": return try await agent.context()
                case "stop": return try await agent.stop()
                case "close": return try await agent.close()
                case "say": return try await agent.say(input)
                case "answer":
                    let request = (try? JSONDecoder().decode(JSON.self, from: Data((input.isEmpty ? "{}" : input).utf8))) ?? [:]
                    return try await agent.answer(request)
                default: throw OrcaAgent.Failure.message("unknown mode \"\(mode)\": use history, context, stop, say or answer")
                }
            })
            done.signal()
        }
        done.wait()
        switch outcome {
        case .success(let json):
            print(String(decoding: (try? JSONEncoder().encode(json)) ?? Data("{}".utf8), as: UTF8.self))
            exit(0)
        case .failure(let error):
            fail("\(error)")
        }
    }

    private static func fail(_ message: String) -> Never {
        let body = (try? JSONEncoder().encode(JSON.object(["error": .string(message)]))) ?? Data()
        print(String(decoding: body, as: UTF8.self))
        exit(1)
    }
}

extension Result where Failure == any Error {
    init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
