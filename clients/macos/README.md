# voxl for macOS

A native Mac app for voxl: every machine is a tab, one keystroke away. Swift, AppKit and
SwiftUI, VideoToolbox and Metal; no web views and no dependencies. It needs macOS 15 and
speaks the same WebSocket protocol as the browser client, so any voxl server works.

```sh
./build.sh                     # makes "build/voxl.app" (built with Xcode 27; needs Swift 6)
open "build/voxl.app"
swift test --no-parallel       # the app's tests share its windows, so one at a time
cd VoxlKit && swift test       # on Linux this runs the protocol tests only
```

`Package.swift` also opens in Xcode. The default signature is ad hoc, so after a rebuild
macOS asks before the app may read passwords an earlier build saved. Set `SIGN_IDENTITY`
to a certificate of yours to avoid that. The same goes for the microphone: macOS asks again
after every ad-hoc build that changed.

## Layout

| Path                           |                                                                             |
| ------------------------------ | --------------------------------------------------------------------------- |
| `App/Sources/Voxl`             | the app: window, tabs, switcher, drawing, input and file transfers          |
| `VoxlKit/Sources/VoxlKit`      | connections, transfers, H.264 decoding, saved machines and passwords; no UI |
| `VoxlKit/Sources/VoxlProtocol` | messages, commands, frames, names, key mapping; plain Swift, also Linux     |
| `VoxlKit/Tests/…/Fixtures`     | sessions recorded from voxl 0.4.1, for the decoder tests                    |

## Behaviour worth knowing

- The title bar is one row: the traffic lights, the switcher and the tabs. AppKit's own tabs
  always take a second row, so `TabStrip` draws them again with the sizes of the real
  ones.
- **voxl → Settings…** (⌘,) has the appearance and the menu bar icon (`SettingsWindow`). It can't
  be the main window, so the menus still act on the machine behind it, and the keyboard goes
  back there when it closes.
- The appearance is Light, Dark or Match System. Light is the default. The choice is
  saved (`AppearanceSetting`) and applies to every open window at once. The menus in the menu
  bar follow the Mac, as macOS draws those.
- The app's own colours are in `Palette`, each with a light and a dark value, and some with a
  stronger one for Increase Contrast. A `CGColor` on a layer doesn't follow the appearance, so
  those are set in `updateLayer`.
- The appearance never changes the picture: its edge line is just outside it. A notice over it
  is solid, to be readable on any desktop.
- The window has the same corner radius as the desktop in it, `MainWindow.cornerRadius`. A
  titled window can't change its radius, so this one is borderless and draws its own
  shape. The shadow, the edge line and the traffic lights are still the system's.
- The window keeps the shape of the selected machine's desktop, also while it's resized, so
  the margin stays thin. Tiled, a different shape leaves the window's colour
  beside it, and in full screen black, in both appearances.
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
- **View → Show All Machines** (⇧⌘\) shows every saved machine as a tile over the window's
  content (`Overview`). A click or the arrow keys and Return go to one, Escape goes back.
  While it's open no machine gets any input, and what was held down there is let go of. With
  every window closed it opens the main one.
- The tiles' pictures come over the connections the open tabs already have. A machine that
  isn't open isn't contacted until it's chosen. A still desktop keeps its video on, as it
  sends nothing then. One that moves gets it for a moment every two seconds
  (`PreviewPacer`). It all stops when the overview closes or its window is covered. The last
  picture of a machine is only kept in memory. A preview that brings no picture is no reason
  to connect again: a new connection would turn a sleeping Mac's display on.
- The menu bar icon (`MenuBarIcon`, in the settings and **View → Show in Menu Bar**) keeps
  voxl running after the last window closes. The tabs stay connected, without video. A machine that isn't open is
  asked for `/healthz` while the icon's menu is open, and at no other time: without a
  password, and never over a WebSocket, which would turn a Mac's display on. Without the icon,
  closing the last window quits.
- While a tab waits for its picture, the one before stays up, for 0.4 seconds at most. The
  empty panel would flash in between.
- Each hello and each `v,1` starts a new `VideoStream`. The mouse and keyboard work once a
  picture of the current one is on screen. If the hello or that picture takes over 10
  seconds, the app reconnects. A hidden tab only waits for the hello.
- `r` (release all) lets go of every viewer's keys and buttons, so a tab only sends it while
  it holds some itself.
- While a machine has the keyboard, the app keeps ⌘1–9, ⌘T, ⌘K, ⌘Q, ⌘H, ⌘M, ⌘, (comma),
  ⌃Tab, ⌃⇧Tab, ⌃⌘F, ⌃⌘U, ⌃⌘L, ⌃⌘M and ⇧⌘\. Everything else goes to the machine, including
  ⌘W, and ⌘K in a machine's own window, which has no switcher. On Linux and Windows machines the left ⌘ is
  Control and the right ⌘ is Super.
- With the stream focused, left ⌘V or Edit → Paste sends Mac text or an image to the
  remote clipboard and pastes it. Use left ⌘⇧V in Linux terminals. Control shortcuts use
  the remote clipboard directly. The app does not read the Mac clipboard in the background.
- Text or PNG images copied on the remote desktop update the Mac clipboard only while that
  machine is focused (plus a one-second handoff window if you switch to another Mac app right
  after copying, as long as the Mac clipboard hasn't changed). Hidden tabs, unfocused
  windows and the live grid never touch the Mac clipboard.
- Files and folders dropped on a machine's picture are sent to it (`DropHost`, `Transfers`).
  On Linux/X11 the app under the pointer gets them, and a copy stays in the upload folder. On
  macOS and Windows, and for folders or more than 256 files, they are only saved in the upload
  folder. A notice says which it was. Links inside a folder are left out. A drag isn't
  accepted while the machine is offline or takes no uploads.
- **View → Show Files** (⌃⌘L) lists the upload folder of the machine in front (`FilesPanel`).
  Drag items out, or save them to Downloads with the button. Folders come as a zip. A name
  that's taken is kept: dragging out saves the new file next to it, the button asks first.
- Each transfer has a connection of its own, so it doesn't hold up the picture or the input.
  `MachineAccess` is the one place that gives it the password and checks the certificate, by
  the same rules as the main connection. It isn't URLSession, which can resume a TLS session
  without showing the certificate again.
- Names from a machine are cleaned (`LocalName`) before they reach the disk. A download is
  written to a temporary folder on the same disk, marked as quarantined, and only gets its
  name once it's whole. It's never opened. Closing the tab or quitting ends its transfers and
  deletes what they left.
- **Machine → Use Microphone** (⌃⌘M) sends this Mac's microphone to the machine in front, if
  its voxl runs with `--microphone-enabled` (see below). One machine has it at a time
  (`Microphone`). It stays on in another tab or app, and goes off when the machine
  disconnects, its tab closes, the Mac sleeps or another client takes it. Only the user turns
  it on: it isn't saved, and doesn't come back after a reconnect. A notice
  says when it goes on or off, and why if the user didn't do it.
- `MicrophoneCapture` sends 20 ms Opus packets and follows the default input device. It
  doesn't use Apple's voice processing, which turned other sound on the Mac down by 8 dB at
  its lowest setting. So there is no echo cancellation: use headphones for calls.
- Passwords are in the Keychain. If it can't be read, the app says so and doesn't connect.
  The machine list is in
  `~/Library/Application Support/Voxl/machines.json`.
- A self-signed certificate (`--tls`) is shown once, then pinned. If it changes, the app
  shows the old and new fingerprints and asks before it sends the password. It also asks
  before a password goes to an unencrypted address, even one that doesn't answer yet.

## The microphone on a Linux machine

voxl writes the sound to a FIFO. PipeWire or PulseAudio has to offer that FIFO to apps as a
microphone.

1. Add the microphone. On NixOS with PipeWire (`services.pipewire.pulse.enable = true`):

   ```nix
   services.pipewire.extraConfig.pipewire-pulse."50-voxl-microphone"."pulse.cmd" = [{
     cmd = "load-module";
     args = "module-pipe-source source_name=voxl_microphone file=/tmp/voxl-mic.fifo format=s16le rate=48000 channels=1 source_properties=device.description=voxl-microphone";
   }];
   ```

   On other systems with PipeWire, put this in
   `~/.config/pipewire/pipewire-pulse.conf.d/50-voxl-microphone.conf`:

   ```
   pulse.cmd = [
     { cmd = "load-module" args = "module-pipe-source source_name=voxl_microphone file=/tmp/voxl-mic.fifo format=s16le rate=48000 channels=1 source_properties=device.description=voxl-microphone" }
   ]
   ```

   With PulseAudio, put `load-module` and the same `args`, without quotes, on a line in
   `~/.config/pulse/default.pa`, after `.include /etc/pulse/default.pa`.

2. Log in again, or run `systemctl --user restart pipewire-pulse` (not tested).
3. Run voxl as the same user with `--microphone-enabled`. Its log says
   `microphone: writing to "/tmp/voxl-mic.fifo"`.
4. Choose `voxl-microphone` as the input in the app or in GNOME's sound settings (not tested),
   or run `pactl set-default-source voxl_microphone`.

Tested with PipeWire 1.6.6 and WirePlumber 0.5.14, with the file NixOS makes from step 1, but
not on a whole NixOS machine with GNOME. With PulseAudio 17 only that the microphone appears.
