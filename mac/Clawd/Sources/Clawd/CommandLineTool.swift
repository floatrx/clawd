import Foundation

/// `Clawd --cmd pause|resume|restart <service|all> [minutes]`: writes the command file for the running hub and exits.
@MainActor
enum CommandLineTool {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--cmd") else { return }
        let rest = Array(args.dropFirst(flag + 1))
        guard rest.count >= 2 || rest.first == "renew-now", ["pause", "resume", "restart", "adopt", "release", "renew-now", "front", "route", "poller", "test-event"].contains(rest[0]) else {
            print("usage: Clawd --cmd renew-now | front on|off | route <path> swift|lua | poller hub|lua | test-event attention|done | pause|resume|restart|adopt|release <\(Catalogue.services.map(\.id).joined(separator: "|"))|all> [minutes]")
            exit(2)
        }
        let target = rest[0] == "route" && rest.count > 2 ? "\(rest[1]) \(rest[2])" : (rest.count > 1 ? rest[1] : "renew")
        let command = Pauses.Command(verb: rest[0], target: target, minutes: rest.count > 2 ? Double(rest[2]) : nil)
        do {
            try JSONEncoder().encode(command).write(to: Pauses.commandURL, options: .atomic)
            print("queued: \(rest.joined(separator: " ")) (the hub takes it within 5 s)")
            exit(0)
        } catch {
            print("cannot write \(Pauses.commandURL.path): \(error)")
            exit(1)
        }
    }
}
