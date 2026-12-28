# voxl Desktop: build plan

Status: plan, nothing implemented. December 2026, against `main` at `aaa3e6d` (voxl
0.4.1). Pull request states are as of 28 December 2026.

voxl Desktop is a native Swift app for macOS that connects to any number of machines
running the voxl server, shows each one's screen, and switches between them in one
keystroke. Think of a software KVM: one Mac keyboard, trackpad and clipboard, many
machines. No Electron, no web view.

It borrows its shape from [Rex](https://superlogical.com/rex), which does this for
terminals: a server on every machine, one native client, a sidebar across machines,
everything reachable from the keyboard.

[`native-client.md`](native-client.md) holds the background research: the
[wire protocol](native-client.md#12-the-protocol-as-the-code-has-it),
[decoding](native-client.md#13-decode-and-presentation),
[input](native-client.md#2-input-fidelity) and
[Retina sizing](native-client.md#3-retina-and-dynamic-resolution). This document is about
the app and what to build in which order. Where the two disagree, this one wins; the
[differences are listed](#where-this-differs-from-native-clientmd) at the end.

Numbers marked _(est.)_ are engineering estimates to confirm in the ticket that needs
them. Nothing here has been measured on the app, because it doesn't exist yet.

## Contents

1. [Scope of v1](#1-scope-of-v1)
2. [UX spec](#2-ux-spec)
3. [Scaling to N machines](#3-scaling-to-n-machines)
4. [Architecture and code layout](#4-architecture-and-code-layout)
5. [Server changes](#5-server-changes)
6. [Milestones and tickets](#6-milestones-and-tickets)
7. [Testing](#7-testing)
8. [Risks and open decisions](#8-risks-and-open-decisions)

---

## 1. Scope of v1

### What v1 does

| Area      | v1                                                                                                                                                                                                |
| --------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Machines  | Add, rename, reorder and remove any number. Add by address or sign-in link, from the local network (Bonjour), or from the tailnet (Tailscale). No limit in the code; designed and tested up to 30 |
| Seeing    | A live thumbnail and status for every machine. The focused machine as a full-rate stream, decoded in hardware                                                                                     |
| Switching | One keystroke (⌃⌥1–9), one click, back to the previous machine (⌃⌥Tab), type to find (⌃⌥K), or an overview grid (⌃⌥G)                                                                             |
| Input     | Keyboard including ⌘Tab, ⌘Space and other system shortcuts, pointer, smooth scrolling, input methods, modifier mapping per remote OS                                                              |
| Clipboard | Text and images, both ways, with the focused machine only                                                                                                                                         |
| Audio     | The focused machine's sound                                                                                                                                                                       |
| Windows   | One main window; any machine in its own window, in native full screen, or pinned to a chosen monitor and restored there at launch                                                                 |
| Sizing    | Fit, or resize the remote desktop to match the window where the server allows it                                                                                                                  |
| Security  | Certificate pinning, secrets in the Keychain, pairing with a one-time link                                                                                                                        |
| Shipping  | Signed, notarized DMG with Sparkle updates                                                                                                                                                        |

It works with an unmodified voxl 0.4.1. The [server changes](#5-server-changes) make it
cheaper with many machines and nicer to set up, and the app detects each one.

### What v1 doesn't do

- **No file transfer and no microphone.** "Open in Browser" on every machine opens
  voxl's web client, which has both. First candidates for v1.1.
- **No live video in thumbnails or the overview.** They are still pictures, refreshed on
  change.
- **No several machines tiled in one window.** Use separate windows.
- **No edge crossing** onto a machine's own monitor (as Universal Control does it).
- **No waking of sleeping machines** (Wake-on-LAN), no starting voxl over SSH, no
  installing voxl on a machine.
- **No recording, no display picker for remote Macs, no accounts, no syncing of the
  machine list between Macs, no telemetry.**
- **No iOS, Windows or Linux app, no App Store build, no Intel build.**
- **No server work** beyond [section 5](#5-server-changes). Wayland, the Raspberry Pi and
  hardware encoding are covered in
  [`native-client.md` section 6](native-client.md#6-server-gaps-for-this-setup).

---

## 2. UX spec

### 2.1 Two ideas behind everything

1. **Exactly one machine has the keyboard, or this Mac does.** The focused machine is the
   one in the key window. The app always shows which it is.
2. **Capture is explicit and visible.** While a machine has the keyboard, every key goes
   to it except the app's ⌃⌥ chords. Clicking a stream or switching to a machine starts
   capture. ⌃⌥0 gives the keyboard back to this Mac.

### 2.2 Keyboard shortcuts

⌘ shortcuts belong to the remote while it has the keyboard, so every action needs a chord
the remote never sees. ⌃⌥ is that prefix. The ⌘ versions work when this Mac has the
keyboard.

| Action                       | Always  | When this Mac has the keyboard |
| ---------------------------- | ------- | ------------------------------ |
| Machine 1–9 (sidebar order)  | ⌃⌥1–⌃⌥9 | ⌘1–⌘9                          |
| Previous machine, then cycle | ⌃⌥Tab   | same                           |
| Switcher (find by name)      | ⌃⌥K     | ⌘K                             |
| Overview grid                | ⌃⌥G     | ⌘⇧O                            |
| Keyboard back to this Mac    | ⌃⌥0     | n/a                            |
| Full screen on this display  | ⌃⌥F     | ⌃⌘F                            |
| Open in its own window       | ⌃⌥O     | ⌘↩                             |
| Show or hide the sidebar     | ⌃⌥S     | ⌃⌘S                            |
| Add a machine                | n/a     | ⌘N                             |
| Reconnect                    | n/a     | ⌘R                             |
| Settings                     | n/a     | ⌘,                             |

- **⌃⌥1–9 and ⌃⌥0 also work from other apps.** They are registered with
  `RegisterEventHotKey`, which needs no permission. The other chords only apply while
  voxl Desktop is frontmost, because window managers such as Rectangle use ⌃⌥ with
  letters and arrows.
- **⌃⌥Tab works like ⌘Tab.** Tap it to flip between the last two machines. Hold ⌃⌥ and
  press Tab repeatedly to walk a strip of thumbnails in most-recently-used order;
  releasing ⌃⌥ picks one.
- **The prefix is configurable.** VoiceOver uses ⌃⌥ as its own modifier, so when
  `NSWorkspace.shared.isVoiceOverEnabled` is true the prefix defaults to ⌃⌥⌘.
- **More than nine machines:** the first nine rows in the sidebar own the numbers. Drag to
  reorder. The rest are reached with ⌃⌥K, ⌃⌥G or ⌃⌥Tab.

### 2.3 Main window

```
┌─────────────────────────────────────────────────────────────────────────────┐
│ ● ● ●  [▯]   Framework                 ⌨ Framework   ▦   ⧉   ⤢              │
├───────────────────────┬─────────────────────────────────────────────────────┤
│ ┌───────────────────┐ │                                                     │
│ │    (thumbnail)    │ │                                                     │
│ └───────────────────┘ │                                                     │
│ ● Framework       ⌃⌥1 │                                                     │
│ ┌───────────────────┐ │                                                     │
│ │    (thumbnail)    │ │              focused machine's stream               │
│ └───────────────────┘ │                                                     │
│ ● Raspberry Pi    ⌃⌥2 │                                                     │
│ ┌───────────────────┐ │                                                     │
│ │  (dimmed, 2h ago) │ │                                                     │
│ └───────────────────┘ │                                                     │
│ ○ Build box       ⌃⌥3 │                                                     │
│   Not answering       │                                                     │
├───────────────────────┤                                                     │
│ ＋ Add Machine        │                                                     │
└───────────────────────┴─────────────────────────────────────────────────────┘
```

**Window.** Minimum 800×500 pt, opens at 1280×800, unified toolbar, state restored at
launch.

**Toolbar**, left to right:

- Sidebar toggle.
- Machine name. Clicking it opens the switcher.
- The keyboard pill: "⌨ Framework" in the accent colour while capturing, "⌨ This Mac" in
  grey otherwise. Clicking it toggles capture. It shows a warning when macOS's Secure
  Input stops the app from seeing keys.
- Overview, own window, full screen.

**Sidebar.** 232 pt wide (200–360), collapsible, standard sidebar material.

- **A row** is a 16:10 thumbnail with 6 pt corners, then the status dot, the name and its
  shortcut. A second line appears only when something is wrong.
- **Selection** uses the standard sidebar highlight. The machine with the keyboard also
  gets a 2 pt accent ring around its thumbnail.
- **Compact rows** (a setting, and automatic from 13 machines) drop the thumbnail to
  48×30 pt beside the name.
- **Click** switches and gives the machine the keyboard. **Double-click** opens it in its
  own window. **Drag** reorders. **Return** on a selected row renames it.
- **Context menu:** Open in New Window, Full Screen On ▸ (displays by name), Disconnect,
  Rename, Edit…, Open in Browser, Copy Address, Remove….
- **Hover** shows a popover with address, OS, resolution, round-trip time, fps and
  bitrate. Those figures stay out of the row.

**Stream area.** The desktop is fitted and centred on black. The remote's cursor is drawn
as the Mac's own cursor, so it moves without delay. Files dropped on it are refused in
v1.

**Empty selection:** "Pick a machine" with the three most recent as buttons.

### 2.4 Switcher (⌃⌥K)

A floating panel, 640 pt wide, centred in the upper third of the active display, above
full-screen windows.

- A search field, then up to eight rows: small thumbnail, name, status, shortcut.
- With an empty query, rows are in most-recently-used order and the previous machine is
  selected. ⌃⌥K then ↩ therefore flips back.
- Matching is a case-insensitive subsequence over name, host and OS, with prefix and
  word-start matches first.
- **↩** switches. **⌘↩** opens in a new window. **⌥↩** goes full screen on the display the
  panel is on. **⎋** closes and gives the keyboard back to whoever had it.
- Typing text that parses as an address or a voxl link adds a last row, "Add
  192.168.1.20…".
- Highlighting a row for 150 ms preconnects to it (see [3.3](#33-switch-latency)).

### 2.5 Overview (⌃⌥G)

A full-window grid of every machine, in the spirit of Mission Control. It covers the main
window, or the display when the app is full screen.

- Tiles are 16:10, between 220 and 480 pt wide, sized so that everything fits without
  scrolling up to about 20 machines; then it scrolls.
- Each tile has a thumbnail, status dot, name and shortcut. Offline machines are dimmed
  and come last.
- Arrow keys move, ↩ or a click switches, typing filters, ⎋ closes.
- The chosen tile zooms to the stream's place in 180 ms. With Reduce Motion it
  cross-fades.
- Thumbnails refresh at most once a second while the overview is open, and only when
  the screen changed.

### 2.6 Own window, full screen, specific monitor

- **A machine is shown in one place.** If it already has its own window, selecting it
  anywhere raises that window. The sidebar marks it with ⧉.
- **Own window:** opens at the remote's aspect ratio on the current display. Closing it
  sends the machine back to the main window.
- **Native full screen** (green button, ⌃⌥F): its own Space, as in any Mac app.
- **Pinned to a display** (Full Screen On ▸ _Display_): a borderless window covering that
  monitor, menu bar included, with no Space animation. It stays when another app is
  active and comes back at launch.
  - Displays are remembered by `CGDisplayCreateUUIDFromDisplayID`, not by position.
  - When the display is unplugged, the machine returns to the main window. It goes back
    when the display returns.
  - On a MacBook's own panel, the picture stays clear of the notch.
- In both full-screen kinds, holding the pointer at the top edge for 400 ms reveals the
  toolbar.

"Pi on the left monitor, Framework on the right, macOS on the laptop" is two pinned
machines.

### 2.7 Connection states

The app can't always know why a machine is silent, so the wording states only what was
observed. The last picture stays on screen, blurred and dimmed, under each message.

| State               | How it's detected                                   | Dot             | What the stream area shows                                                                                                | Action                    |
| ------------------- | --------------------------------------------------- | --------------- | ------------------------------------------------------------------------------------------------------------------------- | ------------------------- |
| Live                | Frames shown, or nothing changed and pings arrive   | green           | The stream                                                                                                                |                           |
| Available           | In the background, answering                        | green           | n/a                                                                                                                       |                           |
| Connecting          | No frame yet                                        | yellow, pulsing | Last thumbnail. After 1 s, "Connecting to _name_…"                                                                        | Cancel                    |
| Reconnecting        | The socket dropped while in use                     | yellow          | "Reconnecting…", tried at 0.25, 0.5, 1, 2, 4, then every 5 s                                                              | Try Now                   |
| voxl isn't running  | Connection refused, or a proxy answers with 502–504 | grey            | "_name_ is on, but voxl isn't running." With the command to start it                                                      | Try Now, Copy Command     |
| Asleep or offline   | Connection attempts time out                        | hollow          | "_name_ isn't answering. It may be asleep or offline. Last seen 14:02." Tailscale's own "offline" is used when it says so | Try Now, Edit Address     |
| This Mac is offline | `NWPathMonitor`                                     | hollow, all     | "This Mac isn't connected to a network."                                                                                  |                           |
| Needs pairing       | Added from discovery with no secret stored          | blue            | "Pair with _name_": run `voxl pair` there and paste the link, or enter the password                                       | Pair, Use Password        |
| Wrong password      | HTTP 401                                            | orange          | "_name_ didn't accept the password." If the server makes a new one at each start, that's explained here                   | Password field, Connect   |
| Access revoked      | 401 with a device token                             | orange          | "_name_ no longer accepts this Mac."                                                                                      | Pair Again                |
| Certificate changed | The pin doesn't match                               | red             | "_name_ is showing a different certificate." Both fingerprints. Never retried automatically                               | Cancel, Trust New…        |
| Name refused        | HTTP 403 for the `Host` (`access.rs`)               | orange          | The server's own message, which names the `--allowed-hosts` flag to add                                                   | Use IP Address, Copy Flag |
| Older server        | A missing capability                                | n/a             | Nothing blocks. A note in the hover popover                                                                               |                           |

`/ws` failing its handshake doesn't reliably expose the HTTP status through
Network.framework, so after a failed handshake the app makes one authenticated
`GET /stats` and classifies the machine by that answer.

### 2.8 First run and adding a machine

**First run** is the main window with no sidebar and one centred column:

1. "Your machines, one keystroke away."
2. **On this network** and **On your tailnet**, filling in as machines are found, each
   with a Connect button. Bonjour browsing starts when the user clicks "Look on this
   network", so macOS's Local Network prompt appears after a reason for it.
3. **Add by address…**
4. **Set up a machine:** tabs for Linux, macOS and Windows with a copyable command, for
   example `VOXL_PASSWORD=… voxl --addr=0.0.0.0 --tls --enable-resize`.

**The Add sheet** has one field that takes an IP address, a host name, a URL, a voxl
sign-in link (`…?token=…`) or a pairing link. The app tries `https` on 6901, 6443 and 443
and then plain `http` on 6901, and shows what it found. For a self-signed certificate it
shows the fingerprint before asking for a password, because the password must not go to
an unconfirmed server. The name defaults to the server's own name.

**Accessibility permission** is asked for the first time a machine takes the keyboard,
in a sheet that says what it's for: "To send ⌘Tab and ⌘Space to _name_, allow voxl
Desktop in Accessibility." "Not now" is fine: all else works, and the keyboard pill
offers it again.

### 2.9 Menu bar

- **App menus:** standard, plus **Machine** (the actions in 2.2, and the machines with
  their shortcuts) and **View** (Overview, Sidebar, Fit, Match Window, Actual Size).
  Items show their ⌃⌥ shortcut while a remote has the keyboard.
- **Menu bar extra** (on by default, can be hidden): a small icon that is filled while a
  remote has the keyboard. Its menu lists machines with status and shortcuts, then
  "Keyboard to This Mac", "Overview" and "Settings…".
- Closing the last window leaves the app running. With no window visible, all video
  stops.

### 2.10 Settings

| Tab         | Contents                                                                                                                                                        |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| General     | Open at login, menu bar extra, sidebar row size, update checks                                                                                                  |
| Keyboard    | Shortcut prefix and each shortcut, Accessibility status, default mapping for Linux and Windows ([profiles](native-client.md#24-modifier-mapping-per-target-os)) |
| Display     | Default sizing (Fit or Match Window), restore pinned displays at launch                                                                                         |
| Clipboard   | Share clipboard (both ways, to remote only, from remote only, off), share images, audio follows focus                                                           |
| Performance | Machines kept warm (0–5, default 3), pause video on battery when not focused, thumbnails (on, on power only, off)                                               |

**Per machine** (Edit…): name, addresses, password or pairing, trusted certificate,
keyboard mapping, input method (this Mac's or the remote's), sizing, maximum pixels, sound
on or off, "keep warm" and "don't show thumbnails".

---

## 3. Scaling to N machines

### 3.1 Four tiers

Every machine is in exactly one tier. A supervisor moves it.

| Tier    | Who                             | Connection                       | Video             | Server cost                                            |
| ------- | ------------------------------- | -------------------------------- | ----------------- | ------------------------------------------------------ |
| Live    | Visible in a window             | WebSocket                        | `v,1`, full rate  | Normal                                                 |
| Warm    | The last 3 used, for 10 minutes | WebSocket                        | `v,1` with `fr,5` | At most 5 captures and encodes a second; none if still |
| Idle    | Everyone else that answers      | One HTTP long-poll, no WebSocket | None              | About zero: `capture_loop` only notes damage           |
| Offline | Not answering                   | A probe every 15 s, up to 60 s   | None              | None                                                   |

**Why idle machines have no WebSocket.** `native-client.md` proposed an open socket with
`v,0`. Reading the server changes that:

- `handle_socket` calls `wake_display()` on every connection to a Mac server. Holding or
  reconnecting sockets in the background would turn on sleeping Macs' screens.
- The server sends clipboard text, clipboard images and cursor images to every socket,
  whether or not video is on (`Hub::broadcast`). Twenty background sockets would deliver
  twenty machines' clipboards.
- It pings each socket every 500 ms. Twenty machines mean 40 wakeups a second on the Mac
  for nothing.
- Opening the socket on demand costs about three round trips, a few milliseconds on a
  LAN.

For the same reason, a warm machine whose socket drops is moved to idle, not reconnected.

**Without `fr`** (a server before [S3](#5-server-changes)) a warm machine would encode at
full rate. The app then keeps only the previous machine warm, for 60 seconds.
Delaying acks to slow a server down isn't an option: voxl reads that as congestion,
lowers the bitrate and, after 4 seconds, resets the client.

### 3.2 Thumbnails that follow change

For each idle machine, while a thumbnail of it is on screen:

1. `GET /wait?change&since=<seq>&timeout=25000`. It returns at the next change. A timeout
   means "still there, nothing changed".
2. Wait until the machine's turn (limits below).
3. `GET /screenshot?max=480&format=jpeg`, keep `X-Voxl-Seq` for the next `/wait`.

Limits, enforced by one scheduler for the whole app:

|                       | With small thumbnails (S2) | With today's full-size PNG        |
| --------------------- | -------------------------- | --------------------------------- |
| Per machine, sidebar  | One per 5 s                | One per 30 s                      |
| Per machine, overview | One per 1 s                | One per 10 s                      |
| All machines together | 4 per second               | 1 per 2 s, one download at a time |
| Typical size          | 15–40 KB _(est.)_          | 1–5 MB at 2560×1600 _(est.)_      |

- **When no thumbnail is visible** (sidebar hidden, window covered), the loop stops and a
  `GET /healthz` every 60 s keeps the status honest. This also matters for the Wayland
  backend in #139, which keeps the compositor's stream running while a `/wait` is open.
- **Live and warm machines** make their thumbnail from the last decoded frame, with no
  request.
- **Thumbnails are cached on disk** so the sidebar is filled at launch. They show the
  contents of someone's screen, so the cache is readable by the user only, is deleted with
  the machine, and can be turned off per machine.

### 3.3 Switch latency

Measured from the key press to the frame being shown.

| From     | Something useful on screen                                      | Live picture, LAN, 2560×1600 x86 server        |
| -------- | --------------------------------------------------------------- | ---------------------------------------------- |
| Warm     | The last decoded frame, at most 200 ms old, at the next refresh | **50 ms** p95                                  |
| Idle     | The last thumbnail, enlarged and blurred, at the next refresh   | **150 ms** p50, **300 ms** p95                 |
| Any, far | As above                                                        | Add about 4 round trips from idle, 1 from warm |

Where the time goes from idle _(est.)_: three round trips and TLS (10–20 ms), capture and
keyframe (20–40), transfer (5 on gigabit, 25–50 on Wi-Fi), creating a decoder and decoding
(10–30), display (up to 16).

How it's reached:

- **The switch is one transaction** on the main actor: release keys on the old machine
  (`r`), move focus, show the placeholder, promote the new machine, then demote the old.
  The old machine is never waited for.
- **Order matters on the wire.** On connect the app sends `sz` (if it resizes), then
  `fr,0` (if supported), then `v,1`, without waiting for `hello`. Sending `sz` after `v,1`
  would make the server encode a keyframe, throw it away and rebuild the pipeline for the
  new size.
- **Preconnect.** Highlighting a machine in the switcher, the overview or the ⌃⌥Tab strip
  for 150 ms opens its socket without video. Remote Macs are skipped until
  [S8](#5-server-changes), because a connection turns their screen on.
- **Input during a switch:** keys go to the new machine at once. Clicks are ignored until
  its first live frame, since a thumbnail can be out of date.
- **The first keyframe from idle can look soft for a moment.** The server starts each
  session at an 8 Mbit/s cap (`START_KBPS`) and sharpens afterwards. That's expected.

### 3.4 Budgets

Targets on an M1 or later, checked in [D26](#milestone-3-a-daily-driver-27-days).

| Per machine | Memory _(est.)_                                                     | CPU (one core = 100%)            | Network                          |
| ----------- | ------------------------------------------------------------------- | -------------------------------- | -------------------------------- |
| Live        | 90 MB at 2560×1600, 175 MB at 4K (decoder buffers plus 3 drawables) | ≤ 15% at 60 fps, ≤ 1% when still | Up to the server's `--max-kbps`  |
| Warm        | 40 MB at 2560×1600                                                  | ≤ 2%, about 0 when still         | A few hundred kbit/s when busy   |
| Idle        | ≤ 3 MB                                                              | ≤ 0.2%                           | ≤ 100 kbit/s busy, about 0 still |
| Offline     | ≤ 1 MB                                                              | about 0                          | A probe a minute                 |

**Battery and visibility rules:**

- A covered or minimised window stops counting as visible after 5 s, and its machine
  becomes warm, then idle.
- On battery, one machine is kept warm instead of three. In Low Power Mode, none, and
  thumbnails stop.
- When the Mac sleeps, every socket is closed. On wake, visible machines reconnect first
  and the rest are probed over the next 10 s, so 20 connections don't start at once.

### 3.5 What happens with 1, 3, 10 and 20+ machines

| Machines | Live                       | Warm | Idle     | App memory target | What the user notices                                                                                                                  |
| -------- | -------------------------- | ---- | -------- | ----------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| 1        | 1                          | 0    | 0        | 200 MB            | The sidebar starts collapsed. It's a plain remote desktop app                                                                          |
| 3        | 1 (or 3 on three monitors) | 2    | 0        | 280 MB            | Every switch is a warm one                                                                                                             |
| 10       | 1–2                        | 3    | 5–6      | 350 MB            | Shortcuts cover nine. Older machines take the idle path                                                                                |
| 20+      | 1–2                        | 3    | the rest | 400 MB            | Compact rows, switcher and overview. Busy thumbnails share 4 refreshes a second, so with 20 busy machines each updates about every 5 s |

**Several live at once.** Only visible windows are live. Up to four run at full rate.
From the fifth, all but the focused one are capped with `fr,30`. Four is a starting
point; D26 measures where decoding actually becomes the limit.

---

## 4. Architecture and code layout

### 4.1 Layout

```
clients/macos/
  Voxl.xcodeproj              App target, UI test target (folder-synchronised groups)
  App/
    AppDelegate.swift         Lifecycle, menus, restoration
    Windows/                  MainWindowController, MachineWindowController, DisplayPinning
    Stream/                   StreamView (NSView), StreamRenderer (Metal), Shaders.metal, Cursor
    Input/                    KeyCapture, HotKeys, KeyTranslator, TextInput (input methods)
    Views/                    SwiftUI: Sidebar, Switcher, Overview, AddMachine, Settings, StateOverlay
    AppModel.swift            @MainActor @Observable state the views read
  VoxlKit/                    Local Swift package, no UI
    Sources/VoxlProtocol/     Pure Swift, also builds on Linux: messages, frame assembler,
                              keysyms, modifier profiles, tier policy, thumbnail scheduler
    Sources/VoxlKit/          Apple frameworks: MachineConnection, H264Decoder, AudioPlayer,
                              IdleWatcher, Discovery, MachineStore, Secrets, ClipboardBridge
    Sources/voxl-bench/       Command-line tool: record, replay, measure
    Tests/                    VoxlProtocolTests, VoxlKitTests, IntegrationTests, Fixtures/
  Packaging/                  Entitlements, export options, DMG and appcast scripts
```

- **An Xcode project for the app, a package for the rest.** Signing, entitlements, UI
  tests and Sparkle need an app target. Everything testable without a window lives in the
  package.
- **Two libraries in the package.** Network.framework and VideoToolbox don't exist on
  Linux, where CI has a real voxl server. Splitting out `VoxlProtocol` is what makes an
  integration test against real voxl possible ([section 7](#7-testing)).

### 4.2 SwiftUI or AppKit

| Surface                                             | Choice                             | Why                                                                                         |
| --------------------------------------------------- | ---------------------------------- | ------------------------------------------------------------------------------------------- |
| Windows, split view, full screen, pinning           | AppKit                             | Borderless windows on a chosen display, first-responder control, restoration                |
| Stream view                                         | AppKit (`NSView` + `CAMetalLayer`) | Raw events, `NSTextInputClient`, a display link per screen                                  |
| Switcher panel                                      | AppKit `NSPanel` hosting SwiftUI   | Must float over full-screen Spaces without activating the app oddly                         |
| Main menu, menu bar extra                           | AppKit                             | Menu items change with capture state                                                        |
| Sidebar, overview, sheets, state overlays, settings | SwiftUI                            | Lists, forms and drag to reorder, with little code. Thumbnails are layer contents, not live |

### 4.3 Concurrency

- **`MachineConnection` is an actor, one per machine.** It owns the socket, the protocol
  state, the decoder and the frame assembler. Its executor is a `DispatchSerialQueue`
  that Network.framework also calls back on, so a video message reaches the decoder
  without switching threads.
- **`MachineSupervisor` is an actor** that holds the tier of each machine. It gets events
  (visible, focused, battery, network, sleep) and gives orders. The rules themselves are
  a pure function in `VoxlProtocol`: state in, list of tier changes out. That's what the
  unit tests cover.
- **`AppModel` is on the main actor** and is all the views see. Connections publish state
  to it as an `AsyncStream` of small values, at most 4 a second for statistics.
- **Frames never touch the main actor.** A finished frame goes from the decoder to the
  renderer through a one-slot mailbox (`Mutex<CVPixelBuffer?>`): newest wins.
- **Key events** go straight from the event tap or view to the connection, in order, as
  one stream.
- Swift 6 language mode with complete concurrency checking from the first commit.

### 4.4 Video pipeline

```
NWConnection (WebSocket, TLS with pin)
  → parse the 16-byte header
  → Annex B to AVCC
  → VTDecompressionSession (one per stripe)
  → FrameAssembler (all stripes of a frame present?) → send a,<id>
  → one-slot mailbox
  → Metal: NV12 textures from the IOSurface → RGB, scaled → CAMetalLayer
```

**Why VideoToolbox and Metal** rather than `AVSampleBufferDisplayLayer`: voxl's rate
control depends on acks sent when a frame has been decoded, and the display layer has no
callback for that. Metal also gives exact 1:1 pixels for sharp text, thumbnails from the
same texture and the blurred placeholder. The full comparison is in
[`native-client.md` 1.3](native-client.md#13-decode-and-presentation).

Rules that are easy to get wrong:

- **Ack after decoding all parts of a frame,** including frames that are never shown
  because a newer one replaced them. Not on receipt, not at display.
- **After `hello`, reset everything:** decoders, assembler, size. A `hello` arrives on
  connect and after every resize.
- **Drop delta frames until a keyframe,** and ask with `kf` at most every 500 ms.
- **Colour:** read the matrix from the decoded buffer. x264 streams and the VideoToolbox
  encoder in #114 use BT.601; NVENC in #134 uses BT.709.
- **Draw when a frame arrives,** not on a timer. A display link runs only during resizing
  and animations. A still screen costs no GPU work.
- **`ping.s` and unknown JSON fields:** echo `s` exactly as received, and ignore fields and
  messages the app doesn't know. #154 adds a `reason` to `close`.
- **After `close`, reconnect with backoff,** not at once.

### 4.5 Connecting

- **One URL per route.** A machine has several addresses (LAN, Tailscale, name). The app
  starts with the last one that worked and tries the next every 250 ms until one passes
  the certificate check.
- **IP addresses are preferred.** `access.rs` answers for IP addresses and `localhost`,
  and refuses other names unless `--allowed-hosts` lists them. Bonjour results are
  resolved to an address first. IPv6 link-local addresses are skipped: their `%en0` suffix
  isn't a valid IP address to the server.
- **Trust.** A publicly trusted certificate (`tailscale serve`, a proxy) is checked by the
  system. A self-signed one is pinned by the SHA-256 of the certificate, the format #121
  uses and `openssl x509 -fingerprint -sha256` prints.
- **Secrets go in `Authorization: Bearer`,** never in a URL.
- **Plain HTTP** is allowed without a warning to this Mac and to addresses Tailscale lists
  as peers, which are already encrypted. Anywhere else the app warns and needs an explicit
  "Send password unencrypted".
- **App Transport Security** doesn't distinguish these cases for `URLSession`, so
  Info.plist allows arbitrary loads and `VoxlKit` enforces the rules above in one place.

### 4.6 Input, clipboard, audio

The rules for keys, modifiers, input methods and scrolling are in
[`native-client.md` section 2](native-client.md#2-input-fidelity) and stand. Added here:

- **Event tap on its own thread.** #121 runs it on the main run loop, where a slow main
  thread delays every key on the Mac and makes macOS disable the tap. The tap's decision
  (is a remote focused, is this one of our chords) reads a small locked struct.
- **Clipboard is shared with the focused machine only.** `clip` messages from a warm
  machine are ignored.
  - **On focus,** the Mac's text is sent if it changed since that machine last got it.
    Items marked `org.nspasteboard.ConcealedType` (password managers) are not.
  - **On ⌘V,** whatever is on the clipboard is sent first, including images and concealed
    items, then the key.
  - Newer macOS versions may ask before an app reads the clipboard; onboarding explains
    it.
- **Audio** is on (`au,1`) for the focused machine and off elsewhere, with a 30 ms fade on
  a switch.
- **Sizing.** Fit is the default for remote Macs and Windows PCs, where resizing changes
  the real display mode. Match Window is the default for Linux when `hello.resize` is
  present. Requests are sent as `sz,w,h,1`: today's server ignores the extra field, and
  with #152 it marks the window that sizes the desktop.

### 4.7 Persistence

- **Machine list:** `~/Library/Application Support/Voxl/machines.json`, with a schema
  version, written atomically, the previous version kept as a backup. Per machine: a local
  UUID, name, position, addresses, server ID, certificate fingerprint, last `hello`, and
  its settings.
- **Secrets:** the login Keychain, one item per machine, keyed by the local UUID. No
  secret is ever written to the JSON or the logs.
- **Preferences:** `UserDefaults`. **Thumbnails:** the caches folder.

**Recognising a machine.** With [S1](#5-server-changes), a server is identified by its
`id` plus `instance`. The `id` alone isn't enough: voxl keeps its files in one directory
per user, so two voxl servers on one machine (two X displays, two ports) share it. Cloned
VMs share it too. The app therefore uses the ID to suggest "this is _Framework_ at a new
address", and never merges two entries that both answer.

### 4.8 What to take from PR #121

[#121](https://github.com/tembo/voxl/pull/121) is a WKWebView viewer: about 3,200 lines of
Swift in `clients/macos`, mergeable, in daily use by its author.

| File in #121                                    | Use                                                                                                                                                               |
| ----------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `KeyCapture.swift`                              | Adapt. Keep the tap, the re-posting trick and the re-enable logic. Replace its ties to `ViewerWindowController` and the web view, and move it off the main thread |
| `Discovery.swift`                               | Take nearly as is: Tailscale CLI, ports 6443, 443 and 6901, the `/healthz` + `/worker.js` probe                                                                   |
| `Connection.swift`                              | Take `normalize`, `split(link:)` and `Keychain`. Replace the store, which has one URL per machine and lives in `UserDefaults`                                     |
| `Health.swift`, `Thumbnails.swift`              | Take the error classification, fingerprinting and `PinnedTrust`. The fetching is replaced by the scheduler                                                        |
| `ViewerChrome.swift`                            | Reuse the wording and overlay design                                                                                                                              |
| `SelfTest.swift`                                | Reuse the idea: check that ⌘W, ⌘Space and ⌘Tab arrive exactly once                                                                                                |
| `ViewerWindow.swift`, script bridge, `build.sh` | Drop                                                                                                                                                              |

Keep the author's credit: bring the files over in a commit of their own with
`Co-authored-by`, before changing them.

---

## 5. Server changes

Each is one small pull request that's useful alone and leaves the web client working. The
first usable build (milestone 1) needs none. Sizes are engineer-days.

| PR  | Change                                                 | Size | Needed for                                            |
| --- | ------------------------------------------------------ | ---- | ----------------------------------------------------- |
| S1  | `hello` with protocol, version, identity, capabilities | 1    | Milestone 2, strongly wanted (feature detection)      |
| S2  | Small JPEG thumbnails                                  | 2    | Milestone 2, from about 5 machines                    |
| S3  | Frame-rate cap per viewer                              | 2    | Milestone 2, for more than one warm machine           |
| S4  | Print the certificate fingerprint                      | 0.5  | Milestone 2, nice to have                             |
| S5  | Bonjour advertising                                    | 3    | Milestone 4 (Tailscale and addresses work without it) |
| S6  | Device tokens and `voxl pair` links                    | 4    | Milestone 4                                           |
| S7  | PIN pairing                                            | 5    | After v1                                              |
| S8  | Wake a Mac's screen for video, not for a connection    | 0.5  | After v1 (allows preconnecting to Macs)               |

**S1. `hello` identity and capabilities.** Add `proto: 1`, `version`, `id` (a UUID made
once and kept beside the TLS key), `instance` (the port), `name` (host name) and
`caps: ["thumb", "fr", …]`.

- A second start reports the same `id`; two instances on different ports report different
  `instance` values; instances starting together agree on one `id`, as `tls.rs` already
  ensures for the certificate.
- An unwritable config directory leaves `id` out and doesn't stop the server.
- The web client is unchanged.

**S2. Thumbnails.** `GET /screenshot?max=<px>&format=jpeg|png`. `max` bounds the longer
side and never enlarges. Without parameters the answer is byte-for-byte what it is today.

- `X-Voxl-Seq` is present for every format.
- Scaling and encoding run off the capture thread, as the PNG does now.
- At 2560×1600, `max=480&format=jpeg` is under 60 KB for the bench desktop and takes a
  tenth or less of the CPU time of the full PNG.
- A pure-Rust encoder, so the static build keeps working. Bad values get a 400.

**S3. `fr,<fps>`.** A viewer's cap; `0` removes it. One encoder feeds every viewer and
each frame builds on the last, so the capture rate is the highest any viewer wants.

- One viewer with `fr,5` on a 60 fps animation gets 5 ± 1 frames a second and server CPU
  drops accordingly.
- Adding an uncapped viewer returns both to 60 fps.
- `fr,0` takes effect within one frame, without a keyframe: the command has to wake
  the capture thread, which may be waiting out a 200 ms interval.
- Allowed with `--read-only`, and added to the `ALL` list in `server.rs`'s tests.

**S4. Fingerprint.** With `--tls` or `--tls-cert`, log the certificate's SHA-256 at
startup. It equals what `openssl x509 -fingerprint -sha256` prints.

**S5. Bonjour.** `--advertise` publishes `_voxl._tcp` with `id`, `instance`, `name`, `os`,
`proto`, `tls` and the first 16 hex digits of the fingerprint. The app treats all of it as
a hint, never as proof.

- Off by default. On Linux voxl listens on `0.0.0.0` out of the box and often runs in
  cloud VMs, which shouldn't announce themselves.
- Refused with a clear message when listening on loopback only.
- Works on Linux, macOS and Windows with a pure-Rust library. The record is withdrawn on a
  clean exit.

**S6. Device tokens.** `voxl pair` asks the running server for a one-time link,
`voxl://pair?host=…&port=…&fp=…&code=…`, over a local socket (a named pipe on Windows)
only that user can open. The app connects, checks the fingerprint, and posts the code and
its own name to `/pair`. It gets back a random 256-bit token.

- The code is 128 random bits, works once and expires after 2 minutes. Because the link
  carries the fingerprint, someone in the middle can't take part.
- The server stores only the SHA-256 of each token. `login.rs` accepts tokens as `Bearer`
  beside the password. Existing logins are unaffected.
- `voxl devices` lists names and last use. `voxl devices revoke <name>` takes effect
  immediately, open sockets included.
- `/pair` works over TLS only and is rate-limited. Tokens and codes are never logged.

**S7. PIN pairing.** For a machine you can see but not copy from: it shows six digits, you
type them in the app. Six digits can be guessed offline unless both sides run a PAKE
such as SPAKE2.

- One Rust implementation is used on both sides, the app linking it as a small static
  library. CryptoKit has no public elliptic-curve point arithmetic, so a Swift version
  would mean hand-written cryptography, and two implementations would have to
  interoperate.
- Five wrong tries void the PIN. The certificate fingerprint is part of the exchange.
- Needs a security review before it's on by default.

**S8. Wake on video.** Move `wake_display()` from connection to `v,1`. The web client
sends `v,1` as soon as it connects, so browsers see no difference. A connection that
never asks for video leaves a sleeping display asleep.

**Open pull requests that help but aren't required:** #154 (drops dead viewers sooner),
#152 (one viewer sizes the desktop, which matters if a browser tab is open too), #35 (a
slow viewer stops slowing others), #74 (a Mac keeps serving while its display sleeps;
today voxl exits, and the app will say "voxl isn't running").

---

## 6. Milestones and tickets

Sizes are for one engineer who knows Swift and some Rust, in working days, tests
included.

| Milestone         | Result                                    | App days | Server days |
| ----------------- | ----------------------------------------- | -------- | ----------- |
| 1. One machine    | Use one machine for real work             | 30       | 0           |
| 2. N machines     | Any number of machines, instant switching | 32       | 5.5 (S1–S4) |
| 3. A daily driver | Monitors, sound, input methods, battery   | 27       | 0           |
| 4. Shippable      | Signed, self-updating, pairing            | 18       | 7 (S5, S6)  |
| **Total to v1**   |                                           | **107**  | **12.5**    |

That is about 24 working weeks for one person, or roughly 14 for two, with one on the
connection and video side and one on the interface. Milestones 1 and 2 are usable
builds, so the owner has something after about 6 weeks and the actual KVM after about 14.
S7 and S8 (5.5 days) come after v1.

This is more than the 8–11 weeks `native-client.md` gives its phases 1 and 2. It's
counted ticket by ticket and includes the overview, the switcher, recorded-traffic tests
and updates.

### Milestone 1: one machine (30 days)

Exit: the owner works on one real machine for a full day, against an unmodified voxl
0.4.1.

**D1. Project skeleton (2 days).**

- Goal: an app that opens an empty window, and a package with tests, built by CI.
- Files: `Voxl.xcodeproj`, `App/AppDelegate.swift`, `VoxlKit/Package.swift`, a
  `macos-client` job in `.github/workflows/ci.yml` limited to `clients/macos/**`.
- Done when: a clean checkout builds from Xcode and with `xcodebuild`; warnings fail CI.
  Local builds are signed with a stable development certificate, or macOS forgets the
  Accessibility permission at every build.
- Tested by: CI.

**D2. Protocol (2 days).**

- Goal: every message in both directions as Swift types.
- Files: `VoxlProtocol/Messages.swift`, `VideoHeader.swift`, `Command.swift`,
  `FrameAssembler.swift`.
- Done when: it covers `protocol.ts`, ignores unknown messages and fields, echoes `s`
  exactly, and never crashes on truncated input.
- Tested by: unit tests on macOS and Linux. A case for each entry in `server.rs`'s `ALL`
  list; truncated and random binary input; frames with 1 and 4 stripes, out of order and
  wrapping past 2³².

**D3. Recorded traffic and a real server in CI (3 days).**

- Goal: test against real voxl from the first week.
- Files: `voxl-bench record`, `Tests/Fixtures/`, `ReplayServer.swift`, `IntegrationTests/`,
  a Linux CI job.
- Done when: CI starts Xvfb, `loadgen` and voxl, and a Swift client on Linux gets `hello`,
  a keyframe and frames, with `/stats` showing its acks. `ReplayServer` plays the
  recording to the macOS tests over TLS.
- Tested by: itself. Breaking the ack on purpose must fail the job.

**D4. Connection (3 days).**

- Goal: a `MachineConnection` that connects, stays connected and explains failures.
- Files: `VoxlKit/MachineConnection.swift`, `Trust.swift`, `ConnectionState.swift`.
- Done when: it handles TLS with a pin, `Bearer`, pings, `close` and backoff, and tells
  apart 401, 403, refused, timeout and a changed certificate.
- Tested by: `ReplayServer` in each failure mode. No password is sent before the
  certificate has been accepted.

**D5. Decoding (4 days).**

- Goal: pixel buffers from the socket, acked correctly.
- Files: `VoxlKit/H264Decoder.swift`, `AnnexB.swift`.
- Done when: a recorded session decodes completely; a corrupted frame leads to `kf` and
  recovery within a second; a resize in the recording is followed.
- Tested by: frame count, `loadgen` marker values and colour patches from recordings, with
  1 and 4 stripes. Runs on software decoding if the CI Mac has no hardware decoder.

**D6. Drawing (4 days).**

- Goal: the stream in a window.
- Files: `App/Stream/StreamView.swift`, `StreamRenderer.swift`, `Shaders.metal`.
- Done when: 60 fps at 2560×1600 from a LAN server; 1:1 pixels are exact; colours are
  within ΔE 2 of `/screenshot`; nothing is drawn while the remote is still.
- Tested by: rendering a recording to a texture and comparing it. Metal HUD by hand.

**D7. Pointer, scrolling, cursor (3 days).**

- Files: `App/Input/PointerInput.swift`, `App/Stream/Cursor.swift`.
- Done when: clicks land on the right pixel at any window size; drags continue outside
  the window; trackpad scrolling is smooth with momentum; the remote cursor shows with the
  right hot spot; losing focus sends `r`.
- Tested by: unit tests for the coordinate mapping. By hand on Linux, macOS and Windows.

**D8. Keyboard and capture (4 days).**

- Goal: type everything, shortcuts included.
- Files: `App/Input/KeyCapture.swift` (from #121), `HotKeys.swift`,
  `VoxlProtocol/Keysym.swift`, the keyboard pill, the Accessibility sheet.
- Done when: ⌘W, ⌘Q, ⌘Tab and ⌘Space reach the remote exactly once; ⌃⌥0 releases; no key
  stays down after a switch, a disconnect or a ⌘-release; it works without Accessibility
  except for system shortcuts.
- Tested by: unit tests for translation (US, German, Russian). The #121 self-test idea,
  run by hand.

**D9. Clipboard (2 days).**

- Files: `VoxlKit/ClipboardBridge.swift`.
- Done when: text and images go both ways; ⌘V pastes what was just copied on the Mac;
  nothing echoes back.
- Tested by: unit tests with a fake pasteboard. The Linux job checks text both ways with
  `xclip`.

**D10. Connect sheet (3 days).**

- Goal: no command line needed.
- Files: `App/Views/AddMachine.swift`, `StateOverlay.swift`, `VoxlKit/Secrets.swift`.
- Done when: address or sign-in link, fingerprint, password and connect works; the
  password is in the Keychain; relaunch reconnects; each state from D4 has its message.
- Tested by: UI test against `ReplayServer`.

### Milestone 2: N machines (32 days)

Exit: ten machines in the sidebar, ⌃⌥1–9 meets the [switch targets](#33-switch-latency),
and nine background machines cost under 10% of a core. S1–S4 land in parallel.

**D11. Measuring (3 days).**

- Goal: numbers before tuning.
- Files: `voxl-bench measure`, `voxl-bench switch`, signposts in the app.
- Done when: one command reports fps, latency and switch time for the app, and one does it
  for Chrome on the same Mac and server. Results are recorded in `clients/macos/BENCH.md`.
- Tested by: repeating it; three runs agree within 10%.

**D12. Machine list (3 days).**

- Files: `VoxlKit/MachineStore.swift`, `Machine.swift`, the edit sheet.
- Done when: add, rename, reorder, edit and remove survive relaunch; removing deletes the
  secret and thumbnail; a damaged file falls back to the backup; several addresses are
  tried in turn.
- Tested by: unit tests for the store, migration and address racing.

**D13. Supervisor and tiers (4 days).**

- Files: `VoxlProtocol/TierPolicy.swift`, `VoxlKit/MachineSupervisor.swift`.
- Done when: tiers follow [3.1](#31-four-tiers), with and without `fr`; a dropped warm
  machine goes idle; an idle Mac server's display stays off for an hour.
- Tested by: unit tests that play scripts of events with a fake clock. The Linux job
  checks through `/stats` that an idle machine has no client.

**D14. Thumbnails and status (3 days).**

- Files: `VoxlKit/IdleWatcher.swift`, `VoxlProtocol/ThumbnailScheduler.swift`.
- Done when: limits in [3.2](#32-thumbnails-that-follow-change) hold with 30 simulated
  machines; a still machine causes one request every 25 s; a machine that disappears is
  shown as not answering within 35 s.
- Tested by: unit tests with a fake clock. Integration against real `/wait` and
  `/screenshot`.

**D15. Main window and sidebar (4 days).**

- Files: `App/Windows/MainWindowController.swift`, `App/Views/Sidebar.swift`,
  `AppModel.swift`.
- Done when: it matches [2.3](#23-main-window) in light and dark, scrolls without dropped
  frames with 30 machines, and works from the keyboard alone.
- Tested by: UI tests for select, rename, reorder and remove. Design review.

**D16. Switching (3 days).**

- Files: `App/SwitchCoordinator.swift`, the ⌃⌥Tab strip.
- Done when: the order in [3.3](#33-switch-latency) is followed; targets are met with
  `voxl-bench switch`; 200 random switches in a row leave no key held on any machine and
  the right machine focused.
- Tested by: that stress run against several voxl servers, and unit tests of the order of
  messages.

**D17. Switcher (3 days).**

- Files: `App/Views/Switcher.swift`, `VoxlProtocol/FuzzyMatch.swift`.
- Done when: it matches [2.4](#24-switcher-k), opens within 50 ms, appears over
  full-screen windows, and no key typed in it reaches a remote.
- Tested by: unit tests for matching. UI test for the keyboard flow.

**D18. Overview (3 days).**

- Files: `App/Views/Overview.swift`.
- Done when: it matches [2.5](#25-overview-g) with 1, 3, 10 and 30 machines, and Reduce
  Motion is respected.
- Tested by: unit tests for the grid layout. By hand for the animation.

**D19. Discovery (3 days).**

- Files: `VoxlKit/TailscaleDiscovery.swift` (from #121), `BonjourDiscovery.swift`.
- Done when: tailnet machines running voxl are listed within 5 s; Bonjour finds a machine
  advertised with `dns-sd -R`, so this doesn't wait for S5; machines already added are
  marked; no tailnet or a denied permission gives a clear message.
- Tested by: unit tests on saved `tailscale status --json` output. By hand on a real
  tailnet.

**D20. States and first run (3 days).**

- Files: `App/Views/StateOverlay.swift`, `FirstRun.swift`.
- Done when: every row of [2.7](#27-connection-states) can be produced and looks right,
  and a new user connects to a machine without reading documentation.
- Tested by: `ReplayServer` producing each state. One person who hasn't seen the app.

### Milestone 3: a daily driver (27 days)

Exit: the owner has used it as the only way to reach their machines for a week.

**D21. Own windows, full screen, pinning (5 days).**

- Files: `App/Windows/MachineWindowController.swift`, `DisplayPinning.swift`.
- Done when: it matches [2.6](#26-own-window-full-screen-specific-monitor); two pinned
  machines run at full rate together; unplugging and replugging a monitor, sleeping and
  relaunching restore the layout.
- Tested by: unit tests for the display assignment. By hand with two monitors.

**D22. Sizing (3 days).**

- Files: `App/Stream/SizeNegotiator.swift`.
- Done when: Match Window is sharp at 1:1 on Retina and non-Retina displays; a server that
  picks another size isn't asked again until the window changes; a machine that changed
  size while in the background connects once at the right size.
- Tested by: unit tests for the negotiation. The Linux job resizes an Xvfb desktop.

**D23. Sound (4 days).**

- Files: `VoxlKit/AudioPlayer.swift`.
- Done when: sound follows focus without clicks, stays within 100 ms of the picture, and an
  hour of playback doesn't drift or run dry.
- Tested by: decoding recorded packets. If the system's Opus decoder rejects raw 10 ms
  packets, libopus is bundled; this is checked first.

**D24. Modifier profiles (4 days).**

- Files: `VoxlProtocol/ModifierProfile.swift`, the tap moved to its own thread.
- Done when: the table in
  [`native-client.md` 2.4](native-client.md#24-modifier-mapping-per-target-os) works on
  Linux and Windows, including ⌘Tab as Alt+Tab, and the main thread being busy doesn't
  delay typing elsewhere on the Mac.
- Tested by: unit tests that play key sequences and check the output.

**D25. Input methods and layouts (4 days).**

- Files: `App/Input/TextInput.swift`.
- Done when: Japanese, Korean, Russian, German and ABC Extended type correctly to X11 and
  Windows, with the composition visible.
- Tested by: unit tests for translation. The layout table by hand.

**D26. Power and performance (4 days).**

- Files: `VoxlKit/SystemConditions.swift`.
- Done when: the [budgets](#34-budgets) and battery rules hold with 1, 3, 10 and 20
  machines; sleep, wake and changing networks recover without help; the live limit is set
  from measurements.
- Tested by: `voxl-bench` with simulated machines, Instruments, a night of running with 20
  machines.

**D27. Settings and menu bar (3 days).**

- Files: `App/Views/Settings.swift`, `App/StatusItem.swift`.
- Done when: everything in [2.9](#29-menu-bar) and [2.10](#210-settings) works without a
  relaunch.
- Tested by: UI tests for shortcut changes and per-machine settings.

### Milestone 4: shippable (18 days)

Exit: v1.0 is on the releases page and updates itself to v1.0.1.

**D28. Signing and notarization (3 days).**

- Files: `Packaging/`, `.github/workflows/desktop-release.yml` on `desktop-v*` tags. The
  server's release workflow runs on `v*`, so the two don't collide.
- Done when: a tag produces a notarized, stapled DMG that opens without a warning on a Mac
  that never saw the app. Secrets are available to that workflow only.
- Tested by: a clean Mac. `spctl` and `stapler validate` in CI.

**D29. Updates (3 days).** _First public beta after this ticket, using passwords._

- Files: Sparkle 2, appcast generation in the release workflow.
- Done when: a beta updates to the next one in place, keeping permissions and Keychain
  access; a tampered download is refused.
- Tested by: updating between two real builds.

**D30. Pairing (3 days, needs S6).**

- Files: `VoxlKit/Pairing.swift`, `App/Views/Pair.swift`, the `voxl://` scheme.
- Done when: opening or pasting a link adds a machine without a password; revoking shows
  "Access revoked"; a link with the wrong fingerprint is refused before anything secret is
  sent; opening a link always asks first.
- Tested by: the Linux job runs `voxl pair` and signs in with the result.

**D31. Accessibility and polish (3 days).**

- Done when: VoiceOver reads every control; contrast and Reduce Transparency are right;
  strings are ready for translation.
- Tested by: Accessibility Inspector and an hour with VoiceOver.

**D32. Diagnostics (2 days).**

- Done when: Help ▸ Save Diagnostics writes logs, versions, tiers and timings, with
  addresses, clipboard text, keys and secrets left out. Nothing is sent anywhere.
- Tested by: a unit test that runs a session with known secrets and searches the output.

**D33. Release (4 days).**

- Done when: the [manual matrix](#74-manual-matrix) passes, the README has a section, and
  a week of beta brought no blocking bug.

---

## 7. Testing

### 7.1 Unit tests against recorded traffic

`voxl-bench record` saves a WebSocket session with timing. Fixtures are recorded from real
voxl and kept small (a few seconds each, under 2 MB):

- `loadgen` animation at 1 stripe and at 4; typing in a terminal; a resize in the middle;
  cursor changes; clipboard text and image; audio.
- Each fixture says which voxl version made it. The Linux job records a fresh set for
  every pull request and fails when the parser meets a message it doesn't know, so a
  protocol change on the server is noticed when it's made.

The policy code (tiers, thumbnail scheduling, modifiers, sizing, matching) is pure and
tested with a fake clock.

### 7.2 Integration with a real server in CI

GitHub's Apple silicon runners can't start Linux virtual machines, and a macOS runner
would need Screen Recording permission to run voxl itself. So the work is split:

| Job       | Runs                                                                                                  | Proves                                                                                           |
| --------- | ----------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| Ubuntu    | Xvfb, `loadgen`, voxl from the same commit, and a Swift test client using `VoxlProtocol`              | Handshake, login, acks and flow control, input, clipboard, `/wait`, `/screenshot`, `fr`, pairing |
| macOS     | `VoxlKit` with Network.framework and VideoToolbox against `ReplayServer` playing the Ubuntu recording | TLS and pinning, decoding, colours, reconnecting, every connection state                         |
| macOS, UI | The app against several `ReplayServer`s                                                               | Adding, switching, renaming, the switcher                                                        |

The Linux test client uses SwiftNIO for its WebSocket, as a test-only dependency. It runs
when `clients/macos/**`, `src/**` or `web/src/protocol.ts` change.

### 7.3 Latency and frame rate against the browser

- **Method:** `loadgen` draws a marker with a frame number and the time. `voxl-bench`
  reads it from decoded frames; `bench/measure.mjs` does the same in Chrome.
- **Clocks:** the marker holds the server's clock, so absolute figures need synchronised
  clocks. The comparison doesn't: app and browser run alternately on the same Mac and
  server, and the offset cancels out.
- **End to end:** a key press that changes the screen, timed on the Mac alone from sending
  the key to the drawable's presented time. No server clock is involved.
- **Targets:** 60 fps at 2560×1600 on a LAN; median latency no worse than Chrome and a
  p99 no worse; the switch times in [3.3](#33-switch-latency).
- **Where:** on a real Mac before every release and for every change to the pipeline. CI
  Macs are virtual machines and their timings mean little.

### 7.4 Manual matrix

Before each release. Each row is tried on Linux X11 (Xvfb), macOS and Windows 11.

| Area     | Checks                                                                                                                               |
| -------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| Displays | Retina, non-Retina, 120 Hz; two pinned; unplug and replug; notch; Spaces; Stage Manager                                              |
| Keyboard | US, German, Russian, Japanese, Korean; ⌘Tab, ⌘Space, ⌘Q; Secure Input on; no Accessibility; Raycast and Rectangle running; VoiceOver |
| Pointer  | Trackpad momentum, wheel mouse, side buttons, drag out of the window                                                                 |
| Network  | Ethernet, Wi-Fi, Tailscale from another network, `tailscale serve`; changing network mid-session                                     |
| Failure  | Server killed, restarted with a new password, machine asleep, certificate deleted, Mac asleep for an hour                            |
| Scale    | 1, 3, 10 and 20 machines; 200 switches; overnight                                                                                    |
| Shared   | A browser tab open on the same machine                                                                                               |
| macOS    | The oldest supported version and the newest                                                                                          |

---

## 8. Risks and open decisions

### 8.1 Risks

| Risk                                                                                                              | Answer                                                                                                                                                  |
| ----------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Keyboard capture is fragile.** It depends on Accessibility, Secure Input blinds it, macOS updates can change it | Start from #121's code, which is in daily use. Always show who has the keyboard. Test each macOS beta                                                   |
| **Two clients, one unversioned protocol.** The web client and server change together today                        | S1's version, and the Linux job, which fails on a protocol change                                                                                       |
| **Any other viewer affects the stream.** One encoder feeds everyone, at the slowest one's pace                    | Say so in the hover popover when `/stats` shows other viewers. #35 is the real fix                                                                      |
| **Latency no better than Chrome.** Chrome also decodes in hardware, and most of the delay is on the server        | D11 measures early. The case for the app is switching, shortcuts and many machines, not milliseconds                                                    |
| **A stolen Mac reaches every machine**                                                                            | Keychain only, revocable tokens, an option to blank thumbnails. Requiring Touch ID to open is a cheap v1.1 addition                                     |
| **Effort.** 24 weeks for one person                                                                               | Milestones 1 and 2 are useful alone. If time is short, cut the overview (D18), input methods (D25) and pairing (D30, S6) first, and ship with passwords |

### 8.2 Decisions for the owner

| #   | Decision                              | Recommendation                                                                                                                                                                                                                                                                                            | Needed by   |
| --- | ------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------- |
| 1   | **PR #121: merge, replace, or both?** | **Replace it, with its author on board.** Both would live in `clients/macos`, and shipping two Mac apps confuses people. Ask the author to join, bring over the parts in [4.8](#48-what-to-take-from-pr-121) with credit, then close it. Merge it first only if a Mac app is needed in the next few weeks | D1          |
| 2   | **Minimum macOS**                     | **macOS 15, Apple silicon only.** It brings `Mutex` and a better SwiftUI. macOS 14 still gets security updates (14.8.10, 21 December 2026), so this does leave some people out; supporting it costs a few days. #121 targets 14                                                                           | D1          |
| 3   | **App Store or Developer ID**         | **Developer ID.** Taking ⌘Tab and ⌘Space needs Accessibility, which App Store sandboxing rules out                                                                                                                                                                                                        | D28         |
| 4   | **Name**                              | **"voxl Desktop"** in writing, `Voxl.app` on disk, bundle ID `io.tembo.voxl` if Tembo publishes it. The bundle ID can't change later without losing permissions, Keychain items and updates. "Desktop" could be read as the remote desktop; "Voxl" alone is the fallback                                  | D1          |
| 5   | **Shortcut prefix**                   | **⌃⌥**, configurable. It's easy to press and rarely used by apps, but overlaps with Rectangle and VoiceOver ([2.2](#22-keyboard-shortcuts))                                                                                                                                                               | D8          |
| 6   | **Pairing in v1**                     | **Links in v1, PIN later.** Links are safe with simple code. A PIN needs a PAKE and a security review. Betas use passwords                                                                                                                                                                                | S6          |
| 7   | **Bonjour on by default?**            | **No, `--advertise`.** Turn it on in the setup command the app shows, so home users get it and cloud VMs stay quiet                                                                                                                                                                                       | S5          |
| 8   | **File transfer in v1?**              | **No,** open the browser client for it. If it's a must, dropping files onto a machine is about 3 more days                                                                                                                                                                                                | Milestone 3 |
| 9   | **Who signs and hosts updates**       | A company Apple Developer account rather than a personal one, GitHub Releases for the DMG and GitHub Pages for the appcast. Keep the Sparkle key in two places: losing it strands every installed copy unless a new version is signed with the same Developer ID                                          | D28         |
| 10  | **Licence**                           | **MIT**, as the repository. The app links no x264, so the server binary's GPL terms don't reach it                                                                                                                                                                                                        | D1          |

---

## Where this differs from `native-client.md`

| Topic                 | There                                 | Here, and why                                                                                                                               |
| --------------------- | ------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
| Background machines   | An open socket with `v,0`             | No socket, only `/wait`. Sockets wake sleeping Macs, carry every machine's clipboard and ping twice a second ([3.1](#31-four-tiers))        |
| Pairing               | PIN with SPAKE2 in Swift on CryptoKit | One-time links first. CryptoKit has no public point arithmetic, so the PIN version shares one Rust implementation ([S7](#5-server-changes)) |
| Certificate pin       | Hash of the public key                | Hash of the certificate: what #121 stores and `openssl` prints. voxl's certificate is made once and reused                                  |
| Server identity       | A UUID                                | A UUID plus the instance, since two servers on one machine share the directory ([4.7](#47-persistence))                                     |
| Bonjour               | Servers advertise                     | Opt-in                                                                                                                                      |
| Minimum macOS         | 14                                    | 15                                                                                                                                          |
| ⌃⌥K                   | Releases the keyboard, as in #121     | Opens the switcher. ⌃⌥0 releases                                                                                                            |
| File panel, file drop | Phase 2                               | After v1                                                                                                                                    |
