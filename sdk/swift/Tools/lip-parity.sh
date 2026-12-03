#!/bin/sh
# The lip model, Swift vs JavaScript: both run over the same WAV file in pieces of the same size; prints the largest difference.
#   Tools/lip-parity.sh [speech.wav (16 kHz, 16-bit; default: examples/sample.wav)] [piece size, default 1024]
# Exits with status 1 if any control of any frame differs by more than 1e-3.
set -e
here="$(cd "$(dirname "$0")" && pwd)"; pkg="$(dirname "$here")"
wav="${1:-$pkg/../../examples/sample.wav}"; chunk="${2:-1024}"
out="$(mktemp -d)"; trap 'rm -rf "$out"' EXIT
swift build -c release --package-path "$pkg" >/dev/null
"$pkg/.build/release/storklive-render" --lip "$wav" --chunk "$chunk" --out "$out/swift.json"
node "$here/lip-reference.mjs" --wav "$wav" --chunk "$chunk" --compare "$out/swift.json"
