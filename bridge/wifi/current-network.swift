// current-network: the Mac's current Wi-Fi network for the knob (.work/plans/knob-wifi-auto.md § A). The knob's
// Settings → "Add the Mac's Wi-Fi" asks the bridge, the bridge starts this app, and the network lands in wifi.json
// with nothing typed.
//
//   current-network --out <file> [--password] → {"ok":true,"ssid":"…","band":"2.4"|"5"|"6"[,"pass":"…"]}
//                                             → {"ok":false,"error":"…"}
// macOS hides the SSID from apps without Location access (Hammerspoon gets nil), so this tiny bundle
// (Clawd Wi-Fi.app, build.sh) asks for Location in its own name. `--password` reads the network's password from the
// System keychain: macOS asks for an admin password in its own dialog. The file is written mode 600; the bridge
// reads it and deletes it. Nothing is printed or logged.
import CoreLocation
import CoreWLAN
import Foundation

var args = Array(CommandLine.arguments.dropFirst())
var outPath: String?
if let i = args.firstIndex(of: "--out"), i + 1 < args.count { outPath = args[i + 1]; args.removeSubrange(i...(i + 1)) }
let wantPassword = args.contains("--password")

func emit(_ value: [String: Any]) -> Never {
  var data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
  data.append("\n".data(using: .utf8)!)
  if let outPath {
    let url = URL(fileURLWithPath: outPath)
    FileManager.default.createFile(atPath: outPath, contents: nil, attributes: [.posixPermissions: 0o600])
    try? data.write(to: url)
  }
  exit(0)
}

final class Asker: NSObject, CLLocationManagerDelegate {
  let manager = CLLocationManager()
  var decided: ((Bool) -> Void)?
  func ask(_ done: @escaping (Bool) -> Void) {
    decided = done
    manager.delegate = self
    check()
  }
  func check() {
    switch manager.authorizationStatus {
    case .authorizedAlways, .authorized: decided?(true); decided = nil
    case .denied, .restricted: decided?(false); decided = nil
    default: manager.requestWhenInUseAuthorization()
    }
  }
  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { check() }
}

let asker = Asker()
asker.ask { granted in
  guard granted else { emit(["ok": false, "error": "no location access"]) }
  guard let interface = CWWiFiClient.shared().interface(), let ssid = interface.ssid(), !ssid.isEmpty else {
    emit(["ok": false, "error": "not on Wi-Fi"])
  }
  var result: [String: Any] = ["ok": true, "ssid": ssid]
  switch interface.wlanChannel()?.channelBand {
  case .band2GHz: result["band"] = "2.4"
  case .band5GHz: result["band"] = "5"
  case .band6GHz: result["band"] = "6"
  default: break
  }
  if wantPassword {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    task.arguments = ["find-generic-password", "-D", "AirPort network password", "-a", ssid, "-w"]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { emit(["ok": false, "error": "security did not start"]) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    let pass = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines) ?? ""
    if task.terminationStatus != 0 || pass.isEmpty { emit(["ok": false, "ssid": ssid, "error": "no password from the keychain"]) }
    result["pass"] = pass
  }
  emit(result)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 120) { emit(["ok": false, "error": "timed out"]) }
RunLoop.main.run()
