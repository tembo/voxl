# How the launch film was filmed

Six Xfce desktops on one Linux host play the same Freedoom demo in step. Each has a voxl server and
x11vnc with noVNC. Both sides get the keys of `plan.json` at the same moments of the game, and are
filmed one after the other so that they don't compete for the processor. Every tab has been open
once before the film starts. Everything runs in `/tmp/race`.

1. `nix-build env.nix -o env`, `machine.sh 1` to `6`, then `servers.sh`. Crispy Doom needs
   `crispy_uncapped 1`, `crispy_fpslimit 60` and `crispy_hires 0` in its config in each home.
2. noVNC: `SCALE=2 ./browser.sh`, then `./take.sh novnc` films the Chromium window.
3. voxl: `./take.sh voxl` keeps what the six servers send a client that switches as the app does.
   `pack.py voxl` packs it, and `replay.mjs` sends the same bytes with the same timing to the real
   app on a Mac, where `mac/film.sh` presses the keys and films the window.
4. `uniq.py` counts noVNC's new pictures, and `index.py` lines both takes up and writes `race.json`,
   with the numbers the film shows. Both are counted from the footage, over the last second.

The frames go in `footage/launch/top` and `footage/launch/app` as `0001.jpg` and up, next to `race.json`.
