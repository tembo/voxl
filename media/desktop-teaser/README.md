# voxl Desktop teaser

A ten second film in which the app's window becomes its icon. The camera, the window and the icon
are drawn by code, around recordings of real Linux desktops and pictures of the real app. It has
no sound.

```sh
./capture/desktops/record.sh    # records the desktops into footage/, once
./render.sh                     # writes out/voxl-desktop-teaser.mp4, in about a minute
```

`./render.sh glimpse` renders a quieter variation: the same performance from up close, at an angle, in
with one thing in focus at a time, which ends on the icon and the name alone. It has music, made by
`music.py`, and its cuts are on the beat.

`./render.sh launch` renders the launch film, 29 s at 1920x1200, the shape of a MacBook's screen: the app on a
Mac's desktop, and a Linux, a macOS, a Windows and a Raspberry Pi desktop as its tabs, in full screen and side by side.
The window is footage of the real app, and `capture/tabs/` says how it's made. `launch-music.py` makes its
music.

All need Linux with Nix. To look at single moments first (the numbers are seconds):

```sh
nix-shell --run 'node frames.mjs out/stills at 0 2.5 4.9 6.2 7.1 9.7'
```

| File                    |                                                                                |
| ----------------------- | ------------------------------------------------------------------------------ |
| `src/film.js`           | camera, pointer, window, overview, stack, name. Times are in `at`, at the top  |
| `src/glimpse.js`        | the variation: its shots, angle and lens. `FILM=glimpse` picks it in `frames.mjs` |
| `music.py`              | the variation's music, made from sine waves and noise                            |
| `src/launch.js`         | the launch film: the footage, and how the overview becomes the icon        |
| `src/icon.js`           | the icon's shapes, with the numbers of `clients/macos/App/Packaging/make-icon.swift` |
| `src/index.html`        | averages up to 64 moments into each frame, for motion blur                     |
| `capture/desktops/`     | the recorded machines: what they run, and what is done on them                 |
| `capture/serve.mjs`     | stands in for six voxl servers, to show the recordings in the real app         |
| `chrome/`               | pictures of the real app at 2x: title bar, names in the overview, shadow       |
| `stills/`               | four frames of the film                                                        |

The line under the name is in `drawName` in `src/film.js`.

## Recording the desktops

`record.sh` makes each machine in a sandbox with an invented user and host name, and records it at
2560x1600: GNOME with VSCodium and a terminal, Plasma with Blender, Plasma with Konsole and Dolphin,
GNOME with Files, Plasma with Krita, and Xfce with Firefox. Add names to redo only some of them, as in
`record.sh atlas`. The first time it downloads the apps, and builds Mesa.

The first two move. A machine without a graphics card can't draw them at 60 fps, so they're recorded
step by step: the pointer moves as far as it does in a 60th of a second, the desktop draws, and a
frame is taken. Nothing is skipped or made up in between, but it takes a few minutes. While
something is dragged, each frame is the mean of six such steps, which is its motion blur. What the
first machine shows is its own `cargo test`, held back to keep to the same clock.

What's in `footage/` and `out/` isn't committed.

## Renewing the pictures of the app

When the app's look changes: encode each recording with x264, `aud=1:repeat-headers=1:slices=1`, no
B-frames and one keyframe, run `serve.mjs`, give the app six machines at `http://127.0.0.1:7001` to
`7006` and a window of 1040x688, and take it with `screencapture -o -l <window>` on a 2x display.
Keep the machine names and the window size: the film places everything by them.

## Credits

The wallpapers and the photos on the machines are KDE's, from `plasma-workspace-wallpapers`, under
the LGPL 3. The name is set in Inter (`web/inter.woff2`), under the SIL Open Font License.
