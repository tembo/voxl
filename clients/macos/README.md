# voxl for macOS

A native Mac app for voxl: every machine is a tab, one keystroke away. Swift, AppKit and
SwiftUI, VideoToolbox and Metal; no web views and no dependencies. It needs macOS 15 and
speaks the same WebSocket protocol as the browser client, so any voxl server works.

```sh
./build.sh                     # makes "build/voxl.app" (built with Xcode 27; needs Swift 6)
open "build/voxl.app"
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

- The title bar is one row: the traffic lights, the switcher and the tabs. AppKit's own tabs
  always take a second row, so `TabStrip` draws them again with the sizes and greys of the
  real ones.
- The window has the same corner radius as the desktop in it, `MainWindow.cornerRadius`. A
  titled window can't change its radius, so this one is borderless and draws its own black
  shape. The shadow, the edge line and the traffic lights are still the system's.
- The window keeps the shape of the selected machine's desktop, also while it's resized, so
  the margin stays thin. In full screen or tiled, a different shape leaves black beside it.
- Every open tab stays connected. Hidden ones send `v,0`, so they cost no video, and `v,1`
  when they're shown. Closing a tab disconnects; the machine stays in the switcher.
- Each hello and each `v,1` starts a new `VideoStream`. The mouse and keyboard work once a
  picture of the current one is on screen. If the hello or that picture takes over 10
  seconds, the app reconnects. A hidden tab only waits for the hello.
- `r` (release all) lets go of every viewer's keys and buttons, so a tab only sends it while
  it holds some itself.
- While a machine has the keyboard, the app keeps ⌘1–9, ⌘T, ⌘K, ⌘Q, ⌘H, ⌘M, ⌃Tab, ⌃⇧Tab,
  ⌃⌘G and ⌃⌘F. Everything else goes to the machine, including ⌘W. On Linux and Windows
  machines the left ⌘ is Control and the right ⌘ is Super.
- With a compatible Linux server, press ⌃⌘G or choose View → Capture Mouse to capture
  relative mouse movements. A pointer outside the picture moves to its middle first.
  Escape or switching away releases the pointer. A brief message confirms capture and release.
- With the stream focused, left ⌘V or Edit → Paste sends Mac text or an image to the
  remote clipboard and pastes it. Use left ⌘⇧V in Linux terminals. Control shortcuts use
  the remote clipboard directly. The app does not sync the Mac clipboard in the background.
- Passwords are in the Keychain. If it can't be read, the app says so and doesn't connect.
  The machine list is in
  `~/Library/Application Support/Voxl/machines.json`.
- A self-signed certificate (`--tls`) is shown once, then pinned. If it changes, the app
  shows the old and new fingerprints and asks before it sends the password. It also asks
  before a password goes to an unencrypted address, even one that doesn't answer yet.

### Relative mouse input on Linux

The server advertises `relativePointer` when its X server has XTEST and it isn't
read-only. The Mac can then send `mr,dx,dy` instead of absolute coordinates. Both
deltas are signed 16-bit integers. Positive values move right and down. The server
injects relative XTEST motion by default.

A nested display viewer can receive unclipped movement directly by setting the
X11 property `_VOXL_RELATIVE_MOTION` (CARDINAL, format 32, value 1) on its focus
window. While focused, it receives a ClientMessage of that type with format 32.
Read the first two data words as signed deltas and forward each pair once.
Avoid sending absolute coordinates on clicks until ordinary pointer movement resumes.
