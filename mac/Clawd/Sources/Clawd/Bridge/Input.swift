import AppKit
import ApplicationServices
import AudioToolbox
import CoreAudio

/// What the bridge did with Hammerspoon's eventtap and audiodevice (step 8.6c): key chords into Orca or the front app,
/// scroll, media keys, and the output / mic volume. Key events need Accessibility for Clawd; volume does not.
enum Input {
    static let orcaBundle = "com.stablyai.orca"

    struct Chord: Sendable { let flags: CGEventFlags; let key: CGKeyCode }

    // Orca's own shortcuts (README § Requirements) and the jog wheel's chords (bridge.lua JOG_KEYS).
    static let nextWorktree = Chord(flags: [.maskControl, .maskAlternate, .maskCommand], key: 125)  // ↓
    static let previousWorktree = Chord(flags: [.maskControl, .maskAlternate, .maskCommand], key: 126)  // ↑
    static let nextTab = Chord(flags: [.maskCommand, .maskShift], key: 30)  // ]
    static let right = Chord(flags: [], key: 124)
    static let returnKey = Chord(flags: [], key: 36)
    static let resetZoom = Chord(flags: [.maskCommand], key: 29)  // 0
    static let jog: [String: (up: Chord, down: Chord)] = [
        "undo": (Chord(flags: [.maskCommand, .maskShift], key: 6), Chord(flags: [.maskCommand], key: 6)),
        "tab": (Chord(flags: [.maskControl], key: 48), Chord(flags: [.maskControl, .maskShift], key: 48)),
        "zoom": (Chord(flags: [.maskCommand], key: 24), Chord(flags: [.maskCommand], key: 27)),
        "frame": (Chord(flags: [], key: 124), Chord(flags: [], key: 123)),
    ]
    // NX_KEYTYPE_PLAY / NEXT / PREVIOUS (bridge.lua MEDIA_KEYS).
    static let mediaKeys: [String: Int32] = ["play": 16, "next": 17, "prev": 18]

    /// Whether Clawd may post key events. Until it may, the key commands stay with the Lua bridge.
    static var trusted: Bool { AXIsProcessTrusted() }

    /// Asks macOS once to list Clawd under Privacy → Accessibility (the user switches it on there).
    nonisolated(unsafe) private static var asked = false

    static func askForTrust() {
        guard !asked else { return }  // once per hub run, not on every crown detent
        asked = true
        // The value of kAXTrustedCheckOptionPrompt (the global itself is not concurrency-safe to read in Swift 6).
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static var orca: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: orcaBundle).first
    }

    /// One chord: to the front app, or straight to a process (`pid`) without raising it.
    /// As a real keyboard (and hs.eventtap.keyStroke) does it: each modifier goes down as its own event, then the key,
    /// then the modifiers go up. One key event that only carries the flags acked fine but Orca (Electron) ignored it
    /// (2026-12-29: `turn` ±1 left the worktree where it was). Arrow keys carry Fn + NumPad, as from the hardware.
    static func press(_ chord: Chord, pid: pid_t? = nil) {
        let source = CGEventSource(stateID: .hidSystemState)
        let modifiers: [(CGEventFlags, CGKeyCode)] = [(.maskCommand, 55), (.maskShift, 56), (.maskAlternate, 58), (.maskControl, 59)]
            .filter { chord.flags.contains($0.0) }
        func post(_ event: CGEvent?) {
            guard let event else { return }
            if let pid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
        }
        var held: CGEventFlags = []
        for (flag, code) in modifiers {
            held.insert(flag)
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
            event?.flags = held
            post(event)
        }
        var keyFlags = chord.flags
        if (123...126).contains(chord.key) { keyFlags.formUnion([.maskSecondaryFn, .maskNumericPad]) }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: chord.key, keyDown: down)
            event?.flags = keyFlags
            post(event)
        }
        for (flag, code) in modifiers.reversed() {
            held.remove(flag)
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
            event?.flags = held
            post(event)
        }
    }

    /// Lua's press(chord, background): Orca in front → a plain press; `background` → posted to Orca's process without
    /// raising it (the knob turning while you are elsewhere); else Orca comes forward first.
    @MainActor
    static func pressInOrca(_ chord: Chord, background: Bool) async -> String? {
        guard let app = orca else { return "Orca is not running" }
        if app.isActive {
            press(chord)
        } else if background {
            press(chord, pid: app.processIdentifier)
        } else {
            app.activate()
            try? await Task.sleep(for: .milliseconds(80))  // ACTIVATE_SECONDS
            press(chord)
        }
        return nil
    }

    /// Scroll lines (positive = down), as hs.eventtap.event.newScrollEvent({0, -value}, {}, "line").
    static func scroll(lines: Int32) {
        CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -lines, wheel2: 0, wheel3: 0)?
            .post(tap: .cghidEventTap)
    }

    /// A media key down + up, as hs.eventtap.event.newSystemKeyEvent.
    static func mediaKey(_ key: Int32) {
        for down in [true, false] {
            let data1 = Int((key << 16) | ((down ? 0xA : 0xB) << 8))
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00),
                               timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }

    // MARK: audio

    static func setVolume(_ device: AudioObjectID, input: Bool, _ value: Double) -> Bool {
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        var level = Float32(max(0, min(1, value)))
        for selector in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectHasProperty(device, &address) else { continue }
            if AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &level) == noErr { return true }
        }
        return false
    }

    static func setMuted(_ device: AudioObjectID, input: Bool, _ muted: Bool) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                                 mScope: input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return false }
        var value = UInt32(muted ? 1 : 0)
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }
}
