#!/bin/sh
# Native vs web, end to end: build, make the test frames, draw them with both renderers, report PSNR.
#   Tools/parity.sh <avatar pack without extension> [output folder]
# Exits with status 1 if any frame is under 35 dB.
set -e
here="$(cd "$(dirname "$0")" && pwd)"; pkg="$(dirname "$here")"
avatar="${1:?usage: Tools/parity.sh <avatar pack without extension> [output folder]}"
out="${2:-$pkg/parity-out/$(basename "$avatar")}"
mkdir -p "$out"
swift build -c release --package-path "$pkg" >/dev/null
node "$here/make-frames.mjs" --avatar "$avatar" --out "$out/frames.json"
"$pkg/.build/release/storklive-render" --avatar "$avatar" --frames "$out/frames.json" --out "$out/native" >"$out/native.json"
node "$here/reference.mjs" --avatar "$avatar" --frames "$out/frames.json" --out "$out/web"
node "$here/compare.mjs" "$out/native" "$out/web" --min 35 --diff "$out/diff"
