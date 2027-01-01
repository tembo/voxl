{ pkgs ? import <nixpkgs> { } }:
pkgs.mkShell { packages = [ pkgs.nodejs pkgs.ffmpeg pkgs.chromium ]; }
