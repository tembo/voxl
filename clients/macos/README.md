# voxl for macOS

A native Mac app for voxl: every machine is a tab, one keystroke away. Swift, AppKit and
SwiftUI, VideoToolbox and Metal; no web views and no dependencies. It needs macOS 15 and
speaks the same WebSocket protocol as the browser client, so any voxl server works.

```sh
./build.sh                     # makes "build/voxl.app" (built with Xcode 27; needs Swift 6)
open "build/voxl.app"
swift test                     # the app: launching it with and without a link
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
- The button on a tab, there while the pointer is over it, moves the machine to a window of
  its own, in full screen. Closing that window makes it a tab again, in its old place. The
  connection goes on through both: `Library` keeps the machine among the tabs and only notes
  that it's `expanded`. That note isn't saved, so the next launch has it as a tab.
- In full screen (⌃⌘F in any window) the desktop has the whole screen. Resting the pointer on
  the top edge for 0.4 seconds brings the title bar and the menu bar down over it
  (`BarReveal`). Passing over the edge, clicking on it or dragging to it is for the machine.
  macOS can only hold the menu bar back together with the Dock, so the Dock stays away too
  until the bar shows.
- **View → Sharpen Upscaled Video** (⌃⌘U) sharpens the picture when voxl enlarges it to
  fit the display. Sharpening is off by default. Voxl saves the setting per machine. At native
  size or smaller, the picture stays the same.
- Every open tab stays connected. Hidden ones send `v,0`, so they cost no video, and `v,1`
  when they're shown. So does a machine whose window is covered, minimised or in another
  space. Closing a tab disconnects; the machine stays in the switcher.
- The menu bar icon (`MenuBarIcon`, **View → Show in Menu Bar**) keeps voxl running after the
  last window closes. The tabs stay connected, without video. A machine that isn't open is
  asked for `/healthz` while the icon's menu is open, and at no other time: without a
  password, and never over a WebSocket, which would turn a Mac's display on. Without the icon,
  closing the last window quits.
- Each hello and each `v,1` starts a new `VideoStream`. The mouse and keyboard work once a
  picture of the current one is on screen. If the hello or that picture takes over 10
  seconds, the app reconnects. A hidden tab only waits for the hello.
- `r` (release all) lets go of every viewer's keys and buttons, so a tab only sends it while
  it holds some itself.
- While a machine has the keyboard, the app keeps ⌘1–9, ⌘T, ⌘K, ⌘Q, ⌘H, ⌘M, ⌃Tab, ⌃⇧Tab
  and ⌃⌘F. Everything else goes to the machine, including ⌘W, and ⌘K in a machine's own
  window, which has no switcher. On Linux and Windows machines the left ⌘ is Control and the
  right ⌘ is Super.
- With the stream focused, left ⌘V or Edit → Paste sends Mac text or an image to the
  remote clipboard and pastes it. Use left ⌘⇧V in Linux terminals. Control shortcuts use
  the remote clipboard directly. The app does not sync the Mac clipboard in the background.
- Machines started with `voxl --advertise` show up under "On This Network" in the switcher
  and the add sheet, and as buttons when no tab is open. Anyone on the network can announce
  a machine, so choosing one only fills in its address. That's an IP address, because voxl
  doesn't answer to its `.local` name; if it changes, the machine is listed as new.
- `voxl://host:port/?token=<password>` opens the add sheet filled in. It's voxl's sign-in link
  with another scheme, and pasting either into Address works too. For a saved machine, the
  password in it is ignored, and the app asks first unless it's the machine on screen.
  It asks in a window that's in front of you, also a machine's own.
  If a link launches the app, the saved tabs stay disconnected until you choose one. If it
  brings up a hidden window, the app avoids trying a lost connection there again, as far as
  it can tell in time that a link did it.
- Passwords are in the Keychain. If it can't be read, the app says so and doesn't connect.
  The machine list is in
  `~/Library/Application Support/Voxl/machines.json`.
- A self-signed certificate (`--tls`) is shown once, then pinned. If it changes, the app
  shows the old and new fingerprints and asks before it sends the password. It also asks
  before a password goes to an unencrypted address, even one that doesn't answer yet.
