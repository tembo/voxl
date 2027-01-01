#!/usr/bin/env bash
# Compare patched x264 (x264.nix / patches/x264) against unpatched nixpkgs x264
# across all deterministic cases in bench/x264_parity.c.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

build_one() {
	local out="$1"
	shift
	(
		cd "$ROOT"
		"$@" --run "cc -O2 bench/x264_parity.c \$(pkg-config --cflags --libs x264) -Wl,-rpath,\$(pkg-config --variable=libdir x264) -o '$out'"
	)
}

echo "Building parity harness against unpatched stock x264..."
build_one "$TMP/base" nix-shell -p x264 pkg-config clang

echo "Building parity harness against patched x264 (x264.nix)..."
build_one "$TMP/patched" nix-shell

echo "=== Unpatched stock x264 ==="
"$TMP/base" | tee "$TMP/base.out"

echo "=== Patched x264 (x264.nix) ==="
"$TMP/patched" | tee "$TMP/patched.out"

if diff -u \
	<(awk '{print $1, $2, $3, $4, $5, $6, $7}' "$TMP/base.out") \
	<(awk '{print $1, $2, $3, $4, $5, $6, $7}' "$TMP/patched.out"); then
	echo "PASS: all deterministic cases are byte-identical to unpatched x264."
else
	echo "FAIL: bitstream hash or byte count differed from unpatched x264." >&2
	exit 1
fi
