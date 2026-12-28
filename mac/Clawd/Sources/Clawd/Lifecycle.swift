import AppKit
import Darwin

/// One hub at a time, and its children live and die with it.
@MainActor
enum Lifecycle {
    private static let lockPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/orca-deck/hub.lock").path
    private static var lockFD: Int32 = -1
    private static var sigterm: DispatchSourceSignal?

    static func begin() {
        guard !Snapshot.active else { return }
        // A second hub (a manual launch next to the LaunchAgent's) would start a second relay: it leaves at once.
        // exit(0) is a successful exit, which KeepAlive (SuccessfulExit = false) does not restart.
        lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
        if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            FileHandle.standardError.write("another Clawd hub is running — leaving\n".data(using: .utf8)!)
            exit(0)
        }
        // Ports first, children second: the relay asks 7352 a second after it starts (a refused poll at 22:20:58).
        BridgeFront.shared.startIfConfigured()
        Supervisor.shared.start(paused: Set(Pauses.shared.paused.keys))

        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Supervisor.shared.stopAll() }
        }
        // launchctl bootout sends SIGTERM, which ends an app without willTerminate: stop the children first.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { Supervisor.shared.stopAll() }
            exit(0)
        }
        source.resume()
        sigterm = source
    }
}
