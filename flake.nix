{
  description = "voxl: low-latency desktop streaming for the browser";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs = {
    self,
    nixpkgs,
  }: let
    # default.nix's meta.platforms (the Mac and Windows builds aren't packaged).
    systems = ["x86_64-linux"];
    forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
  in {
    packages = forAllSystems (pkgs: rec {
      voxl = pkgs.callPackage ./default.nix {};
      # Xvfb with smooth scrolling for voxl (xvfb.nix).
      xvfb = pkgs.callPackage ./xvfb.nix {};
      default = voxl;
    });

    # voxl and voxl-xvfb built with another nixpkgs, such as a NixOS configuration's.
    overlays.default = final: _prev: {
      voxl = final.callPackage ./default.nix {};
      voxl-xvfb = final.callPackage ./xvfb.nix {};
    };

    devShells = forAllSystems (pkgs: {
      default = import ./shell.nix {
        inherit pkgs;
        withRust = true;
      };
    });

    # `nix flake check` builds both packages.
    checks = nixpkgs.lib.mapAttrs (_: p: {inherit (p) voxl xvfb;}) self.packages;
  };
}
