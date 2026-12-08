# Development shell: the native libraries, plus esbuild and TypeScript for the web
# client. `nix-shell --arg withRust true` also brings Rust (rustc, cargo, clippy and
# rustfmt from nixpkgs), as CI does; otherwise your own toolchain is used.
# `nix develop` gives the same shell with Rust, from the flake's nixpkgs.
# `--arg withPortal true` adds PipeWire and xkbcommon for the experimental `portal`
# feature.
{
  pkgs ? import <nixpkgs> {},
  withRust ? false,
  withPortal ? false,
}:
pkgs.mkShell {
  nativeBuildInputs = with pkgs;
    [pkg-config clang rustPlatform.bindgenHook esbuild typescript]
    ++ lib.optionals withRust [rustc cargo clippy rustfmt];
  # x264 with patches/x264, as default.nix builds voxl. The X libraries fall back to
  # their names under `xorg`, which nixpkgs 25.11 moved to the top level, for CI's 25.05.
  buildInputs = with pkgs;
    [
      (import ./x264.nix {inherit x264;})
      libyuv
      libopus
      libpulseaudio
      (pkgs.libx11 or xorg.libX11)
      (pkgs.libxext or xorg.libXext)
      (pkgs.libxcb or xorg.libxcb)
    ]
    ++ lib.optionals withPortal [pipewire libxkbcommon];
}
