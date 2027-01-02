import AppKit
import CoreMedia
// tools wallpaper <png> | window | play <seconds until the film starts>
let a = CommandLine.arguments
func host() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
func now() -> Double { Date().timeIntervalSince1970 }
func mouse(_ t: CGEventType, _ x: Double, _ y: Double) { let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left)!; e.flags = []; if t != .mouseMoved { e.setIntegerValueField(.mouseEventClickState, value: 1) }; e.post(tap: .cghidEventTap) }
func press(_ k: CGKeyCode, _ f: CGEventFlags) { for d in [true, false] { let e = CGEvent(keyboardEventSource: nil, virtualKey: k, keyDown: d)!; e.flags = f; e.post(tap: .cghidEventTap) } }
switch a[1] {
case "wallpaper":
  _ = NSApplication.shared
  for s in NSScreen.screens { try! NSWorkspace.shared.setDesktopImageURL(URL(fileURLWithPath: a[2]), for: s) }
case "window":
  for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly], 0) as! [[String: Any]] where (w[kCGWindowOwnerName as String] as? String)?.lowercased() == "voxl" && (w[kCGWindowLayer as String] as? Int) == 0 { print(w[kCGWindowNumber as String]!, w[kCGWindowBounds as String]!) }
default:
  let t0 = now() + Double(a[2])!, codes: [Int: CGKeyCode] = [1: 18, 2: 19, 3: 20, 4: 21, 5: 23, 6: 22]
  try! String(t0).write(toFile: "start", atomically: true, encoding: .utf8)
  func wait(_ t: Double) { while now() < t0 + t { usleep(300) } }
  print("zero", host() + t0 - now())
  let icon = (Double(a[3])!, Double(a[4])!), to = (Double(a[5])!, Double(a[6])!), park = (1290.0, 560.0)
  // The file, from the Mac's desktop into the window.
  Thread.detachNewThread {
    mouse(.mouseMoved, park.0, park.1)
    wait(8.2); mouse(.mouseMoved, icon.0, icon.1); wait(8.5); mouse(.leftMouseDown, icon.0, icon.1); usleep(90000)
    let from = 8.7, until = 9.85
    while now() < t0 + until + 0.1 {
      let p = min(max((now() - t0 - from) / (until - from), 0), 1), q = p * p * p * (p * (6 * p - 15) + 10), arc = -40 * sin(.pi * q)
      mouse(.leftMouseDragged, icon.0 + (to.0 - icon.0) * q, icon.1 + (to.1 - icon.1) * q + arc); usleep(8000)
    }
    wait(10.0); mouse(.leftMouseUp, to.0, to.1)
    wait(10.25); mouse(.leftMouseDown, to.0, to.1); usleep(20000); mouse(.leftMouseUp, to.0, to.1)
    while now() < t0 + 10.95 { let p = min(max((now() - t0 - 10.45) / 0.45, 0), 1), q = p * p * (3 - 2 * p); mouse(.mouseMoved, to.0 + (park.0 - to.0) * q, to.1 + (park.1 - to.1) * q); usleep(8000) }
  }
  let json = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "r/plan.json"))) as! [String: Any]
  let plan = (json["switch"] as! [[Double]]).map { ($0[0], Int($0[1])) } + [(json["grid"] as! Double, 0)]
  for c: CGKeyCode in [55, 58, 56] { let e = CGEvent(keyboardEventSource: nil, virtualKey: c, keyDown: false)!; e.flags = []; e.post(tap: .cghidEventTap) }
  for (t, m) in plan { wait(t); print(t, m, host()); m == 0 ? press(42, [.maskCommand, .maskShift]) : press(codes[m]!, .maskCommand) }
  wait(14)
}
