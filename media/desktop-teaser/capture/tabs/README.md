# How the launch film was filmed

Six Xfce desktops on one Linux host, each with a voxl server. What they say is typed in real
terminals, on the film's clock. Everything runs in `/tmp/tabs`; copy this folder there first.

1. `nix-build env.nix -o env`, then `machine.sh 1` to `6`, each in the background. Crispy Doom needs
   `crispy_uncapped 1`, `crispy_fpslimit 60` and `crispy_hires 0` in its config in machine 4's home.
   `cups.jpg` is `ColorfulCups` from `env/share/wallpapers`, made small.
2. `take.sh` keeps what the six servers send a client that changes tabs as `plan.json` says.
   `hands.py` does the rest on the machines: it selects the text, and puts the file in Downloads.
3. On a Mac with a 2x display of 1920x1440 (`mac/display.sh` makes one), with `take/`, `replay.mjs`, and
   the Swift files in `r/`, and `cups.jpg` on the desktop at 1420,868: build voxl, `tools` and `rec`, and run
   `film.sh <name>`. `replay.mjs` sends the recorded bytes with the recorded timing, and `tools`
   presses the keys and drags the file into the real app.
4. The film starts at `zero` in `keys.log` less `start` in `rec.log`, plus two frames, which is how
   long the app takes to show a tab. Make it 60 fps, and save 886 frames at 1080x1350 as
   `footage/tabs/0001.jpg` and up, and the last one in full as `overview.png`.

Two things are staged: the file the Mac drops is answered by `replay.mjs`, and arrives on the
machine because `hands.py` copies it; and the pasted line is printed by `type.py`.
