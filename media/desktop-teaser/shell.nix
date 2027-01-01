{ pkgs ? import <nixpkgs> { } }:
pkgs.mkShell {
  packages = [ pkgs.nodejs pkgs.ffmpeg pkgs.chromium (pkgs.python3.withPackages (p: [ p.numpy p.pillow ])) ];
  MONO_FONT = "${pkgs.jetbrains-mono}/share/fonts/truetype";
}
