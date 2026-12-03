#!/bin/sh
# Phone vs web, end to end: build and install the demo, draw the test frames offscreen on the phone, pull the PNG files,
# draw the same frames with the web renderer in headless Chrome (sdk/swift/Tools/reference.mjs, src/gpu.js untouched), report PSNR.
#   tools/parity.sh <adb serial> [avatar library folder, default ../../../stork-live-avatars] [output folder, default parity-out/a]
# Needs: adb (from $ADB, $ANDROID_HOME/platform-tools or PATH), Node, Google Chrome, and playwright-core (see reference.mjs: PLAYWRIGHT_FROM).
# Only the demo app (ai.stork.livedemo) is installed, started and stopped. Exits with status 1 if a frame without the mark is under 35 dB.
set -e
here="$(cd "$(dirname "$0")" && pwd)"; root="$(dirname "$here")"; swift="$root/../swift/Tools"
serial="${1:?usage: tools/parity.sh <adb serial> [avatar library folder] [output folder]}"
lib="${2:-$root/../../../stork-live-avatars}"; out="${3:-$root/parity-out/a}"
adb="${ADB:-${ANDROID_HOME:+$ANDROID_HOME/platform-tools/}adb}"
pkg=ai.stork.livedemo; files="/storage/emulated/0/Android/data/$pkg/files"
mkdir -p "$out"

# the frames the app carries are the ones the web side draws
node "$swift/make-frames.mjs" --avatar "$lib/a" --out "$out/frames.json" >/dev/null
cmp -s "$out/frames.json" "$root/demo/src/main/assets/frames.json" || cp "$out/frames.json" "$root/demo/src/main/assets/frames.json"
(cd "$root" && ./gradlew -q :demo:assembleRelease)
"$adb" -s "$serial" shell am force-stop $pkg
"$adb" -s "$serial" install -r "$root/demo/build/outputs/apk/release/demo-release.apk" >/dev/null

# phone
"$adb" -s "$serial" logcat -c
"$adb" -s "$serial" shell am start -S -n $pkg/.MainActivity --es test parity >/dev/null
n=0; until "$adb" -s "$serial" logcat -d -s StorkLiveDemo:V | grep -qE "parity done|parity failed"; do n=$((n + 1)); [ $n -gt 90 ] && { echo "the phone did not finish"; exit 1; }; /bin/sleep 1; done
"$adb" -s "$serial" logcat -d -s StorkLiveDemo:V | grep -q "parity done" || { "$adb" -s "$serial" shell cat "$files/parity-error.txt"; exit 1; }
rm -rf "$out/phone"; "$adb" -s "$serial" pull "$files/parity" "$out/phone" >/dev/null
"$adb" -s "$serial" shell am force-stop $pkg
cat "$out/phone/done.json"; echo

# web: without the mark (a copy of the avatar's index with the three mark entries left out, as the app does), and with it
rm -rf "$out/nomark"; mkdir -p "$out/nomark"; ln -s "$(cd "$lib" && pwd)/a.bin" "$out/nomark/a.bin"
node -e 'const fs=require("fs");const m=JSON.parse(fs.readFileSync(process.argv[1]));for(const k of ["wm_pill_png","wm_bird_png","wm_meta"])delete m[k];fs.writeFileSync(process.argv[2],JSON.stringify(m));const f=JSON.parse(fs.readFileSync(process.argv[3]));fs.writeFileSync(process.argv[4],JSON.stringify(f.filter(x=>!x.name.startsWith("mark-"))))' "$lib/a.json" "$out/nomark/a.json" "$out/frames.json" "$out/frames-plain.json"
node "$swift/reference.mjs" --avatar "$out/nomark/a" --frames "$out/frames-plain.json" --out "$out/web/plain" | grep "web renderer"
node "$swift/reference.mjs" --avatar "$lib/a" --frames "$out/frames.json" --out "$out/web/mark" | grep "web renderer"

echo "== without the mark (bar: 35 dB)"
node "$swift/compare.mjs" "$out/phone/plain" "$out/web/plain" --min 35 --diff "$out/diff/plain"
echo "== with the mark"
node "$swift/compare.mjs" "$out/phone/mark" "$out/web/mark" --diff "$out/diff/mark"
echo "== the optional tighter quads (tightQuads = true) against the web"
node "$swift/compare.mjs" "$out/phone/tight" "$out/web/plain" --min 35
echo "== ... and against the phone's own pictures with the web shader"
node "$swift/compare.mjs" "$out/phone/tight" "$out/phone/plain"
