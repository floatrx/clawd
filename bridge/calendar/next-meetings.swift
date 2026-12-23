// next-meetings: the Mac's upcoming meetings as JSON, for the knob's Meetings app (.work/plans/knob-next-meeting.md).
// Reads every calendar in Calendar.app through EventKit (Google, iCloud, Exchange — whatever the user added), so no
// token lives anywhere. macOS asks for Calendar access once, in the bundle's own name (see below).
//
//   next-meetings [--out <file>] [hours] → {"ok":true,"now":<ms>,"events":[{"title","start","end","calendar","url","id"}]}
//                                        → {"ok":false,"error":"no access"} when Calendar access is denied
// It lives in a tiny app bundle (Clawd Calendar.app, built by build.sh) started with `open -g`: Hammerspoon's own
// Info.plist has no calendar usage text, so macOS would not ask on its behalf; the bundle asks as itself, and
// writes the JSON to --out for the bridge to read.
// Events: from 15 min ago (a meeting already running still matters) to `hours` ahead (default 36), not all-day, not
// declined, sorted by start. `url`: the event's URL field, else the first meeting link in its location or notes.
import EventKit
import Foundation

var args = Array(CommandLine.arguments.dropFirst())
var outPath: String?
if let i = args.firstIndex(of: "--out"), i + 1 < args.count { outPath = args[i + 1]; args.removeSubrange(i...(i + 1)) }
let hours = Double(args.first ?? "") ?? 36
let store = EKEventStore()
let done = DispatchSemaphore(value: 0)
var granted = false

func emit(_ value: [String: Any]) {
  var data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
  data.append("\n".data(using: .utf8)!)
  if let outPath {  // atomically: the bridge never reads half a file
    try? data.write(to: URL(fileURLWithPath: outPath), options: .atomic)
  } else {
    FileHandle.standardOutput.write(data)
  }
}

if #available(macOS 14.0, *) {
  store.requestFullAccessToEvents { ok, _ in granted = ok; done.signal() }
} else {
  store.requestAccess(to: .event) { ok, _ in granted = ok; done.signal() }
}
_ = done.wait(timeout: .now() + 60)
guard granted else {
  emit(["ok": false, "error": "no access"])
  exit(0)
}

// Tests only (the knob's Meetings banner and bell): `--test-add <minutes>` adds a 15-minute "Clawd test" event that
// starts that far ahead in the default calendar and prints its id; `--test-remove <id>` deletes it again.
if let i = args.firstIndex(of: "--test-add"), i + 1 < args.count, let minutes = Double(args[i + 1]) {
  let event = EKEvent(eventStore: store)
  event.title = "Clawd test"
  event.startDate = Date().addingTimeInterval(minutes * 60)
  event.endDate = event.startDate.addingTimeInterval(15 * 60)
  event.calendar = store.defaultCalendarForNewEvents
  event.url = URL(string: "https://meet.google.com/clawd-test")
  do {
    try store.save(event, span: .thisEvent)
    emit(["ok": true, "added": event.calendarItemIdentifier])
  } catch {
    emit(["ok": false, "error": "\(error)"])
  }
  exit(0)
}
if let i = args.firstIndex(of: "--test-remove"), i + 1 < args.count {
  guard let event = store.calendarItem(withIdentifier: args[i + 1]) as? EKEvent, event.title == "Clawd test" else {
    emit(["ok": false, "error": "no such test event"])
    exit(0)
  }
  do {
    try store.remove(event, span: .thisEvent)
    emit(["ok": true, "removed": args[i + 1]])
  } catch {
    emit(["ok": false, "error": "\(error)"])
  }
  exit(0)
}

// Meeting links in free text: Zoom, Google Meet, Teams, Webex, Whereby, Jitsi.
let linkPattern = try! NSRegularExpression(
  pattern: #"https://(?:[\w-]+\.)?(?:zoom\.us/[jwms]/|meet\.google\.com/|teams\.microsoft\.com/l/meetup-join/|teams\.live\.com/meet/|[\w-]+\.webex\.com/|whereby\.com/|meet\.jit\.si/)[^\s<>"')]+"#)

func meetingLink(_ event: EKEvent) -> String? {
  if let url = event.url?.absoluteString, url.hasPrefix("http") { return url }
  for text in [event.location, event.notes].compactMap({ $0 }) {
    let range = NSRange(text.startIndex..., in: text)
    if let match = linkPattern.firstMatch(in: text, range: range), let r = Range(match.range, in: text) {
      return String(text[r])
    }
  }
  return nil
}

func declined(_ event: EKEvent) -> Bool {
  guard let me = event.attendees?.first(where: { $0.isCurrentUser }) else { return false }
  return me.participantStatus == .declined
}

let now = Date()
let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-15 * 60),
                                         end: now.addingTimeInterval(hours * 3600), calendars: nil)
let events = store.events(matching: predicate)
  .filter { !$0.isAllDay && !declined($0) && $0.endDate > now }
  .sorted { $0.startDate < $1.startDate }
  .prefix(12)
  .map { event -> [String: Any] in
    var row: [String: Any] = [
      "title": event.title ?? "",
      "start": Int(event.startDate.timeIntervalSince1970 * 1000),
      "end": Int(event.endDate.timeIntervalSince1970 * 1000),
      "calendar": event.calendar?.title ?? "",
      "id": event.calendarItemIdentifier,
    ]
    if let link = meetingLink(event) { row["url"] = link }
    return row
  }
emit(["ok": true, "now": Int(now.timeIntervalSince1970 * 1000), "events": Array(events)])
