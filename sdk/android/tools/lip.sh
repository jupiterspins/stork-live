#!/bin/sh
# The lip model on the phone vs the JavaScript model: the demo runs the Kotlin model over its bundled examples/sample.wav in pieces,
# the track is pulled and compared with src/local-motion.js run in Node (sdk/swift/Tools/lip-reference.mjs). Fails above 1e-3.
#   tools/lip.sh <adb serial> [piece size, default 1024]
# (The same comparison on a desktop JVM is the unit test LipModelTest: ./gradlew test.)
set -e
here="$(cd "$(dirname "$0")" && pwd)"; root="$(dirname "$here")"
serial="${1:?usage: tools/lip.sh <adb serial> [piece size]}"; chunk="${2:-1024}"
adb="${ADB:-${ANDROID_HOME:+$ANDROID_HOME/platform-tools/}adb}"; pkg=ai.stork.livedemo; files="/storage/emulated/0/Android/data/$pkg/files"
out="$root/parity-out/lip"; mkdir -p "$out"
"$adb" -s "$serial" logcat -c
"$adb" -s "$serial" shell am start -S -n $pkg/.MainActivity --es test lip --ei chunk "$chunk" >/dev/null
n=0; until "$adb" -s "$serial" logcat -d -s StorkLiveDemo:V | grep -qE "lip done|lip failed"; do n=$((n + 1)); [ $n -gt 60 ] && { echo "the phone did not finish"; exit 1; }; /bin/sleep 1; done
"$adb" -s "$serial" logcat -d -s StorkLiveDemo:V | grep -E "lip (done|failed)"
"$adb" -s "$serial" pull "$files/lip-track.json" "$out/phone-track.json" >/dev/null
"$adb" -s "$serial" shell am force-stop $pkg
node "$root/../swift/Tools/lip-reference.mjs" --wav "$root/../../examples/sample.wav" --chunk "$chunk" --compare "$out/phone-track.json"
