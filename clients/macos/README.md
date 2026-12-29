# voxl Desktop for macOS

A native Mac app for voxl: every machine is a tab, one keystroke away. Swift, AppKit and
SwiftUI, VideoToolbox and Metal; no web views and no dependencies. It needs macOS 15 and
speaks the same WebSocket protocol as the browser client, so any voxl server works.

```sh
./build.sh                     # makes "build/voxl Desktop.app" (built with Xcode 27; needs Swift 6)
open "build/voxl Desktop.app"
cd VoxlKit && swift test       # on Linux this runs the protocol tests only
```

`Package.swift` also opens in Xcode. The default signature is ad hoc, so after a rebuild
macOS asks before the app may read passwords an earlier build saved. Set `SIGN_IDENTITY`
to a certificate of yours to avoid that.

## Layout

| Path                           |                                                                             |
| ------------------------------ | --------------------------------------------------------------------------- |
| `App/Sources/Voxl`             | the app: window, tabs, switcher, drawing and input                          |
| `VoxlKit/Sources/VoxlKit`      | connections, H.264 decoding, saved machines and passwords; no UI            |
| `VoxlKit/Sources/VoxlProtocol` | messages, commands, frame assembly and key mapping; plain Swift, also Linux |
| `VoxlKit/Tests/…/Fixtures`     | sessions recorded from voxl 0.4.1, for the decoder tests                    |

## Behaviour worth knowing

- The title bar is one row: the traffic lights, the switcher and the tabs, in a compact
  `NSToolbar`. AppKit's own tabs always take a second row, so `TabStrip` draws them again with
  the sizes and greys of the real ones. Everything else up there is the system's. The window
  is black, and the desktop sits in it with a thin margin and a hairline edge.
- The window keeps the shape of the selected machine's desktop, also while it's resized, so
  the margin stays thin. In full screen or tiled, a different shape leaves black beside it.
- Every open tab stays connected. Hidden ones send `v,0`, so they cost no video, and `v,1`
  when they're shown. Closing a tab disconnects; the machine stays in the switcher.
- While a machine has the keyboard, the app keeps ⌘1–9, ⌘T, ⌘K, ⌘Q, ⌘H, ⌘M, ⌃Tab, ⌃⇧Tab
  and ⌃⌘F. Everything else goes to the machine, including ⌘W. On Linux and Windows
  machines the left ⌘ is Control and the right ⌘ is Super.
- Passwords are in the Keychain. The machine list is in
  `~/Library/Application Support/Voxl/machines.json`.
- A self-signed certificate (`--tls`) is shown once, then pinned. If it changes, the app
  asks before it sends the password.
