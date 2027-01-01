# voxl Desktop teaser

A 15 second film in which the app's window becomes its icon. Every frame is drawn by code, so
changing a word, a colour or a time and rendering again is all an edit takes.

```sh
./render.sh    # with Nix; writes out/voxl-desktop-teaser.mp4 and -silent.mp4 in about a minute
```

To look at single moments first (the last numbers are seconds):

```sh
nix-shell --run 'node frames.mjs out/stills film 1 at 0 3 9.9 11.5 14.9'
```

| File                  |                                                                              |
| --------------------- | ---------------------------------------------------------------------------- |
| `src/film.js`         | camera, pointer, window, overview, stack, name. Times are in `at`, at the top |
| `src/desktops.js`     | the six invented desktops, and the typing and dragging on the first          |
| `src/icon.js`         | the icon's shapes, with the numbers of `clients/macos/App/Packaging/make-icon.swift` |
| `sound.py`            | the whole soundtrack, made from sine waves and noise. Its times follow `at`   |
| `chrome/`             | pictures of the real app at 2x: title bar, names in the overview, shadow      |
| `capture/serve.mjs`   | stands in for six voxl servers, to take those pictures again                 |

The line under the name is in `drawName` in `src/film.js`.

To renew `chrome/` when the app's look changes: encode each desktop with `frames.mjs` at scale
1.28 and x264 with `aud=1:repeat-headers=1:slices=1`, no B-frames and one keyframe, run
`serve.mjs`, give the app six machines at `http://127.0.0.1:7001` to `7006` and a window of
1040x688, and take it with `screencapture -o -l <window>` on a 2x display. Keep the machine
names and the window size: the film places everything by them.

Fonts are Inter (`web/inter.woff2`) and JetBrains Mono, both under the SIL Open Font License.
