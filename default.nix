{
  lib,
  rustPlatform,
  pkg-config,
  x264,
  libyuv,
  libopus,
  libpulseaudio,
  libxcb,
  esbuild,
  typescript,
  versionCheckHook,
}:
rustPlatform.buildRustPackage {
  pname = "voxl";
  inherit ((lib.importTOML ./Cargo.toml).package) version;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./build.rs
      ./src
      ./web
    ];
  };

  cargoLock.lockFile = ./Cargo.lock;

  nativeBuildInputs = [
    pkg-config
    rustPlatform.bindgenHook
    esbuild
    typescript
  ];

  # build.rs bundles web/src with esbuild; type-check it first.
  preBuild = ''
    tsc -p web
    tsc -p web/tsconfig.worker.json
    tsc -p web/tsconfig.worklet.json
  '';

  buildInputs = [
    # x264 patched to skip the macroblocks voxl's damage map marks unchanged.
    (import ./x264.nix {inherit x264;})
    libyuv
    libopus
    libpulseaudio
    libxcb
  ];

  # Runs `voxl --version` and checks it prints this version.
  nativeInstallCheckInputs = [versionCheckHook];
  doInstallCheck = true;

  meta = {
    description = "Low-latency X11 desktop streaming for the browser (H.264 over WebSocket)";
    homepage = "https://github.com/tembo/voxl";
    license = lib.licenses.mit;
    mainProgram = "voxl";
    platforms = ["x86_64-linux"];
  };
}
