# How the launch film was filmed

The real app on a Mac, with four machines as its tabs: Ubuntu 24.04 with GNOME,
macOS, Windows 11, and the Raspberry Pi OS desktop. Each has a real voxl server and a desktop of
1680x1050. What they say is typed on them, on the film's clock.

Everything runs in `/tmp/tabs`; copy this folder there first. `share/` also needs `cups.jpg`
(KDE's `ColorfulCups`, made small), and for Windows `voxl.exe`, and `doom.zip`: a folder `doom` with
Crispy Doom for Windows and `freedoom1.wad`.

1. **Ubuntu and the Pi** are containers on a PC, `ub` and `pi`, built from `ubuntu/` and `pi/`, and run
   with `share/` at `/share`, `/tmp/.X11-unix` and the host's IPC shared, and `share/ubuntu.sh` or
   `share/pi.sh` as the command. The Pi's is Raspberry Pi's own desktop, from its own archive, but not
   on a Pi. `take.sh` opens their apps and records both.
2. **Windows** is the evaluation copy of Windows 11 LTSC in QEMU. `nix-build win/qemu.nix -o win/env`, put
   `autounattend.xml` and `setup.ps1` in `win/answers.iso`, make a disk `win/c.qcow2`, and run
   `win/boot.sh install`. `win/serve.py` gives it commands: `win/ps.sh < share/setup.ps1` once, and
   `win/ps.sh < share/apps.ps1` right before each recording, because the game's demo starts with it.
   `win/Dockerfile` builds `voxl.exe` on Linux.
3. **macOS** is a Mac with Finder on Documents and TextEdit in front, in Helvetica Bold 104.
4. `node r/session.mjs <machine> <port> <start> r/plan.json take` records what a machine's server sends a
   client that changes tabs as `plan.json` says, and types on Windows and macOS through voxl. `start` is
   a few seconds from now, in Unix time.
5. On a Mac with a display of 1440x810 at 2x (`r/vd.m` makes one), with `take/`, `r/`, and `cups.jpg` on
   the desktop at 1330,300: build voxl, `r/tools.swift` and `r/rec.swift`, and run
   `zsh r/film.sh a 1330 300 900 330`. `replay.mjs` sends the recorded bytes with the recorded timing, and
   `tools` presses the keys and drags the file into the real app.
6. For the lines in full screen, put `share/lines2.json` in place of `lines.json`, and record Ubuntu once more
   with `r/plan2.json` into `take2/`. For "now they're tabs on your mac.", do the same with `share/lines3.json`
   and `r/plan3.json` into `take3/`. Connect before `start`, or the first letters are missed.
7. `footage.sh cap/a <media/desktop-teaser>/footage` makes everything the film is drawn from.

What's real is the window, everything in it, and what the machines show. The desktop around the window is
drawn by `src/launch.js`: a wallpaper from `scene/paper.py`, with the menu bar, the icons and the file cut out
of the recording. So are full
screen and the overview after it, which the app does the same way.

Three more things are staged: "and this" and the game behind it are from different visits to Windows; the file the Mac drops is answered by `replay.mjs`, and arrives on the Pi
because `take.sh` copies it there; and the pasted line is printed by `type.py`.

The Windows machine has no graphics card, and sends about 30 pictures a second. The game draws 35.
