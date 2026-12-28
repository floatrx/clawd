import AudioToolbox
import ClawdCore
import CoreAudio
import Darwin
import Foundation
import IOKit.ps

/// GET /api/mac in Swift (bridge.lua `macStatus`, step 8.4b): what the knob's Clock and Mac remote show. The answer is
/// built from cached values at once; Now Playing (every 5 s) and the Claude plan limits (every 5 min) refresh in the
/// background, started by a request, as Lua does. CPU is measured between two calls, so the first answer has none.
actor MacStatus {
    static let shared = MacStatus()
    static let nowPlayingSeconds = 5.0
    static let claudeUsageSeconds = 300.0  // CLAUDE_USAGE_SECONDS
    static let orcaCLI = "/Applications/Orca.app/Contents/Resources/bin/orca"
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// No disk cache, no cookie store: a cached response would keep the request's Authorization header on disk.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    /// The answer's shape: nil fields are omitted, as hs.json drops nil table fields.
    struct Answer: Encodable {
        let v: Int
        let at: Int
        var volume: Int?
        var muted: Bool?
        var output: String?
        var micMuted: Bool?
        var micVolume: Int?
        var mic: String?
        var battery: Int?
        var charging: Bool
        var cpu: Int?
        var playing: NowPlaying?
        /// Set by the Focus command in Lua; commands are not ported yet (step 6), so always nil here.
        var focusError: String?
        var claude: ClaudeUsage?
        var claudeError: String?
    }

    private var cpuTicks: CPUTicks?
    private var nowPlaying: NowPlaying?
    private var nowPlayingAt = 0.0
    private var nowPlayingTask: Task<Void, Never>?
    private var claudeUsage: ClaudeUsage?
    private var claudeUsageError: String?
    private var claudeUsageAt = 0.0
    private var claudeUsageTask: Task<Void, Never>?

    /// Lets `Clawd --bridge-get` skip a background refresh (the usage endpoint is the user's account).
    var refreshesNowPlaying = true
    var refreshesClaudeUsage = true

    /// The last Focus shortcut failure (cmd "focus"), shown on the knob until a run succeeds.
    private(set) var focusError: String?
    func setFocusError(_ text: String?) { focusError = text }

    func configure(nowPlaying: Bool, claudeUsage: Bool) {
        refreshesNowPlaying = nowPlaying
        refreshesClaudeUsage = claudeUsage
    }

    func status() -> Answer {
        var out = Answer(v: Core.PROTOCOL, at: Int(SwiftRoutes.nowMs()), charging: false)
        if let device = Audio.defaultDevice(input: false) {
            out.volume = Audio.volume(device, input: false).map { Int(($0 * 100 + 0.5).rounded(.down)) }
            out.muted = Audio.muted(device, input: false) ?? false
            out.output = Audio.name(device)
        }
        if let mic = Audio.defaultDevice(input: true) {  // the knob's Mic Mute
            out.micMuted = Audio.muted(mic, input: true) ?? false
            out.micVolume = Audio.volume(mic, input: true).map { Int(($0 * 100 + 0.5).rounded(.down)) }
            out.mic = Audio.name(mic)
        }
        let power = PowerSource.read()
        out.battery = power.percentage.map { Int(($0 + 0.5).rounded(.down)) }
        out.charging = power.charging || power.source == kIOPMACPowerKey
        let current = Self.cpuTicks()
        out.cpu = Core.cpuPercent(cpuTicks, current)
        cpuTicks = current
        out.playing = nowPlaying
        out.focusError = focusError
        out.claude = claudeUsage
        out.claudeError = claudeUsageError
        let seconds = Date().timeIntervalSince1970
        if refreshesClaudeUsage, seconds - claudeUsageAt >= Self.claudeUsageSeconds {
            claudeUsageAt = seconds
            refreshClaudeUsage()
        }
        if refreshesNowPlaying, seconds - nowPlayingAt >= Self.nowPlayingSeconds {
            nowPlayingAt = seconds
            askNowPlaying()
        }
        return out
    }

    /// Waits for the background refreshes a request started (for `Clawd --bridge-get` only; routes never wait).
    func settle() async {
        await nowPlayingTask?.value
        await claudeUsageTask?.value
    }

    // MARK: Now Playing

    /// The players are asked directly with the same AppleScript as bridge.lua's NOW_PLAYING_SCRIPT; one ask at a time.
    private func askNowPlaying() {
        if nowPlayingTask != nil { return }
        nowPlayingTask = Task {
            let result = await Proc.run("/usr/bin/osascript", ["-e", Self.nowPlayingScript], timeout: 60)
            self.finishNowPlaying(result)
        }
    }

    private func finishNowPlaying(_ result: Proc.Result?) {
        nowPlayingTask = nil
        guard let result, result.code == 0 else {
            nowPlaying = nil
            return
        }
        nowPlaying = Core.nowPlayingOf(result.out)
    }

    // MARK: Claude plan limits

    /// The same GET api.anthropic.com/api/oauth/usage Orca's status bar makes, with the OAuth token of Orca's active
    /// Claude account read from the Keychain by `security`. The token stays inside this function: never logged, never
    /// stored, never in an error — only the percents leave it.
    private func refreshClaudeUsage() {
        if claudeUsageTask != nil { return }
        claudeUsageTask = Task {
            let outcome = await Self.fetchClaudeUsage()
            self.finishClaudeUsage(outcome)
        }
    }

    private enum UsageOutcome: Sendable {
        case noCredentials
        case http(Int)
        case answer(JSON?)
    }

    private func finishClaudeUsage(_ outcome: UsageOutcome) {
        claudeUsageTask = nil
        switch outcome {
        case .noCredentials:
            claudeUsageError = "no Claude credentials"
            return
        case .http(let status):
            claudeUsageError = "usage HTTP \(status)"
        case .answer(let doc):
            claudeUsage = doc.flatMap { Core.claudeUsageOf($0) }
            claudeUsageError = claudeUsage == nil ? "usage: unexpected answer" : nil
        }
        let text = claudeUsageError ?? "5h \(claudeUsage?.session.map(String.init) ?? "nil")% · week \(claudeUsage?.week.map(String.init) ?? "nil")%"
        SwiftRoutes.trail("claude usage: \(text) [swift]")
    }

    private static func fetchClaudeUsage() async -> UsageOutcome {
        let home = await activeClaudeHome()
        let services = Core.credentialServices(home)
        guard let token = await claudeToken(services) else { return .noCredentials }
        var request = URLRequest(url: usageURL, timeoutInterval: 30)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        guard let (body, response) = try? await session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return .http(-1) }
        if status != 200 { return .http(status) }
        return .answer(try? JSONDecoder().decode(JSON.self, from: body))
    }

    /// The home (CLAUDE_CONFIG_DIR) of Orca's active Claude account, from `orca account list --json`.
    private static func activeClaudeHome() async -> String? {
        guard let result = await Proc.run(orcaCLI, ["account", "list", "--json"], timeout: 30),
              let doc = try? JSONDecoder().decode(JSON.self, from: Data(result.out.utf8)),
              let claude = doc["result"]?["claude"], claude.isTable else { return nil }
        var home: String?
        // Lua's ==, where nil == nil too.
        for account in claude["accounts"]?.luaItems ?? [] where account["id"] == claude["activeAccountId"] {
            home = account["home"]?.string
        }
        return home
    }

    /// The first service whose Keychain item holds `claudeAiOauth.accessToken`.
    private static func claudeToken(_ services: [String]) async -> String? {
        for service in services {
            guard let result = await Proc.run("/usr/bin/security", ["find-generic-password", "-s", service, "-w"], timeout: 30),
                  result.code == 0,
                  let doc = try? JSONDecoder().decode(JSON.self, from: Data(result.out.utf8)),
                  let token = doc["claudeAiOauth"]?["accessToken"]?.string, !token.isEmpty else { continue }
            return token
        }
        return nil
    }

    // MARK: CPU

    /// The `overall` CPU ticks over all cores, as hs.host.cpuUsageTicks(): active = user + system + nice.
    static func cpuTicks() -> CPUTicks? {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        var ticks = CPUTicks()
        for cpu in 0..<Int(count) {
            let base = cpu * Int(CPU_STATE_MAX)
            let user = Double(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            let system = Double(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            let nice = Double(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            let idle = Double(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
            ticks.active += user + system + nice
            ticks.idle += idle
        }
        return ticks
    }

    /// bridge.lua NOW_PLAYING_SCRIPT, verbatim: Music, Spotify, then a YouTube watch tab in Chrome or Safari.
    static let nowPlayingScript = """
        set out to ""
        if application "Music" is running then
          tell application "Music" to if player state is playing then set out to "Music" & tab & (name of current track) & " — " & (artist of current track)
        end if
        if out is "" and application "Spotify" is running then
          tell application "Spotify" to if player state is playing then set out to "Spotify" & tab & (name of current track) & " — " & (artist of current track)
        end if
        if out is "" and application "Google Chrome" is running then
          tell application "Google Chrome"
            repeat with w in windows
              repeat with t in tabs of w
                if URL of t contains "youtube.com/watch" then
                  set out to "YouTube" & tab & (title of t)
                  exit repeat
                end if
              end repeat
              if out is not "" then exit repeat
            end repeat
          end tell
        end if
        if out is "" and application "Safari" is running then
          tell application "Safari"
            repeat with w in windows
              repeat with t in tabs of w
                if URL of t contains "youtube.com/watch" then
                  set out to "YouTube" & tab & (name of t)
                  exit repeat
                end if
              end repeat
              if out is not "" then exit repeat
            end repeat
          end tell
        end if
        return out

        """
}

/// The default audio devices through CoreAudio, read only (what hs.audiodevice gives Lua).
enum Audio {
    static func defaultDevice(input: Bool) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    /// The device's volume 0…1: the virtual main volume (works for devices with per-channel volume only, e.g. AirPods),
    /// else the main element's scalar.
    static func volume(_ device: AudioObjectID, input: Bool) -> Double? {
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        for selector in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectHasProperty(device, &address) else { continue }
            var value = Float32(0)
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr { return Double(value) }
        }
        return nil
    }

    static func muted(_ device: AudioObjectID, input: Bool) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    static func name(_ device: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }
}

/// Battery and power source through IOKit power sources (what hs.battery gives Lua).
enum PowerSource {
    struct Reading {
        var percentage: Double?
        var charging = false
        var source: String?
    }

    static func read() -> Reading {
        var out = Reading()
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return out }
        out.source = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
        let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] ?? []
        for source in list {
            guard let info = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  info[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            if let current = info[kIOPSCurrentCapacityKey] as? Double, let max = info[kIOPSMaxCapacityKey] as? Double, max > 0 {
                out.percentage = current / max * 100
            }
            out.charging = info[kIOPSIsChargingKey] as? Bool ?? false
            break
        }
        return out
    }
}

/// A program run without a shell, with a time limit; stdout and stderr both kept. nil when it cannot start.
enum Proc {
    struct Result: Sendable {
        var code: Int32
        var out: String
        var err: String
    }

    static func run(_ program: String, _ args: [String], timeout: TimeInterval) async -> Result? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: program)
                process.arguments = args
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    continuation.resume(returning: nil)
                    return
                }
                let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                // stderr is read on its own queue: a full stderr pipe would otherwise block the program.
                nonisolated(unsafe) var errData = Data()
                let errDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .utility).async {
                    errData = err.fileHandleForReading.readDataToEndOfFile()
                    errDone.signal()
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                errDone.wait()
                process.waitUntilExit()
                timer.cancel()
                continuation.resume(returning: Result(code: process.terminationStatus,
                                                      out: String(decoding: outData, as: UTF8.self),
                                                      err: String(decoding: errData, as: UTF8.self)))
            }
        }
    }
}
