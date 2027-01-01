#!/usr/bin/env bash
# Records the six desktops and puts them in ../../footage, which is what the film reads.
#   record.sh [machine ...]     all of them by default: workshop atlas forge orchard beacon tundra
# Needs Linux with Nix, 10 GB of disk and a few minutes. Works in REC, or in ../../out/rec, and
# FOOTAGE is another folder for the result.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
export REC=${REC:-$here/../../out/rec}
mkdir -p "$REC"/{out,homes,run/x11}
REC=$(cd "$REC" && pwd)
cp "$here"/* "$REC/"
for part in base gnome kde xfce apps mesa driver fonts; do nix-build "$here/env.nix" -A $part -o "$REC/env-$part" > /dev/null 2>&1 || { echo "building $part failed" >&2; exit 1; }; done

# What the machines have open is this repository, as it's published.
[ -d "$REC/repo" ] || { git clone -q --depth 1 "file://$(git -C "$here" rev-parse --show-toplevel)" "$REC/repo"; rm -rf "$REC/repo/.git"; }
[ -f "$REC/devenv" ] || nix-shell "$REC/repo" --run 'export -p' | sed 's/^declare -x/export/' \
  | grep -E '^export (PATH|CC|CXX|LD|AR|PKG_|LIBCLANG|BINDGEN|NIX_)' | sed 's/^export PATH="/export PATH="$PATH:/' > "$REC/devenv"
"$REC/box.sh" build localhost base bash -c '. /rec/devenv; cd ~/Projects/voxl && cargo test --no-run && cargo doc --no-deps'

for machine in "${@:-workshop atlas forge orchard beacon tundra}"; do for m in $machine; do
  case $m in workshop | orchard) desktop=gnome ;; tundra) desktop=xfce ;; *) desktop=kde ;; esac
  echo "recording $m ($desktop)"
  rm -f "$REC/out/$m".{json,png}  # Written last, so they're there if it worked.
  timeout 400 "$REC/box.sh" "$m" "$m" $desktop bash /rec/$desktop.sh "$m" > "$REC/out/$m.log" 2>&1 || true
  [ -s "$REC/out/$m.json" ] || [ -s "$REC/out/$m.png" ] || { tail -20 "$REC/out/$m.log"; exit 1; }
done; done
"$REC/box.sh" build localhost base python3 /rec/cursors.py
"$here/../footage.sh" "$REC/out" "${FOOTAGE:-}"
