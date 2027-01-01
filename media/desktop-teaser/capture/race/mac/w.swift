// Prints the number and the place of voxl's window.
import AppKit
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], 0) as! [[String: Any]]
for w in list where (w[kCGWindowOwnerName as String] as? String)?.lowercased() == "voxl" && (w[kCGWindowLayer as String] as? Int) == 0 {
  print(w[kCGWindowNumber as String]!, w[kCGWindowBounds as String]!)
}
