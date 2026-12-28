# Native macOS client: a desk-side device multiplexer

> **The build plan is in [voxl Desktop](voxl-desktop.md):** scope, UX, scaling to many
> machines, architecture, server changes and tickets. This document is the research behind
> it. Where they disagree, the build plan wins.

Status: design proposal, nothing implemented. December 2026, against `main` at
`aaa3e6d` (voxl 0.4.1) and the open pull requests named below.

## The goal

The owner has a MacBook Pro driving two monitors, a Raspberry Pi (Pi 4 or Pi 5, not
known yet) and a Framework Desktop (Windows, or Linux with GNOME or KDE on Wayland, not
known yet). Today he switches the monitors' HDMI inputs to use the other machines. He
wants one native Mac app that shows every machine's screen: a sidebar of live machines,
any of them full screen on either monitor, and his Mac keyboard, trackpad and clipboard
going to whichever one he's using. voxl already runs on each machine as the server; this
document plans the client.

"Native" means a Swift/AppKit app that decodes H.264 with VideoToolbox and draws with
Metal. A WKWebView around voxl's web client doesn't count. Open PR #121 is exactly
that (a WKWebView viewer in `clients/macos`), so this plan keeps #121's keyboard
capture, Keychain, Tailscale discovery and thumbnails and replaces the web view (see
[Where the code lives](#7-where-the-code-lives-build-signing-updates)).

### Summary

- **The client speaks voxl's existing WebSocket protocol unchanged.** The first
  single-machine version needs no server changes. Multi-machine use needs a few small
  ones: a protocol version in `hello`, a frame-rate cap, small screenshots, mDNS and
  pairing.
- **Pipeline:** Network.framework WebSocket with a pinned certificate, then
  `VTDecompressionSession` per stripe, then a `CAMetalLayer`, with the cursor drawn
  locally as an `NSCursor`. A frame is acked when it finishes decoding, as the web
  client acks once it has drawn the frame.
- **Background machines cost close to nothing.** With `v,0` the server stops capturing
  entirely. Thumbnails come from `/wait?change` plus `/screenshot`, so a machine that
  isn't changing sends nothing.
- **The biggest unknowns are on the servers.** Wayland on the Framework, if it runs
  Linux, is a draft (#139, tested on KDE only). The Pi encodes on the CPU (the Pi 5 has
  no H.264 encoder) and Raspberry Pi OS now defaults to Wayland (labwc), which has no
  remote-input portal.

## Contents

1. [Architecture](#1-architecture)
2. [Input fidelity](#2-input-fidelity)
3. [Retina and dynamic resolution](#3-retina-and-dynamic-resolution)
4. [Multi-machine UX](#4-multi-machine-ux)
5. [Pairing and security](#5-pairing-and-security)
6. [Server gaps for this setup](#6-server-gaps-for-this-setup)
7. [Where the code lives, build, signing, updates](#7-where-the-code-lives-build-signing-updates)
8. [Phased plan](#8-phased-plan)
9. [Risks and open questions](#9-risks-and-open-questions)

---

## 1. Architecture

### 1.1 Shape

```
┌──────────────────────── Voxl.app (Swift, AppKit) ────────────────────────┐
│ Sidebar (machines, live thumbnails, status)   Viewer windows (1 per       │
│ Menu bar extra, KVM hotkeys, Settings          machine or pinned display) │
│                                                                           │
│  KeyCapture (event tap, from #121)   StreamView: CAMetalLayer + NSCursor  │
├───────────────────────────── VoxlKit (no UI) ─────────────────────────────┤
│ MachineStore (Keychain)  Discovery (NWBrowser, Tailscale)  Pairing        │
│ Session per machine:                                                      │
│   Transport  NWConnection + NWProtocolWebSocket + TLS pin                 │
│   Protocol   hello/ping/clip/close, binary 0x01-0x04, text commands       │
│   Video      Annex-B parser → VTDecompressionSession per stripe →         │
│              frame assembler → ack → renderer                             │
│   Audio      Opus → AVAudioEngine     Clipboard  NSPasteboard ↔ c, / 0x11 │
│   Files      URLSession (same pin) → /files/*                             │
└───────────────────────────────────────────────────────────────────────────┘
         │ one WebSocket per machine (+ HTTP for /screenshot, /wait, /files)
   ┌─────┴──────┐        ┌──────────────┐        ┌───────────────────────┐
   │ voxl on Pi │        │ voxl on      │        │ voxl on any other     │
   │ (X11/Xvfb) │        │ Framework    │        │ Mac/Linux/Windows     │
   └────────────┘        └──────────────┘        └───────────────────────┘
```

`VoxlKit` is a Swift package with no AppKit dependency in its core (Transport, Protocol,
Video, Audio), so it can be unit tested on its own and reused by an iPad client later.

### 1.2 The protocol, as the code has it

Everything below is from `src/server.rs`, `src/hub.rs`, `src/video.rs`,
`src/desktop.rs` (and its Mac and Windows equivalents), `web/src/protocol.ts` and
`web/src/worker.ts`. One WebSocket at `GET /ws` carries everything. Binary messages
start with a type byte. Text messages are JSON from the server and short comma-separated
commands from the client.

**Connecting.** The upgrade goes through two middlewares:

- `login.rs` `admits()`: `Authorization: Bearer <password>`, Basic credentials, or
  `?token=<password>`. A native client sends the header, so the password never shows up
  in URLs or logs.
- `access.rs` `refuse()`: the `Host` has to be an IP address, `localhost`, or a name
  listed in `--allowed-hosts`. An `Origin`, if sent, has to be voxl's own page or one in
  `--allowed-origins`. Network.framework sends no `Origin`, so that check passes.
  **Connect by IP** (Bonjour and Tailscale both give one). A `pi.local` or MagicDNS name
  would be refused unless the server lists it in `--allowed-hosts`.

The server accepts inbound messages up to 64 MiB (`max_message_size(64 << 20)`).

**Server → client, text (JSON):**

| Message | When                                                                                                                   | Fields                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| ------- | ---------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `hello` | On connect, after every resize or display switch (`Hub::restart_clients`), and to a client whose display switch failed | `w`, `h` (desktop pixels); `stripes` (`[[y, h], …]`); `os` (`"linux"`, `"macos"` or `"windows"`, from `std::env::consts::OS`; `protocol.ts`'s comment leaves out Windows); `audio`; `mic`; `files` (`{upload, download, dir, drop}`); `readOnly` (only when on); `resize` (`{scale}`: desktop pixels per CSS pixel, only with `--enable-resize`); `displays` (`{selected, available:[{id,name}]}`, macOS only). There is **no protocol version, server version or server ID**; see [server changes](#15-server-changes) |
| `ping`  | Every 500 ms                                                                                                           | `s`: µs since server start, a JSON number. Open PR #110 makes it a random token sent as a 16-hex-digit string. The client treats `s` as opaque and echoes it verbatim, whichever type it is                                                                                                                                                                                                                                                                                                                             |
| `clip`  | The remote clipboard got new text                                                                                      | `d`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `mic`   | Microphone state                                                                                                       | `on`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| `close` | The client is more than 600 frames behind (`encode_loop`)                                                              | none; the client should reconnect                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |

Right after `hello`, the server sends the cached cursor image (`0x03`) if it has one.

**Server → client, binary:**

| Type   | Layout                                                                                                                                                                                                                                                                                                                                                                                               |
| ------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `0x01` | Video. A 16-byte header, then Annex-B H.264. `[1]` flags (bit 0 keyframe, bit 1 paint-over); `[2..6]` frame id, u32 BE; `[6..10]` server pipeline time in 0.1 ms, u32 BE; `[10]` stripe index; `[11]` stripe count; `[12]` stripe updates in this frame; `[13]` reserved; `[14..16]` stripe y, u16 BE. The y position is also in `hello.stripes`, but the header makes each message self-describing. |
| `0x02` | Desktop audio: the type byte, then one raw Opus packet (48 kHz stereo, 10 ms / 480-sample frames, 128 kbit/s by default). No sequence number or timestamp.                                                                                                                                                                                                                                           |
| `0x03` | Cursor: `[1]` padding, then u16 BE width, height, hot x, hot y, u32 BE serial, then width×height RGBA, **not premultiplied**. A width of 0 hides the cursor. Sizes are in desktop pixels.                                                                                                                                                                                                            |
| `0x04` | Clipboard image (PNG, up to 15 MiB on X11).                                                                                                                                                                                                                                                                                                                                                          |

**The H.264 stream** (`src/encoder.rs`): High profile, 4:2:0, no B-frames, Annex-B
with SPS/PPS repeated on every IDR (`b_repeat_headers = 1`) and an infinite GOP
(`i_keyint_max = X264_KEYINT_MAX_INFINITE`). Keyframes only come on request (a new
viewer, `v,1`, `kf`, a resize) or when an encoder restarts. The client needs no
presentation timestamps: voxl's header carries the frame id and the server's pipeline
time. The VUI is **BT.709 primaries, sRGB transfer, BT.601 (SMPTE 170M) matrix,
limited range** (`i_colorprim = 1`, `i_transfer = 13`, `i_colmatrix = 6`). The
renderer has to honour this; take the matrix from the decoded `CVPixelBuffer`'s
attachments instead of assuming BT.709. NVENC (#134) writes a BT.709 matrix, so
hardcoding either one would be wrong somewhere.

Each stripe (`--stripes=N`, 1 by default) is its own H.264 stream with its own SPS. A
frame is the set of stripe updates sharing a frame id. `[12]` says how many updates it
has, and only stripes that changed are sent.

**Client → server, text:**

| Command     | Meaning                                                                                                                                              | Allowed with `--read-only` |
| ----------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------- |
| `a,<id>`    | Ack frame `id`. **Cumulative**: `on_ack` pops every in-flight frame up to `id` (wrapping)                                                            | yes                        |
| `po,<s>`    | Pong: echo the ping's `s`. Feeds the minimum RTT that flow control uses                                                                              | yes                        |
| `v,0`/`v,1` | Video off/on. `v,1` clears the in-flight queue and asks for a keyframe                                                                               | yes                        |
| `au,0/1`    | Desktop audio off/on (off when the server has no audio)                                                                                              | yes                        |
| `kf`        | Ask for a keyframe (the web client sends at most one every 500 ms)                                                                                   | yes                        |
| `m,x,y`     | Absolute pointer position in desktop pixels                                                                                                          | no                         |
| `b,n,0/1`   | Button up/down, X numbering (1 left, 2 middle, 3 right, 8 back, 9 forward)                                                                           | no                         |
| `sp,dx,dy`  | Precise scroll in desktop pixels (positive dy scrolls down)                                                                                          | no                         |
| `s,dx,dy`   | Whole wheel notches. The server accepts it, but `protocol.ts` no longer sends it                                                                     | no                         |
| `k,sym,0/1` | Key up/down as an **X keysym**. Unicode characters as `0x01000000 + code point`                                                                      | no                         |
| `r`         | Release every held key and button                                                                                                                    | no                         |
| `c,<text>`  | Set the remote clipboard. Everything after the first comma is the text. It's queued in the input channel, so it lands before the keys that follow it | no                         |
| `mi,0/1`    | Microphone on/off                                                                                                                                    | no                         |
| `sz,w,h`    | Ask for a desktop of w×h pixels (only with `--enable-resize`). The latest request wins; the server fits it (`screen::fit`)                           | no                         |
| `ds,<id>`   | Switch the captured display (macOS only)                                                                                                             | no                         |

**Client → server, binary:** `0x11` clipboard PNG, `0x12` microphone Opus packet,
`0x13` microphone PCM (s16le, mono, 48 kHz). A read-only server drops every binary
message.

**Flow control** (`video.rs` `flow_ok`, `RateCtl`; `hub.rs` `on_ack`):

- The server records every frame it sends to a client as in flight. It **doesn't
  capture the next frame** while any video client has
  `n ≥ clamp(ceil((rtt+40)/interval)+2, 3, 40)` frames in flight, or while its oldest
  is more than `rtt+120 ms` old. Damage builds up meanwhile, so the next frame carries
  everything and nothing is dropped.
- A client more than 4 s behind is "stalled". It's cleared and gets a keyframe. A client
  more than 600 frames behind gets `close`.
- The bitrate is set from delay: the extra ack delay over the base delay means
  queueing. Slow start runs until the first sign of congestion.
- **The slowest video client gates everyone**: one encoder feeds every viewer. Open PR
  #35 proposes a second, lower-rate stream for slow viewers. With one Mac client per
  server this doesn't matter, but it's why the app opens **one connection per machine**.
- For the client, that means acking each frame once all its stripe updates have
  decoded, and answering pings promptly. Acking on receipt hides decoder backlog from
  the server. Acking late (at vsync) reads as network delay and lowers the bitrate.

**Keyframe rules** (`worker.ts`): a stripe drops delta frames until it has seen a
keyframe, and asks for one (`kf`, rate-limited). After `v,1` the server won't send a
client anything until an IDR covering every stripe (`started`). On a decoder error,
reset and send `kf`.

**Over plain HTTP, same authentication** (separate connections, so they never queue
behind video):

- `GET /screenshot`: PNG of the whole screen, with `X-Voxl-Seq`. Works with no video
  viewer connected.
- `GET /wait?change&since=<seq>[&region=x,y,w,h][&timeout=ms]`: returns at the next
  change.
- `GET /files/list?path=`, `GET /files/download?path=` (folders come as zips),
  `PUT /files/upload?name=&path=&sub=` with the `x-voxl-upload` header.
- X11 only: `POST /files/drop/start {x,y}` → `{batch}`, uploads with
  `x-voxl-drop-batch`, then `POST /files/drop {batch, receipts}` hands the files to the
  app under the drop point (`file_drop.rs`, `xdnd.rs`).
- `GET /stats` (JSON counters, including per-client in-flight and RTT) and `GET /healthz`
  (no authentication).

### 1.3 Decode and presentation

Both options decode in hardware (the Apple media engine) and take the same Annex-B to
AVCC conversion, `CMVideoFormatDescriptionCreateFromH264ParameterSets` from each IDR's
SPS/PPS, and length-prefixed `CMSampleBuffer`s.

|                       | `AVSampleBufferDisplayLayer` (AVSBDL)                                                                                              | `VTDecompressionSession` + `CAMetalLayer`                                                                         |
| --------------------- | ---------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------- |
| Code                  | Least: enqueue compressed samples with `DisplayImmediately`                                                                        | More: a decode session per stripe, `CVMetalTextureCache`, a YUV→RGB shader                                        |
| Acks                  | **No per-frame "decoded" callback.** You can only ack on enqueue, which hides decoder backlog from voxl's flow control (see above) | The decode callback is exactly "this frame is ready", the moment the web client acks                              |
| Stripes               | A layer per stripe, stacked, as the web client stacks `<video>` elements (with the same seam snapping)                             | Composite every stripe into one drawable                                                                          |
| Latency               | Its own queue and timing. Fine with `DisplayImmediately`, but hard to see into                                                     | Present when ready: `displaySyncEnabled = false` for lowest latency, or vsync-paced on the 120 Hz ProMotion panel |
| Scaling and crispness | Layer `contentsGravity` and the system filter                                                                                      | Exact 1:1 nearest blit when desktop pixels match drawable pixels (crisp text), Lanczos/bicubic otherwise          |
| Colour                | The system reads the VUI                                                                                                           | Read the matrix from the buffer's attachments (BT.601 from x264, BT.709 from NVENC)                               |
| Thumbnails            | Another layer, or snapshots                                                                                                        | A downsampled blit of the same texture into the sidebar, essentially free                                         |
| Overlays              | Separate layers                                                                                                                    | Same pass: blurred last frame when disconnected, zoom, stats                                                      |

**Recommendation: VideoToolbox + Metal.** Acks drive voxl's whole rate control, which
AVSBDL can't do faithfully. Use an AVSBDL spike in Phase 1, week 1, only to check that
a real stream decodes end to end; don't ship it.

Pipeline details:

- **One serial queue per session** receives WebSocket messages. Video goes to the stripe
  parser; text and other binary messages go to their handlers.
- **One `VTDecompressionSession` per stripe**, rebuilt when an IDR carries a different
  SPS (the web client does the same with its codec string). Set
  `kVTDecompressionPropertyKey_RealTime`. Ask for IOSurface-backed
  `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` buffers so they map to Metal
  textures without a copy.
- **The frame assembler** keeps `frames[id] = {need: parts, got: []}` and an `order`
  queue, as `worker.ts` does. When a frame is complete it goes to the renderer, and the
  session sends `a,<id>` from the decode queue.
- **The renderer** owns a `CAMetalLayer` per viewer window, with
  `maximumDrawableCount = 2` and `presentsWithTransaction = false`. It draws the newest
  complete frame. If a newer one arrives before a drawable is free, it replaces the
  waiting one, as `video.ts`'s `write()` does.
- **The cursor** is an `NSCursor` built from each `0x03` message, scaled from desktop
  pixels to points with the same rule as `cursor.ts` (never smaller than 24 pt, never
  larger than 128). The pointer therefore moves with no stream latency.
  `--show-cursor` on a Mac server would draw it into the video as well, so leave it off.
- **Audio:** Opus packets → `AVAudioConverter` (AudioToolbox has an Opus decoder; fall
  back to libopus through SwiftPM if a target OS lacks it) → `AVAudioSourceNode` with a
  30–60 ms jitter buffer, since packets carry no timestamps. Only the focused machine
  gets `au,1`.

### 1.4 Several streams at once

| Machine state                   | Socket                 | Video                                        | Server cost                                                                        |
| ------------------------------- | ---------------------- | -------------------------------------------- | ---------------------------------------------------------------------------------- |
| Focused, or pinned to a monitor | open                   | `v,1`, full frame rate                       | The normal cost                                                                    |
| Background, "warm" (optional)   | open                   | `v,1` with a frame-rate cap (new `fr,N`)     | Low; switching to it needs no keyframe                                             |
| Background, "cold" (default)    | open, `v,0`            | none; thumbnail from `/wait` + `/screenshot` | **About zero**: with no video client, `capture_loop` only notes damage for `/wait` |
| Offline                         | reconnect with backoff | last thumbnail, greyed                       | none                                                                               |

- Keeping the socket open costs a ping every 500 ms. It gives instant clipboard and
  cursor updates and a fast switch: `v,1` → keyframe → picture in roughly one round trip
  plus one keyframe encode.
- **The cold thumbnail loop**: `GET /wait?change&since=<seq>&timeout=30000`. When it
  returns, fetch `GET /screenshot` (no more often than every 2 s per machine), downscale
  locally, and remember `X-Voxl-Seq` for the next `/wait`. A still machine costs nothing
  at all.
- Today `/screenshot` is a full-resolution PNG, and making one on a Pi 4 at 1080p takes
  an estimated 50–150 ms of CPU. A small server addition, `/screenshot?max=320&format=jpeg`,
  makes that negligible.
- **On a switch**, show the latest thumbnail, blurred, until the first frame decodes, so
  the switch feels instant even when the keyframe takes 50–100 ms on a Pi.
- **Decode load on the Mac:** two or three simultaneous 1080p–4K H.264 sessions are well
  within the M-series media engines. Memory is about w×h×1.5 bytes per buffer times the
  pool size, a few tens of MB per stream.
- **Asking a background server for less:** frame rate is easy, resolution isn't.
  - Frame rate: a new `fr,<fps>` command. The capture loop uses the highest cap any video
    client asked for (with one viewer, its own).
  - Resolution: `sz` would resize the remote desktop and rearrange its windows, so it's
    the wrong tool. A per-viewer downscaled stream needs a scaler in front of a second
    encoder, which is what #35's second stream already builds. Do it there, if at all.
    The cold thumbnail loop makes it unnecessary for this setup.

### 1.5 Server changes

Phase 1 needs **none**. Everything above works against voxl 0.4.1 started with
`--addr=<lan or tailnet ip> --tls --enable-resize` and a fixed password.

| Change                                                                                                                                               | Why                                                                                            | Size | Phase |
| ---------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------- | ---- | ----- |
| `hello.proto` (integer), `hello.version`, `hello.id` (a stable UUID kept next to the TLS key in `tls_dir()`), `hello.caps` (`["fr","pair","thumb"]`) | Feature detection and identity across IP changes. `os`, `audio` and `resize` are already there | S    | 2     |
| `fr,<fps>`                                                                                                                                           | Warm background machines and power saving                                                      | S    | 2     |
| `/screenshot?max=<px>&format=jpeg`                                                                                                                   | Cheap thumbnails, especially on the Pi                                                         | S    | 2     |
| mDNS advertisement of `_voxl._tcp`                                                                                                                   | Discovery (§4.2)                                                                               | S    | 2     |
| Pairing endpoints and per-device tokens                                                                                                              | §5                                                                                             | M    | 2     |
| Pointer position and edge reports, relative motion                                                                                                   | Edge crossing (§4.5)                                                                           | M    | 4     |

Each new command should be added to the `ALL` list in `server.rs`'s tests, and
`READ_ONLY_COMMANDS` decided for it (`fr` is a watching command, so it's allowed).

---

## 2. Input fidelity

### 2.1 What the server does with input today

- **Linux/X11** (`input.rs`): keysyms are resolved against the server's keymap. A
  symbol the layout lacks is mapped onto a spare keycode for as long as it's needed. If
  a symbol needs a Shift level the client isn't holding (or vice versa), Shift is added
  or lifted around the key. Pointer and buttons go through XTEST.
  - `sp` becomes smooth scrolling through XI2 scroll valuators, but only on an X server
    whose XTEST pointer has scroll axes: Xvfb built with
    `patches/xorg-server-xtest-scroll.patch`.
  - On a stock Xorg (a Pi's real desktop) it falls back to **whole wheel notches**, one
    per `--scroll-px-per-notch` (180 px). Trackpad scrolling there will feel coarse.
- **macOS** (`mac/input.rs`): keys are resolved against the current layout with
  `UCKeyTranslate`. Characters the layout can't type go in as Unicode strings, and
  scrolling is in pixels (`kCGScrollEventUnitPixel`, continuous). `0xffeb`/`0xffec`
  (Super) are Command.
- **Windows** (`win/input.rs`): `SendInput` with scan codes, characters resolved
  against the layout, `KEYEVENTF_UNICODE` for the rest, high-resolution wheel.
  `0xffeb`/`0xffec` are the Windows key.

### 2.2 The recent keyboard fixes, and what a native client changes

| Fix in the web client or server                                                                                                                                              | Native client                                                                                                                                                                                                                                                                                                            |
| ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **#141**: macOS doesn't deliver a keyup for a key released while ⌘ is held, so `keyboard.ts` sends such keys as taps (`tapOnly`), and on ⌘ up releases everything still down | An event tap sees real `keyUp` events (#121's `KeyCapture` delivers them explicitly). Send true down/up pairs. Holding ⌘V repeats only as long as the key is actually held, as a local keyboard would                                                                                                                    |
| **#140**: with ⌃ or ⌘ held, a non-Latin layout reports its own letter ("ц" for W). `shortcutKey()` sends the US QWERTY character of the physical key instead                 | Same rule, done better: while ⌘ or ⌃ is held, translate the keycode with `UCKeyTranslate` against `TISCopyCurrentASCIICapableKeyboardLayoutInputSource()`. That's the user's own Latin layout (AZERTY stays AZERTY) instead of a hardcoded QWERTY table. Open PR #146 (2-Set Hangul) makes the same point for the server |
| **#138**, paste ordering: `keyboard.ts` holds ⌘V up to 150 ms (3 s for images) so the clipboard arrives first (`pendingPaste`)                                               | Not needed in this form. Read `NSPasteboard` on ⌘V keydown and send `c,` or `0x11` before the key. Both travel on the same socket and the server queues the clipboard ahead of the key events                                                                                                                            |
| **#131**: non-printable X keysyms such as Caps Lock (`0xffe5`) must not be read as Unicode (U+FFE5 ￥) on Mac and Windows servers                                            | The client only sends keysyms from its own tables: named keys by keycode, printable characters as Latin-1 or `0x01000000+cp`                                                                                                                                                                                             |
| **#144**: horizontal arrows keep `SecondaryFn` on macOS servers                                                                                                              | Nothing to do on the client                                                                                                                                                                                                                                                                                              |
| **#85** (open): modifier flags on a key event can disagree with the tracked modifier keys when focus arrives with a modifier held                                            | On every capture start, read `CGEventSource.flagsState(.combinedSessionState)` and synthesise the matching modifier downs. On capture end, send `r`, as the web client does on `window.blur`                                                                                                                             |

### 2.3 Capturing system shortcuts

PR #121's `KeyCapture.swift` already solves this, and the native client should reuse it
as is:

- A local `NSEvent` monitor keeps ⌘W/⌘Q/⌘T away from the app's own menus while
  capturing. This needs no permission.
- With Accessibility permission, a `CGEvent` tap at `.cgSessionEventTap` /
  `.headInsertEventTap` takes every key and `flagsChanged` event while a viewer is
  frontmost and capturing. It marks the event and re-posts it to its own pid, which
  skips the system's hotkey matching, so ⌘Tab, ⌘Space, Mission Control, the screenshot
  keys and Raycast/Alfred reach the app.
- It re-enables itself after `tapDisabledByTimeout`.
- ⌃⌥K toggles capture.

Known limits, for the doc and the onboarding screen:

- **Secure Event Input** (a password field focused anywhere, or Terminal's "Secure
  Keyboard Entry") stops event taps from seeing keys. Detect it with
  `IsSecureEventInputEnabled()` and show a badge.
- **Not interceptable:** the Globe/Fn key's system actions, Touch ID and power,
  Force Quit (⌥⌘⎋), and the ⌃⌘Q lock screen. Treat those as the Mac's.
- **No App Sandbox.** An active (filtering) tap needs Accessibility, which a sandboxed
  app can't have. That rules out the Mac App Store; ship with Developer ID (§7).
- **Fallback without permission:** in native full screen,
  `NSApplication.presentationOptions` with `.disableProcessSwitching` (plus
  `.hideDock`) blocks ⌘Tab. Spotlight still wins.
- **Escape hatches the tap never forwards:** ⌃⌥K (release), ⌃⌥1…9 (switch machine) and
  ⌃⌥0 (back to the Mac). All configurable.

### 2.4 Modifier mapping per target OS

Today `keyboard.ts` `modifierKeysym()` does this:

- **Remote Mac:** ⌘ → Super (which the Mac server turns back into Command), ⌃ → Control.
- **Remote Linux/Windows:** both ⌘ and ⌃ become Control. A Mac viewer **can't send the
  Super/Windows key at all.**

The native client makes this a per-machine profile, chosen automatically from
`hello.os` and editable:

| Mac key                     | "Mac-like" profile (default for Linux and Windows)                                   | "PC keyboard" profile | Remote Mac |
| --------------------------- | ------------------------------------------------------------------------------------ | --------------------- | ---------- |
| ⌘                           | Control (copy, paste and save work by muscle memory)                                 | Super / Win           | Command    |
| ⌃                           | Control (so ⌃C still interrupts a terminal)                                          | Control               | Control    |
| ⌥                           | Alt (menu accelerators). Configurable: "⌥ types special characters"                  | Alt                   | Option     |
| Right ⌘                     | Super / Win (the missing key)                                                        | Super / Win           | Command    |
| ⌘Tab (held ⌘, repeated Tab) | **Alt+Tab**: Alt is pressed on the first Tab and held until ⌘ goes up                | Super+Tab             | ⌘Tab       |
| ⌘Space                      | A Super tap (GNOME Activities, KDE launcher, Windows Start)                          | Super+Space           | ⌘Space     |
| ⌘Q                          | Alt+F4 (opt-in)                                                                      | Super+Q               | ⌘Q         |
| ⌃← / ⌃→ (Spaces)            | Switch workspace: Ctrl+Win+←/→ on Windows, Super+PgUp/PgDn on GNOME, Ctrl+F1… on KDE | Ctrl+←/→              | ⌃←/→       |

The ⌘Tab → Alt+Tab translation is a small state machine, unit tested in `VoxlKit`.
While ⌘ is down, keys with a translation rule replace the synthesised Control with
their own modifier. Everything else keeps "⌘ = Control".

### 2.5 IME and text

Two modes per machine:

- **The Mac's input method** (default). The view implements `NSTextInputClient`. With
  an input method active (`TISCopyCurrentKeyboardInputSource` reports a non-keyboard
  layout), keys go through `interpretKeyEvents`.
  - Marked text shows in a small overlay near the remote pointer, since voxl doesn't
    report the remote caret.
  - `insertText` sends each character as `k,0x01000000+cp` down/up, as
    `keyboard.ts` `typeText()` does on `compositionend`. Every server already types
    those: X11 through scratch keycodes, Mac through `CGEventKeyboardSetUnicodeString`,
    Windows through `KEYEVENTF_UNICODE`.
- **The remote's input method** (ibus, fcitx, Windows IME). Every key goes raw, and the
  remote composes.

Dead keys and ⌥ characters on Latin layouts follow the ⌥ setting above: either the
composed character goes as a Unicode keysym, or ⌥ goes as Alt. #119 (AltGr from a
Windows viewer) shows this is a real source of bugs. Test matrix: US, ABC Extended, a
German layout, Russian, Japanese (Kotoeri), Korean.

### 2.6 Pointer, scroll and trackpad

- **Position:** `m,x,y` in desktop pixels, mapped from view points through the current
  fit (the inverse of the renderer's transform). Coalesce moves to one per display
  refresh, as the web client sends at most one per pointer event.
- **Buttons:** `b,1/2/3` for left, middle and right, and `b,8/9` for back and forward.
  A ⌃-click on a remote Mac stays ⌃-click; for Linux and Windows a ⌃-click becomes a
  right click, as an option.
- **Trackpad scrolling:** `NSEvent.hasPreciseScrollingDeltas`, sent as
  `sp, -scrollingDeltaX·k, -scrollingDeltaY·k` with k = desktop pixels per view point.
  The sign is flipped because AppKit's positive delta moves content down, while voxl's
  positive dy scrolls down (WebKit's `deltaY = -scrollingDeltaY` does the same).
  - Forward momentum-phase events too. None of the servers synthesise inertia from
    injected scrolling.
- **Mouse wheels** (not precise): one `sp` of `--scroll-px-per-notch` per notch.
  Changing the default profile to send `s,0,±1` would give true notch semantics on
  Windows and stock X11.
- **Pinch:** opt-in, as Ctrl+wheel on Linux and Windows (zoom in most apps). Nothing
  for a remote Mac.
- **Stock Xorg is coarse.** On a Pi running its real Xorg desktop, trackpad scrolling
  comes out in 180 px steps (§2.1). The fixes are server-side: Xvfb with the patch,
  Xorg rebuilt with the same patch, or a uinput device with `REL_WHEEL_HI_RES` (§6.1).

---

## 3. Retina and dynamic resolution

### 3.1 What the server offers

- **Linux:** with `--enable-resize`, `sz,w,h` goes to `screen::fit` (clamped to
  [640×480, the screen's maximum], width a multiple of 8, height even) and a RandR mode
  is created for it.
  - This was built for Xvfb, which takes any size up to its start size. On a physical
    output (a Pi's HDMI), custom modes may fail or not suit the monitor. #135 is a
    related RandR retry loop, and open PR #142 cleans up leftover modes.
- **macOS and Windows:** the largest **fixed display mode** that fits (open PR #153
  picks by shape). Windows only offers modes up to 2560×1600 (`MAX_PIXELS`); the Mac's
  automatic capture scale is capped by `--max-capture-pixels` (4,096,000).
- **`hello.resize.scale`:** desktop pixels per CSS pixel. That's 1.5 by default on
  Linux (a 144 DPI Xvfb), the capture scale on a Mac, and the display scaling on
  Windows. The web client sends `round(window CSS px × scale)`.
- **One viewer at a time should own the size** (#152 and #143 are open). With one Mac
  client per server this is moot, unless a browser tab is also connected.

### 3.2 What the native client asks for

For a viewer whose content area is P points on a screen with backing scale B:

- **Crisp (default):** request `P × B` pixels. One desktop pixel per physical pixel:
  text is as sharp as on a local display, and the renderer does a 1:1 nearest blit. For
  sensible UI sizes the **remote's own UI scale should be B** (200% on Windows,
  "Scale 200%" on GNOME, 2 on KDE). The client says so in a one-time hint and can read
  `hello.resize.scale` to tell whether it's already set.
- **Matched:** request `P × hello.resize.scale`, the web client's behaviour. UI
  elements keep the size the server is configured for, and the result is scaled to the
  drawable.
- **Fixed:** no `sz`. The remote keeps its size and the client scales to fit.

**A per-machine pixel budget caps every request.** The renderer upscales whatever
remains, so text gets slightly soft instead of the stream stuttering.

| Machine   | Suggested budget                                                                     |
| --------- | ------------------------------------------------------------------------------------ |
| Pi 4      | 1920×1080 at 30 fps (1600×900 if motion matters)                                     |
| Pi 5      | 1920×1080 at 60 fps, 2560×1440 at 30                                                 |
| Framework | 3840×2160 (x264 on 16 cores manages it; Windows needs `MAX_PIXELS` raised or a flag) |
| Any Mac   | `--max-capture-pixels`                                                               |

A full-screen 4K monitor at "looks like 1920×1080" is 3840×2160, about 8.3 MP: twice
the 2560×1600 benchmark, so roughly 4 cores of x264 at full motion. The Framework can
afford that; the Pi can't.

When `hello` comes back with a size other than the one requested (a fixed mode, a
clamp), aspect-fit it with letterboxing and don't ask again until the window changes.
That avoids the `sz` ↔ `hello` ping-pong #135 shows.

### 3.3 Per-monitor full screen

- **A window per machine**, and each window may live on either external monitor or the
  MacBook panel.
- **Watch for screen changes.** On `NSWindow.didChangeBackingPropertiesNotification`
  and `didChangeScreenNotification` (dragged to the non-Retina monitor, B 2 → 1), and
  at the end of a live resize, debounce 250 ms (as `resize.ts` does), then recompute
  and send `sz`. Update `CAMetalLayer.contentsScale` and `drawableSize`, snapped to
  whole pixels (and to stripe boundaries, as `video.ts` snaps its height).
- **Two kinds of full screen:**
  - **Native full screen** (its own Space; ⌃← and ⌃→ go to the remote when captured).
  - **Pin to display**: a borderless window covering `NSScreen.frame` on a chosen
    monitor. There's no Space animation, it stays when the app isn't frontmost, and it's
    restored at launch.
  - "Pi on the left monitor, Framework on the right, macOS on the laptop panel" is two
    pinned windows.
- **Pacing:** each window's renderer uses `NSView.displayLink(target:selector:)`
  (macOS 14+), so pacing follows that screen: 120 Hz ProMotion on the panel, 60 Hz on
  most externals.

---

## 4. Multi-machine UX

### 4.1 Windows and sidebar

- **The main window** is an `NSSplitViewController`.
  - The sidebar lists every machine: name, OS icon from `hello.os`, a live thumbnail,
    and a status dot (online, latency from the ping RTT, fps, "Secure Input on",
    "server outdated").
  - The detail pane shows the focused machine.
  - Drag a machine onto a monitor (or use the context menu "Pin to Display ▸") to pin
    it.
- **Machine store:** id (from `hello.id` once it exists, otherwise the certificate
  pin), name, endpoints (LAN IP, Tailscale IP, MagicDNS name), certificate pin, Keychain
  reference for the token or password, and per-machine settings (modifier profile, IME
  mode, scaling mode, pixel budget, warm or cold).
- **A menu bar extra** lists machines for quick switching and shows which one has the
  keyboard.

### 4.2 Discovery

- **Bonjour:**
  - Servers advertise `_voxl._tcp` (a server change: the pure-Rust `mdns-sd` crate,
    which also works on Windows with no Bonjour service) with TXT records
    `id=<uuid> fp=<first 16 hex of the certificate SPKI SHA-256> os= v=<proto> pair=1`.
  - The client browses with `NWBrowser`. It needs `NSBonjourServices = [_voxl._tcp]`
    and `NSLocalNetworkUsageDescription` in Info.plist, since macOS 15's Local Network
    privacy prompt applies to Mac apps.
  - Connect to the resolved **IP**, which `access.rs` accepts without `--allowed-hosts`.
  - Until servers advertise, `avahi-publish-service` in a unit file or `dns-sd -R`
    works as a stopgap with no code.
- **Tailscale:** #121's `Discovery.swift` already lists tailnet peers through the
  `tailscale` CLI (`status --json`) and probes ports 6443 (`tailscale serve --https`),
  443 and 6901 (`--tls`). Reuse it. Peers appear with their 100.x address.
- **Manual:** paste an address or a voxl sign-in link (`…?token=`), as #121's `--add`
  does.

### 4.3 KVM-style switching

- **Hotkeys:** ⌃⌥1…9 focus machine N (raise its window or pinned display, capture
  keyboard, `au,1` there and `au,0` elsewhere). ⌃⌥0 returns to the Mac (release capture,
  hide the cursor overlay). ⌃⌥←/→ go to the previous or next machine.
- **Focus follows the pointer** across pinned displays (opt-in). Moving onto a pinned
  monitor makes that machine's window key and moves keyboard capture with it. That's
  most of a hardware KVM with no hotkey.
- **On switch:** send `r` (release all keys and buttons) to the machine being left, so
  no modifier stays stuck. The web client does the same on blur.

### 4.4 Shared clipboard and drag and drop

- **Clipboard:** text through `c,` and `{t:'clip'}`; images through `0x11` and `0x04`
  (PNG). Rich text, HTML and files aren't carried, and that's a protocol limit to note
  rather than fix now.
  - The client sends the Mac's clipboard to a machine **when the user acts**: on
    switching to it and on ⌘V. That reads `NSPasteboard` on user intent instead of
    polling, which matters as macOS adds pasteboard privacy prompts.
  - A remote copy lands on the Mac's pasteboard immediately (no user-gesture limit, as
    in #121).
  - Pi → Framework goes through the Mac: copy on one, switch, paste.
  - `--enable-clipboard=in|out|false` on a server is honoured, since it simply never
    sends or accepts.
- **Drag and drop:**
  - **Mac → machine:** drop files on a viewer → `PUT /files/upload` into
    `files.dir`. On X11 servers (`files.drop`), use the drop protocol (`/files/drop/start`
    with the drop point, uploads with the batch header, then `/files/drop`), so the file
    lands in the app under the pointer.
  - **Machine → Mac:** a "Files" panel built on `/files/list` and `/files/download`,
    with drag out as `NSFilePromiseProvider`. Dragging out of a remote app's own UI
    isn't possible without remote drag-source support, which no backend has.

### 4.5 Stretch: edge crossing like Universal Control

- **Pinned displays already give the common case.** Moving the Mac's pointer from the
  laptop panel onto a monitor showing the Pi _is_ moving to the Pi.
- **Real edge crossing** means driving a machine through its **own** monitor, with
  video off and input only, as Universal Control, Barrier and Deskflow do. That needs:
  - **On the client:** at the configured screen edge, hide the cursor and pin it with
    `CGAssociateMouseAndMouseCursorPosition(false)`, then send relative motion.
  - **On the server:** a relative-motion command (`mr,dx,dy`), and pointer position or
    edge-hit reports so the Mac knows when the pointer leaves the far side. None of the
    backends report the pointer position today. X11 can (XQueryPointer and XI2 raw
    events), Windows can (`GetCursorPos`), Wayland through libei can't (absolute
    position is the compositor's).
  - A layout editor (machines placed around the Mac's screens).
- If the owner keeps a monitor cabled to a machine, consider recommending Deskflow for
  input-only use and keeping voxl for video, rather than rebuilding it.

---

## 5. Pairing and security

### 5.1 Today

- **The password:** `--basic-auth-password`, `VOXL_PASSWORD`, or a fresh random 128-bit
  one at **every start**. The sign-in link is `?token=<password>`. With a generated
  password, a reboot locks out every saved client, so a boot-time service needs a fixed
  one.
- **One shared secret** for every viewer, with no per-device revocation. It's sent on
  every request (fine over TLS) and accepted in the query string (it can end up in
  proxy logs and browser history).
- **TLS:** `--tls` makes a self-signed ECDSA certificate once (rcgen, valid until 4096)
  and keeps it in `tls_dir()` (`~/.config/voxl` or `%LOCALAPPDATA%\voxl`). The key is
  stable across restarts, which is ideal for pinning. Without TLS the server speaks
  plain HTTP, and on macOS and Windows it listens on `127.0.0.1` unless given `--addr`.
- **`access.rs`** blocks DNS rebinding and cross-site pages. It doesn't stand in for
  authentication.

### 5.2 Proposal: PIN pairing, certificate pinning, per-device tokens

```
Mac app                                         voxl (with --pairing)
  │  TLS (any certificate), record SPKI hash ───────▶│
  │  GET /pair/info  ◀─ {id, name, os, version, fp}  │   (public, no secrets)
  │                                                  │   user runs `voxl pair` (SSH) or
  │                                                  │   presses "Pair" in a tray/notification:
  │                                                  │   shows a 6-digit PIN, valid 2 min
  │  POST /pair/start {spake2_A, client_name, nonce}▶│   (5 tries per PIN, then a new PIN)
  │  ◀─ {spake2_B, nonce}                            │
  │  both derive K = SPAKE2(PIN); transcript binds   │
  │  SPKI hash ‖ client name ‖ nonces                │
  │  POST /pair/finish {confirm_A} ─────────────────▶│   checks confirm_A
  │  ◀─ {confirm_B, Enc_K(device_token)}             │   stores SHA-256(token), name, created
  │  checks confirm_B; Keychain ← (SPKI pin, token)  │
```

- **Why a PAKE (SPAKE2 or CPace)** rather than "send the PIN": a 6-digit PIN is about 20
  bits.
  - With a PAKE, a man in the middle at first contact gets **one online guess per
    attempt** (5 in a million) and nothing to brute-force offline.
  - Binding the SPKI hash into the transcript means a successful pairing also proves the
    pinned certificate is the server's.
  - Rust: the `spake2` crate (RustCrypto). Swift: CryptoKit has the primitives (P-256 /
    Curve25519, HKDF, HMAC), and SPAKE2 is about 150 lines, or vendor a small audited
    implementation.
- **After pairing:**
  - The client pins the SPKI in Network.framework's
    `sec_protocol_options_set_verify_block` (and in a `URLSession` delegate for HTTP).
    Host names don't matter, so LAN IPs, Tailscale IPs and DHCP changes all just work.
  - It authenticates with `Authorization: Bearer <device token>`. `login.rs` `admits()`
    accepts device tokens alongside the existing password, so browsers and scripts keep
    working unchanged.
- **Management:**
  - `voxl devices` lists paired devices (name, last seen); `voxl devices revoke <name>`
    revokes one. The file sits next to the certificate.
  - `--pairing=false` turns the endpoints off.
  - `--require-pairing` refuses the shared password over the network (it stays allowed
    on localhost for scripts).
- **Where the PIN shows:**
  - Headless Pi: `ssh pi voxl pair`, which talks to the running server over a local
    socket, or the journal.
  - Desktops: a notification (`notify-send`, a Windows toast) or a tray item.
  - A server with a screen can also show the PIN as an on-screen overlay once there's
    a UI for it, but that's not needed.
- **mTLS with per-device client certificates** is the stronger long-term option. rustls
  supports client-certificate verifiers, but it complicates coexisting with browsers.
  Tokens first, mTLS later if wanted.
- **Hardening that comes with it:** rate-limit `/pair/*` and failed logins; never log
  tokens; leave the "open …?token=" line out when `--require-pairing` is on.

### 5.3 The Tailscale story

Tailscale complements pairing rather than replacing it.

1. **Transport.** Run voxl on the tailnet address (`--addr=100.x.y.z`), or on
   `0.0.0.0` with the OS firewall limited to `tailscale0`. That gives WireGuard
   encryption and reachability away from home. Keep pairing anyway: tailnet ACLs often
   include other people's devices.
2. **Certificates.** `tailscale serve --https=6443 http://127.0.0.1:6901` gives a real
   `*.ts.net` certificate (#121's recommended setup). The server then needs
   `--allowed-hosts=<name>.<tailnet>.ts.net`, because the `Host` is a name. Normal TLS
   validation works, and the client can still pin.
3. **Identity (later, optional).** A `--trust-tailscale=<user or tag>` mode in which
   voxl asks tailscaled's LocalAPI `whois` for the peer address and admits matching
   users without pairing. This is a server change and a convenience only.

---

## 6. Server gaps for this setup

### 6.1 Wayland: what exists, and what's missing

`main` has **no Wayland code**: no PipeWire, portal or libei. The README's FAQ says it's
"being worked on". There are two open PRs:

- **#139 (draft):** an opt-in `portal` cargo feature, `--backend portal`, built on the
  XDG desktop portal.
  - RemoteDesktop and ScreenCast sessions, with `persist_mode 2` and a restore token
    saved between runs.
  - PipeWire video (BGRx/BGRA over shared memory, with damage rectangles) and the cursor
    as metadata, so clients draw it as on X11.
  - libei input through `ConnectToEIS`.
  - Clipboard through `ext-data-control`, audio and microphone through the PulseAudio
    protocol, and a KDE virtual output for `--enable-resize`.
  - **Tested on KDE Plasma 6.8 only. GNOME untried. wlroots desktops get no input,
    because there's no RemoteDesktop portal.** It needs Rust 1.89.
- **#78:** view-only capture through `ext-image-copy-capture-v1` (wlroots and labwc),
  with no input, clipboard or resize. Its numbers on a 4-vCPU VM: about 60 fps for
  sparse updates, as on X11, but about 55 fps and 31 ms for scrolling (X11: 60 fps,
  19 ms), and **14% of a CPU** to watch an idle screen (X11: 1.5%).

Per desktop:

| Desktop                                   | Capture                                            | Input                                                                                                                                                                                                                                                     | Clipboard                                                                                                                      | Unattended at boot                                                                                                                                                                                                                      |
| ----------------------------------------- | -------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| KDE Plasma 6 (Framework)                  | Portal + PipeWire (#139, tested)                   | libei through the portal (#139)                                                                                                                                                                                                                           | `ext-data-control` (#139)                                                                                                      | The restore token avoids the prompt after the first grant; needs autologin; the lock screen is visible and takes input (#139 README)                                                                                                    |
| GNOME 47+ (Framework)                     | Portal + PipeWire (#139, **untested**)             | libei through the portal (**untested**)                                                                                                                                                                                                                   | **GNOME has no data-control protocol.** Use the portal Clipboard interface (RemoteDesktop sessions, xdg-desktop-portal ≥ 1.18) | Check whether GNOME keeps RemoteDesktop restore tokens. The alternative is Mutter's own `org.gnome.Mutter.RemoteDesktop`/`ScreenCast` D-Bus APIs (what gnome-remote-desktop uses): no prompt, headless virtual monitors, but GNOME-only |
| labwc / Wayfire (Raspberry Pi OS default) | #78 (`ext-image-copy-capture`) or `wlr-screencopy` | **No portal.** Use the `zwlr_virtual_pointer_v1` and `zwp_virtual_keyboard_v1` protocols (what wayvnc, Pi OS's own VNC, uses), or uinput                                                                                                                  | `wlr-data-control`                                                                                                             | Pi OS autologins to the desktop by default                                                                                                                                                                                              |
| Any compositor                            | n/a                                                | **uinput fallback**: `/dev/uinput` virtual keyboard, absolute tablet and hi-res wheel. Works under any compositor, gives smooth scrolling, needs a udev rule, and keysyms must be mapped to keycodes through the session's xkb keymap (#139 has `xkb.rs`) | n/a                                                                                                                            | Works before login too, but then it's a system service with root-equivalent input                                                                                                                                                       |

What's needed beyond #139 for this owner:

1. **GNOME testing and fixes:** portal clipboard, restore-token behaviour, cursor
   metadata.
2. **Service mode:** a systemd user unit tied to `graphical-session.target` (the portal
   needs the session bus), with the restore token in place before the first unattended
   boot.
3. **A documented Pi path:** X11 or Xvfb, see below.
4. **CI on a nested compositor:** `kwin_wayland --virtual`, as #139 describes.

The portal can't capture the GDM or SDDM login screen, so a Linux Framework needs
autologin, plus a lock screen voxl can see once in the session.

**For the Pi, avoid Wayland altogether.** voxl's best-supported paths are X11 ones:

1. **Pi drives a monitor and the owner wants that same desktop:** switch Pi OS to X11
   (`raspi-config` → Advanced Options → Wayland → X11) and run voxl against `:0`. This
   uses `main`, unchanged. The costs: coarse trackpad scrolling (stock Xorg has no XTEST
   scroll axes), unreliable dynamic resolution on HDMI, and GetImage copies (§6.2).
2. **Pi used only through voxl (likely, once there's no HDMI switching):** Pi OS Lite,
   or the desktop image with the session disabled, plus **Xvfb `-shmem`** (the patched
   one, `xvfb.nix`) and a lightweight desktop (Xfce, or LXDE as in Pi OS). That's
   zero-copy capture, exact dynamic resolution and smooth scrolling: what the benchmarks
   measure.
3. **Keep labwc:** #78 for video plus virtual-pointer and virtual-keyboard input. Least
   mature; only if the owner insists on Wayland on the Pi.

### 6.2 ARM64 and the Raspberry Pi: build, packaging, performance

**Build.** Nothing in voxl is x86-specific:

- `build.rs` uses pkg-config for x264, libyuv and opus, and libyuv and x264 both have
  NEON paths.
- On Raspberry Pi OS (Debian, 64-bit), the dependencies are all packaged:
  `apt install libx264-dev libyuv-dev libopus-dev libpulse-dev libclang-dev pkg-config esbuild`,
  plus rustup, then `cargo build --release`.
- **The OS has to be 64-bit**, which open question 1 confirms. A 32-bit armhf build is
  untested and not worth supporting.

Packaging gaps:

- `flake.nix` and `default.nix` only list `x86_64-linux`. Add `aarch64-linux`; nixpkgs
  builds x264 and libyuv there.
- **Prebuilt binaries don't exist** (#125). Add a release job on GitHub's arm64 Linux
  runners that builds a `.deb` (`cargo-deb`) with **patched x264 linked statically**
  (Debian's libx264 is stock), the unit file from §6.3, and a postinst that leaves the
  service disabled.
- **The x264 patches** (`patches/x264/0001–0006`) are portable C that calls x264's own
  copy routines; the NEON `plane_copy` on aarch64 needs less alignment than 0006 assumes
  for AVX-512. But their bit-exactness claims were only checked on x86, so add a CI step
  that encodes the same sequence patched and unpatched on aarch64 and compares the
  bytes.
- **Pick `--encoder-threads` by hand:** the default is `min(4, ncpu/4)`, which is
  **1 on a 4-core Pi**. Set 3 (Pi 5) or 4 (Pi 4) so a frame isn't encoded on one core.

**Expected performance.** These are estimates to confirm in Phase 0 with
`bench/cpu.sh` and `?stats`, not measurements. Method:

- **The measured base** (README, 16-vCPU EPYC 9334 VM, Zen 4, patched x264 ultrafast,
  X server included): 2560×1600 full-screen motion takes **2.00 cores**, browser
  scrolling **1.44**, a 1080p animation inside the 1600p desktop **1.54**. At 60 fps
  for all three.
- **Scaled to area:** a 1920×1080 desktop is 0.51× the pixels of 2560×1600, so on that
  CPU about 1.0 core for full-screen motion and 0.75 for scrolling.
- **Per-core ratio:** x264 ultrafast on a Cortex-A76 at 2.4 GHz (Pi 5) is assumed about
  3–4× slower than a Zen 4 core with AVX2/AVX-512, and a Cortex-A72 at 1.5–1.8 GHz
  (Pi 4) about another 2× slower.
- **The damage patches:** at 2560×1600, a 256×256 change encodes in 2.80 ms instead of
  4.26 (−34%; the stream stays bit-for-bit the same). Typing, terminals and small UI
  changes are mostly constant macroblocks, so they scale with the changed area, not the
  screen size.

| Workload at 1920×1080           | Pi 5 (4× A76, no H.264 encoder)             | Pi 4 (4× A72, has an H.264 encoder)                         |
| ------------------------------- | ------------------------------------------- | ----------------------------------------------------------- |
| Idle                            | ~0 (damage-driven; X11 idles at 0.00 cores) | ~0                                                          |
| Typing, terminal, small changes | 60 fps at ~0.5–1 core                       | 60 fps at ~1–1.5 cores, maybe 30–45 fps on heavier repaints |
| Browser scrolling               | ~40–60 fps at ~2.5–3 cores                  | ~20–30 fps, CPU-bound                                       |
| Full-screen video or animation  | ~30–40 fps at all 4 cores                   | ~15–20 fps                                                  |
| 2560×1440                       | Typing fine; scrolling ~25–35 fps           | Not recommended                                             |

Two Pi-specific costs on top of this:

- **Capture on real Xorg:** without `-shmem` Xvfb, voxl uses MIT-SHM GetImage. On the
  Pi's KMS/glamor X server that can mean a GPU readback of each damaged band. Measure it
  in Phase 0 (`/stats` `grab_us_total`). If it hurts, try Xorg without glamor, or
  option 2 above (Xvfb).
- **Thermals:** a Pi 5 at 4 cores for long needs the active cooler, or it throttles.

**Recommendation:** Pi 5 at 1080p60 for desktop work. Pi 4 at 1080p30 (`--framerate=30`)
or 1600×900. Both with `--encoder-threads` set by hand and `--max-kbps` around 15000 on
Wi-Fi. A Pi 4's hardware encoder is discussed in §6.5.

### 6.3 Running at boot

| OS                     | Today                                                                                                                                                      | Plan                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| ---------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Linux, X11 desktop     | Nothing shipped                                                                                                                                            | A systemd **user** unit started with the graphical session (below). The session has to export `DISPLAY` and `XAUTHORITY` to the user manager: GNOME and KDE do; Pi OS's X11 session may need `dbus-update-activation-environment --systemd DISPLAY XAUTHORITY` or an XDG autostart entry instead                                                                                                                                                                                                                                                                                  |
| Linux, Xvfb (headless) | Nothing shipped (the bench scripts do it by hand)                                                                                                          | A user unit for Xvfb `-shmem`, one for the desktop, one for voxl, with `loginctl enable-linger` so they start without a login                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| Linux, Wayland         | #139 only                                                                                                                                                  | A user unit in `graphical-session.target` (needs the session bus); autologin; restore token granted once by hand                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| macOS (any Mac target) | README: launchd with `KeepAlive` (voxl exits when the display sleeps)                                                                                      | A LaunchAgent (not a daemon: ScreenCaptureKit needs the GUI session), Screen Recording and Accessibility granted to the signed binary. Not needed for this setup                                                                                                                                                                                                                                                                                                                                                                                                                  |
| Windows                | README: "start it in the user's session (not as a service)". `win/mod.rs` already follows the input desktop with `OpenInputDesktop` when it runs as SYSTEM | A **service wrapper** (`voxl.exe --service`, or a small `voxl-service.exe`) running as LocalSystem that launches voxl in the active console session with a SYSTEM token (`WTSGetActiveConsoleSessionId`, `DuplicateTokenEx` + `SetTokenInformation(TokenSessionId)`, `CreateProcessAsUserW` on `winsta0\default`) and relaunches it on session changes. That's how Sunshine and RustDesk do it, and it makes the lock screen, UAC prompts and elevated windows reachable. #126 (input stops when Task Manager opens) is UIPI: a non-elevated process can't drive elevated windows |

```ini
# ~/.config/systemd/user/voxl.service (X11 desktop or Xvfb; for Wayland add --backend portal)
[Unit]
Description=voxl desktop streaming
PartOf=graphical-session.target
After=graphical-session.target

[Service]
EnvironmentFile=%h/.config/voxl/env   # VOXL_PASSWORD=…, until pairing exists
ExecStart=/usr/bin/voxl --addr=0.0.0.0 --tls --enable-resize --encoder-threads=3
Restart=always
RestartSec=2

[Install]
WantedBy=graphical-session.target
```

A voxl running as SYSTEM, exposed to the network, makes pairing (§5) and binding to the
LAN or tailnet address mandatory rather than nice to have.

### 6.4 Headless or unplugged machines

Once HDMI switching is gone, the Pi and the Framework may lose their monitors.
**Keeping them cabled to the monitors' other inputs usually keeps hotplug detection
alive.** But a monitor that powers down or deep-sleeps an unused input can drop the
display, which voxl sees as a geometry change (X11 rebuilds capture; on Windows, #136
describes DXGI timing out on a headless VM).

| Machine                  | Without a monitor                                                                                                                                                                                                                                                           |
| ------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Pi (X11 on HDMI)         | KMS turns the output off. Force it with `video=HDMI-A-1:1920x1080@60D` on the kernel command line, or use an **HDMI dummy plug** (about $10). Better still, Xvfb (§6.1 option 2), which needs no display at all                                                             |
| Framework, Windows       | DXGI needs an active display. Use an **HDMI or DisplayPort dummy plug**, or an IddCx virtual display driver (open-source "Virtual Display Driver"), which also gives arbitrary modes for dynamic resolution. Set "turn off display: never" to avoid #136's display-off case |
| Framework, KDE Wayland   | #139's virtual output (`--enable-resize`) is a virtual screen; the physical one can be absent                                                                                                                                                                               |
| Framework, GNOME Wayland | Mutter virtual monitors (`RecordVirtual`, or the portal's virtual source type) or gnome-remote-desktop's headless mode                                                                                                                                                      |
| Any Mac target           | voxl wakes a sleeping display (#122). A truly headless Mac needs a dummy plug                                                                                                                                                                                               |

### 6.5 Hardware encoding

| Option                                                | Where it stands                                                                             | Verdict for this setup                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| ----------------------------------------------------- | ------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| VideoToolbox on Mac servers                           | #114 (`--encoder=videotoolbox`, x264 fallback), #147 (ScreenCaptureKit NV12 straight to VT) | Doesn't matter here: the MacBook is the viewer and decodes with VT anyway. Worth it once a Mac is a target                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| NVENC on Windows                                      | #134 (D3D11 zero-copy, `--encoder=auto` on Windows)                                         | Not applicable: the Framework Desktop has an AMD GPU                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| AMD VCN on the Framework (Ryzen AI Max, Radeon 8060S) | Nothing exists (#80 asks)                                                                   | **Not worth it at first.** 16 Zen 5 cores run x264 at 2560×1600 for about 2 cores of full motion, or roughly 4 at 4K. Worth it later for 4K/5K at 60 with quiet fans. It would plug into the `--encoder` abstraction #114 and #134 introduce: **VAAPI** on Linux (Mesa radeonsi, zero-copy from PipeWire DMA-BUF), **AMF** or the Media Foundation H.264 MFT on Windows. What it costs: x264's damage skipping (`mb_info`), paint-over CRF bursts and voxl's fine rate control mostly don't carry over, so text quality per bit drops. Measure before adopting it |
| Pi 4 H.264 encoder (V4L2 M2M, `bcm2835-codec`)        | Nothing exists                                                                              | An option only if a Pi 4 is too slow at 1080p: an `--encoder=v4l2m2m` with up to about 1080p30, coarse rate control, keyframes on request through a V4L2 control. **The Pi 5 has no H.264 encoder**: x264 is the only path there                                                                                                                                                                                                                                                                                                                                  |

---

## 7. Where the code lives, build, signing, updates

**The same repo, in `clients/macos/`**, as #121 already does:

- The protocol has no version today, and `protocol.ts`, `server.rs` and the server
  tests' `ALL` list change together. A client in the same repo changes in the same PR.
- The macOS CI runner already exists.
- **Licence:** the client links no x264, so it stays MIT. Server binaries are GPL-2.0
  because of x264 (README). Keep them separate artifacts.

Layout:

```
clients/macos/
  Package.swift              # VoxlKit (library) + VoxlApp (executable), Swift 6, macOS 14+
  Sources/VoxlKit/…          # Transport, Protocol, Video, Audio, Clipboard, Files, Pairing, Discovery
  Sources/VoxlApp/…          # AppKit UI, KeyCapture (from #121), Settings (SwiftUI is fine here)
  Tests/VoxlKitTests/…       # protocol, assembler, key mapping, ⌘Tab state machine, recorded streams
  Fixtures/                  # recorded WebSocket sessions (see Testing)
  build.sh                   # app bundle, codesign, notarize, DMG
```

- **What to do with #121:** land its non-web parts (`KeyCapture`, `Discovery`,
  `Connection`/Keychain, `Health`, `Thumbnails`, the overlay and toolbar) as the
  starting point, and replace `ViewerWindow`'s WKWebView with `StreamView`. Ask the
  author and the maintainers whether to merge #121 first as the web-view viewer (useful
  for files, microphone and display picker parity in the meantime), or to fold it in.
- **Minimum macOS 14:** for `NSView.displayLink` and Swift 6 concurrency. The owner's
  MacBook Pro runs something newer anyway.
- **Signing and notarization:** a Developer ID Application certificate, hardened
  runtime, **no App Sandbox** (Accessibility, §2.3).
  - Entitlements: none for networking, since an app outside the sandbox needs none.
    Add `com.apple.security.device.audio-input` (hardened runtime) if the microphone is
    added.
  - Info.plist: `NSLocalNetworkUsageDescription`, `NSBonjourServices`, an Accessibility
    usage string in onboarding.
  - Then `xcrun notarytool submit --wait` and `xcrun stapler staple`, and a DMG through
    `hdiutil`.
  - In CI: a `macos-client` job builds and tests `VoxlKit` on PRs touching
    `clients/macos/`. A tag `macos-v*` signs and notarizes with repository secrets
    (Developer ID p12, App Store Connect API key) and attaches the DMG to the GitHub
    release.
  - Personal use only: ad-hoc signing works, but macOS asks for Accessibility again
    after every rebuild.
- **Auto-updates:** Sparkle 2 with an EdDSA-signed appcast published from the same
  release job. Servers update through their packages (`.deb` for the Pi, MSI or winget
  for Windows, Homebrew for Macs; #125). The app reads `hello.version` and shows
  "server outdated" with the command to update.
- **Testing:**
  - Unit tests for parsing, the assembler, acks and key translation.
  - **Recorded-stream tests:** a Linux CI job runs voxl on Xvfb with `bench/loadgen`,
    records the raw WebSocket session to a fixture, and the macOS job feeds it through
    VoxlKit's decoder, checking frame count, marker values and colours.
  - **Latency:** the bench's marker method (`bench/nclient.py` reads the marker drawn by
    `loadgen`) measures draw-to-decode for the native client, so its numbers sit next
    to the README's.
  - **Input:** `bench/macos/input.js` and `bench/keytest.sh` already check typing and
    shortcuts on the remote side. Drive them from the native client by hand per release.

---

## 8. Phased plan

Effort is for one engineer who knows Swift and Rust, full time. Ranges cover unknowns
such as the Pi model and Framework OS (§9).

### Phase 0: validate with browser tabs (1–2 days)

What to do:

- **Pi:** 64-bit OS, switch to X11 (or set up Xvfb), build voxl, run
  `voxl --addr=0.0.0.0 --tls --enable-resize --encoder-threads=3` with `VOXL_PASSWORD`
  set.
- **Framework on Windows:** `voxl.exe --addr=0.0.0.0 --tls`.
- **Framework on KDE:** build #139 with `--features portal` and try `--backend portal`.
- **Framework on GNOME:** the same, and record exactly what fails.
- **On the Mac:** one Chrome window per machine at `https://<ip>:6901/?stats`, one per
  monitor, full screen, Keyboard Lock on (`fstest.mjs`).

Measure with `?stats` (fps, decode, pipeline) and `/stats`, plus `bench/cpu.sh <pid> 30`
on each server: idle, typing, browser scrolling, a full-screen video, at the monitors'
real sizes.

Acceptance:

- All machines viewable and usable at the same time from the Mac.
- A table of measured fps and CPU per machine and workload, replacing §6.2's estimates.
- A list of what breaks in the browser (⌘Tab/⌘Space, no Super key, Retina softness,
  coarse scrolling on stock Xorg, certificate warnings).
- Answers to the open questions in §9.

### Phase 1: single-machine Mac MVP (4–5 weeks)

Scope:

- `VoxlKit`: the transport with TLS (trust on first use plus a pin, password in the
  Keychain), the whole protocol of §1.2, VT + Metal video with stripes and acks, cursor,
  audio, text and image clipboard, keyboard with #121's `KeyCapture`, modifier profiles,
  IME (Mac mode), scrolling, dynamic resolution (crisp/matched/fixed), a pixel budget.
- One viewer window, native full screen or pinned to a display.
- A reconnect overlay over a blurred last frame.
- Files panel and the microphone are **out of scope** (keep #121's web view as the
  fallback for those).

Acceptance:

- Against an unmodified voxl 0.4.1 (Linux on Xvfb, Windows, Pi), with **no server
  changes**.
- **Latency:** draw-to-decode at or below Chrome's on the same machine and link
  (bench marker method), with 60 fps sustained at 2560×1600 on the LAN against a
  Framework/x86 server.
- `/stats` shows in-flight frames and the bitrate behaving like a browser viewer's: no
  stalls, no "hopelessly behind", the bitrate ramping to the ceiling on the LAN.
- ⌘Tab, ⌘Space, ⌘W, ⌘Q reach the remote exactly once (#121's `--selftest` checks,
  extended); ⌃⌥K releases.
- With the Mac-like profile, Linux and Windows copy/paste works with ⌘C/⌘V, and right ⌘
  is Super.
- Typing in Russian, German and Japanese (Mac IME) arrives correctly on X11 and
  Windows.
- Moving the window between the Retina panel and a non-Retina monitor re-requests the
  size within 300 ms, and text is 1:1 sharp in crisp mode.
- Colours match a local screenshot (`/screenshot`) within a ΔE of 2 on a test card.
  This catches matrix errors.

### Phase 2: multi-machine (4–6 weeks; about 2 of them server-side)

Scope:

- **Client:** sidebar with thumbnails, the machine store, cold/warm states, KVM
  hotkeys, focus-follows-pointer across pinned displays, audio follows focus, Bonjour
  and Tailscale discovery, pairing UI, file drops (upload plus X11 drop) and a Files
  panel, Sparkle and a notarized DMG.
- **Server:** `hello.proto/version/id/caps`, `fr,N`, `/screenshot?max&format=jpeg`,
  `_voxl._tcp` advertisement, pairing and device tokens (§5), aarch64 `.deb` and
  Windows zip builds (#125).

Acceptance:

- Three machines in the sidebar.
- Two pinned full screen on the two monitors at the same time, at their full frame
  rates.
- A cold machine costs less than 1% CPU while it's still (measured with `bench/cpu.sh`).
- Switching to a cold machine shows the picture within 300 ms on the LAN (Pi
  included), and to a warm one within 100 ms.
- A fresh Pi shows up through Bonjour, and pairing with a PIN from `ssh pi voxl pair`
  works without typing a password.
- A revoked device is refused.
- A man-in-the-middle certificate is refused after pairing.
- Clipboard text and images move Pi → Mac → Framework.
- Dropping a file on an X11 machine opens it in the app under the pointer.

### Phase 3: server gaps (3–12 weeks, depending on §9's answers)

| Item                                                                            | Effort      | Needed when                         |
| ------------------------------------------------------------------------------- | ----------- | ----------------------------------- |
| Pi: aarch64 CI, the x264 patch bit-exactness check, `.deb`, unit files, Pi docs | 1–2 weeks   | Always                              |
| Linux user units (X11, Xvfb, Wayland) and the headless recipes in §6.4          | 0.5–1 week  | Always                              |
| Windows service wrapper (SYSTEM, console session, relaunch)                     | 1–1.5 weeks | Framework on Windows                |
| Windows virtual display (IddCx) docs and `MAX_PIXELS` flag                      | 0.5 week    | Framework on Windows, 4K            |
| Finish #139 for KDE (service mode, restore token at boot, CI)                   | 2–3 weeks   | Framework on KDE                    |
| #139 on GNOME (portal clipboard, tokens, or Mutter's D-Bus API)                 | +3–5 weeks  | Framework on GNOME                  |
| uinput hi-res scrolling for stock Xorg (or a patched Xorg package)              | 1 week      | Pi on its real X11 desktop          |
| VAAPI (Linux) or AMF (Windows) encoder                                          | 2–4 weeks   | Optional, for 4K60 on the Framework |
| Pi 4 V4L2 M2M encoder                                                           | 1–2 weeks   | Optional, Pi 4 too slow             |

Acceptance:

- Every machine comes back by itself after a power cycle, with no monitor attached, and
  shows up in the app within 30 s of boot.
- The Framework's lock screen and UAC prompts (Windows) or lock screen (Linux) can be
  seen and used.
- On a Pi with real Xorg, trackpad scrolling is pixel-smooth (if that item is done).
- On Wayland, no permission prompt after the first grant across 5 reboots.

### Phase 4: stretch (3–6 weeks)

- **Edge crossing** (§4.5): a relative pointer, server pointer/edge reports, a layout
  editor.
- Drag out of the Files panel, rich clipboard (HTML and RTF as a new message type).
- An iPad client on `VoxlKit`.

Acceptance: with the Framework on its own monitor (video off), the Mac's pointer
crosses the configured edge onto it and back with no visible jump. The keyboard follows
the pointer. Releasing the pointer over the Mac's screen never leaves a remote button
held.

**Total to "never switch HDMI again"** (Phases 0–2 plus the Phase 3 items this setup
needs): about **11–16 weeks**, or 9–12 if the Framework runs Windows and the Pi is used
headless on Xvfb.

---

## 9. Risks and open questions

### 9.1 Top risks

1. **Wayland on the Framework, if it runs Linux.** `main` has nothing. #139 is a draft
   tested on KDE Plasma 6.8 only, needs Rust 1.89, and asks the maintainers whether
   they want it at all. On GNOME, clipboard and unattended restore are unproven, and the
   reliable route (Mutter's D-Bus API) is GNOME-only work.
   - Mitigation: decide the Framework's OS early (§9.2). On Linux prefer KDE. Budget
     GNOME separately. A Windows Framework removes the risk entirely: voxl supports it
     today.
2. **The Pi's capacity and capture path.** CPU-only H.264 (none on the Pi 5); the
   default thread count of 1 on 4 cores; GetImage readback on real Xorg; coarse
   scrolling with stock XTEST; RandR on a physical output (#135); and Pi OS defaulting
   to labwc, where there's no remote-input portal.
   - Mitigation: measure in Phase 0. Cap the Pi at 1080p (30 fps on a Pi 4). Prefer
     running it headless on Xvfb, voxl's best path.
3. **Input fidelity on macOS.** Event taps need Accessibility, are silently blinded by
   Secure Event Input, and can't catch a few system keys. Translating Mac shortcuts to
   PC ones (⌘Tab → Alt+Tab, Super, ⌥) is a set of judgement calls users feel every
   minute.
   - Mitigation: reuse #121's proven tap, show capture state and Secure Input in the UI,
     make profiles per machine, and test the layout and IME matrix in §2.5.

Also:

- **One shared encoder per server.** A second viewer, such as a browser tab left open,
  slows the native client down to its pace. #35 would fix that.
- **Windows UIPI and the lock screen.** Until voxl runs as SYSTEM, elevated windows
  (#126) and UAC prompts can't be driven.
- **Two clients to keep in step.** Mitigated by keeping both in the same repo and adding
  `hello.proto`.
- **Distribution costs.** An Apple Developer account for notarization; Sparkle key
  management; GPL obligations for anything that bundles a server binary.

### 9.2 Open questions for the owner

| #   | Question                                                                                                                    | How the answer changes the plan                                                                                                                                                                                                                                                              |
| --- | --------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | **Which Pi: 4 or 5, how much RAM, 32- or 64-bit OS?**                                                                       | **Pi 5:** 1080p60 for desktop work, x264 only. **Pi 4:** 1080p30 or 900p budget, and the V4L2 hardware encoder becomes an optional Phase 3 item. **32-bit:** reinstall 64-bit (no armhf support planned). Under 2 GB of RAM: avoid a heavy desktop on Xvfb                                   |
| 2   | **Does the Pi still need its own monitor, or is it used only through the app from now on?**                                 | **Only through the app:** headless Xvfb + Xfce/LXDE (exact resize, smooth scroll, zero-copy; no Wayland work, no dummy plug). **Its own desktop on HDMI:** switch it to X11, accept coarse scrolling or do the uinput item, and budget for a dummy plug or `video=` if the monitor goes away |
| 3   | **Framework OS: Windows, or Linux, and if Linux, GNOME or KDE? Which distro and version?**                                  | **Windows:** works today; Phase 3 is the service wrapper and a virtual display (2–2.5 weeks). **KDE:** finish #139 (2–3 weeks). **GNOME:** #139 plus GNOME work (5–8 weeks), the biggest single item. A dual boot doubles Phase 3                                                            |
| 4   | Monitors: models, resolutions, refresh rates? Do the Pi and Framework stay cabled to them?                                  | 4K/5K at Retina means 8+ MP requests: the Framework is fine, the Pi gets capped. Staying cabled usually avoids headless setups; unplugging means dummy plugs or virtual displays (§6.4)                                                                                                      |
| 5   | Network: all wired gigabit? Any Wi-Fi? Tailscale already in use? Remote use away from the desk?                             | Wi-Fi: lower `--max-kbps`, and TCP's head-of-line blocking on a lossy link is voxl's known trade-off (README FAQ). Away from home: Tailscale (§5.3) moves into Phase 2                                                                                                                       |
| 6   | Keyboard: Mac-style shortcuts on Linux and Windows (⌘C copies), or PC semantics? Layout(s)? Any CJK or other input methods? | Picks the default profile (§2.4) and how much of the IME matrix is tested in Phase 1                                                                                                                                                                                                         |
| 7   | Audio: which machine's sound should play on the Mac, and should it follow focus? Is the microphone needed?                  | Audio follows focus by default. The microphone adds a Phase 2 item (needs BlackHole or VB-CABLE on the servers, per README)                                                                                                                                                                  |
| 8   | Is edge crossing onto machines' **own** monitors a must, or are pinned full-screen windows on the Mac's monitors enough?    | A must moves Phase 4's edge crossing into scope (3–4 weeks plus server work), or suggests Deskflow for input-only use                                                                                                                                                                        |
| 9   | Personal use only, or a public release?                                                                                     | Personal: ad-hoc signing, no Sparkle, about 1 week less. Public: Developer ID, notarization, Sparkle, onboarding polish                                                                                                                                                                      |
| 10  | Should #121 (WKWebView viewer) merge first as a stopgap, or be folded into the native client?                               | Merging first gives files, microphone and the display picker immediately and makes Phase 1's scope smaller                                                                                                                                                                                   |
| 11  | Does the Framework need its login screen and UAC prompts reachable remotely, or is autologin to the desktop fine?           | Login screen and UAC: the Windows SYSTEM service is required; on Linux, the portal can't reach GDM or SDDM at all (autologin plus a visible lock screen is the ceiling)                                                                                                                      |
