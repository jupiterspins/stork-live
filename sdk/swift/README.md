# StorkLive for Swift (Metal)

A native port of the [Stork Live](https://www.stork.ai/live) avatar renderer: the same ~137,600 Gaussians, drawn with Metal instead of WebGL2. iOS 16+ and macOS 13+, no third-party dependencies.

**Status: milestone 2.** The renderer matches the web renderer's picture, the mark of free avatars is drawn, and a live view idles the avatar at 25 frames a second. It has run on one iPhone (15 Pro Max). There are no lips and no audio yet.

## What works

- `AvatarPack` reads an avatar file (`.json` + `.bin`) exactly as `src/pack.js` does, with all its compact encodings (`q16`, `bary2`, `as: int32`, `attrs`), and refuses a file whose `__format.version` is newer than 1.
- `AvatarRenderer` does what `GpuAvatar` in `src/gpu.js` does: the face mesh from the controls, the small network's 24 blend weights, the back-to-front sort on the processor (the 16-bit counting sort of `src/order.js`, with the exact-depth step the web client runs with), then three Metal passes: mix the stored offsets, place/project/blend every Gaussian, copy to an 8-bit 512x512 picture. The shaders are the GLSL translated to Metal Shading Language with the same constants.
- **The mark.** An avatar file that carries `wm_pill_png`, `wm_bird_png` and `wm_meta` (every free library face) is always drawn with the "Powered by stork.ai" lockup and the bird's 26-second round, a port of `setWatermark` / `_wmDraw`. There is no option to turn it off. A file without those entries shows none. In `StorkLiveView` the lockup is a link, as on the web.
- `StorkLiveView` (an `MTKView`; `StorkLiveAvatarView` in SwiftUI) runs the idle behaviour of `_tick` in `src/stork-live.js`: a 25-a-second clock, the blink schedule, the head track and resting mouth from the idle assets (bundled in the package), and `setMouth(_:)` for mouth controls from outside. It does not wait on the main thread: per-frame data goes into a ring of three buffers, the sort runs on a background queue and a frame is drawn with the newest order that has arrived (one frame old in practice), and frames are handed to the display without waiting for the graphics chip. `stats` reports frames drawn, frame time, processor and graphics-chip time.
- `storklive-render` (macOS command line) draws frames offscreen and writes PNG files, or opens the live view for a few seconds and prints its statistics.
- `Demo/` is an iOS app that shows one library face full width.
- A parity harness in `Tools/` draws the same frames with the web renderer in headless Chrome and reports PSNR.

```swift
import StorkLive

// a live view
let view = StorkLiveView(avatar: "a")                     // a free library face; or "https://…/name" or a file path, without extension
view.onReady = { print(view.stats) }
view.setMouth(controls)                                   // 16 mouth controls for the next frame, 25 times a second, while there is speech

// SwiftUI
StorkLiveAvatarView(avatar: "a").aspectRatio(1, contentMode: .fit)

// one picture, offscreen
let pack = try AvatarPack(base: "/path/to/a")            // a.json + a.bin
let renderer = try AvatarRenderer(pack: pack)
try renderer.frame(bs: controls, pose: [0, 0, 0, 0, 0, 0, 0])   // 16 mouth + 3 eye controls, 7 head-pose numbers
let image = renderer.makeCGImage()                        // or renderer.readRGBA()
```

## What does not work yet

- **No lips.** The model that turns speech into mouth controls (`src/local-motion.js`) is not ported. `setMouth` is the hook it will feed.
- **No audio.** Nothing is played or listened to.
- The avatar is downloaded again on every launch (URLSession's own cache aside); there is no on-disk store.
- Measured on one phone only (iPhone 15 Pro Max). Older and smaller devices, iPad, and Intel Macs are untested.
- The mark's bird is drawn by CoreGraphics where the web uses a 2D canvas: same place, size, angle and timing, but its edges are smoothed slightly differently (see the numbers below).

## Command line

```sh
swift build -c release
.build/release/storklive-render --avatar ~/repos/stork-live-avatars/a --frames frames.json --out out [--bench 200]
```

`frames.json` is a list of `{ "bs": [...], "pose": [...] }`, with an optional `"name"` per frame (the PNG's file name) and an optional `"t"` (the mark's clock in seconds, so its animation can be compared at a fixed moment). `--bench n` also reports the time for one frame.

```sh
.build/release/storklive-render --avatar a --live 10 --out out     # the live view in a window for 10 s, then its statistics and out/live.png
```
 Avatar files: the free library is the npm package [`stork-live-avatars`](https://www.npmjs.com/package/stork-live-avatars).

## Checking it against the web renderer

```sh
Tools/parity.sh ~/repos/stork-live-avatars/a
```

This builds the package, makes eight test frames from real data (`Tools/make-frames.mjs`), draws them natively and in headless Chrome (`Tools/reference.mjs`, which uses `src/gpu.js` untouched), and prints PSNR per frame (`Tools/compare.mjs`). It exits with an error if any frame is under 35 dB.

- Four frames exercise the avatar: resting face, open mouth, the most turned head pose of `assets/idle`, and a blink with the head turned another way. On a free face they are drawn with the mark at 10 s (the bird at rest).
- Four frames exercise the mark at fixed moments of its round: fading in (0.25 s), flying in (0.9 s), taking off (22.7 s), away (24.5 s). The web side sets the mark through `setWatermark()` as the client does; to fix the time, the script replaces `_wmDraw` on its own `GpuAvatar` object with a call to the real one at that time.

`reference.mjs` needs Node, Google Chrome, and `playwright-core` installed somewhere: set `PLAYWRIGHT_FROM` to a folder whose `node_modules` has it.

Measured on 2026-12-02, Apple M5, Chrome's WebGL2 on ANGLE/Metal:

| | whole picture | worst 32x32 block |
|---|---|---|
| avatar without a mark (faces a to d, milestone 1; and a mark-less copy of a again now) | 92.9 to 99.3 dB | 80 dB or better; no pixel off by more than 1 of 255 |
| face a with the mark: lockup only (24.5 s) | 74.9 dB | 59.6 dB |
| face a with the mark: bird at rest (10 s) | 51.9 dB | 31.2 dB |
| face a with the mark: fading in (0.25 s) | 67.4 dB | 44.2 dB |
| face a with the mark: flying in (0.9 s) | 53.3 dB | 34.2 dB |
| face a with the mark: taking off (22.7 s) | 48.5 dB | 28.0 dB |

The low block numbers are the bird's outline: about 100 to 200 pixels differ by more than 8 of 255, all on its edge. Moving the native bird by a quarter of a pixel in any direction makes the match worse, so position and size agree; what differs is how CoreGraphics and Chrome smooth a small, high-contrast image.

## Demo app (iOS)

```sh
cd Demo
xcodegen generate                                           # the Xcode project is generated from project.yml (brew install xcodegen)
xcodebuild -project StorkLiveDemo.xcodeproj -scheme StorkLiveDemo -configuration Release \
  -destination "platform=iOS,id=<device id>" -derivedDataPath build/DeviceBuild \
  -allowProvisioningUpdates DEVELOPMENT_TEAM=<your team id> build
xcrun devicectl device install app --device <device id> build/DeviceBuild/Build/Products/Release-iphoneos/StorkLiveDemo.app
xcrun devicectl device process launch --device <device id> --console ai.stork.livedemo
```

The app shows face `a` from the free library, idling. Twenty seconds after the avatar appears it writes `stats.json` and `frame.png` (one finished 512x512 picture read back from the renderer) to its Documents folder:

```sh
xcrun devicectl device copy from --device <device id> --domain-type appDataContainer --domain-identifier ai.stork.livedemo \
  --source Documents/stats.json --destination stats.json
```

Measured on 2026-12-02 on an iPhone 15 Pro Max (A17 Pro, iOS 27.2.1), Release build, 20 s, 1290-pixel-wide drawable:

| | |
|---|---|
| frames | 507 drawn, 0 skipped, 24.98 a second (the avatar's clock is 25) |
| main thread per frame | 0.8 ms mean, 1.7 ms at the 95th percentile |
| graphics chip per frame | 9.3 ms mean, 16.7 ms at the 95th percentile |
| start of a frame's work to drawn | 11.1 ms mean, 18.5 ms at the 95th percentile |
| background sort | 9.3 ms mean, 11.1 ms at the 95th percentile; the order used was 1 frame old |
| memory (phys_footprint) | 208 MB |
| thermal state after 20 s | nominal |

## Tests

```sh
swift test
```

The tests read face `a` from `$STORKLIVE_AVATARS`, or from a `stork-live-avatars` folder next to this repository; without it those tests are skipped.

## How it differs from the web code

- The mark is drawn with CoreGraphics into a texture the size of the picture (alpha premultiplied) and composited in the copy pass. To stay close to a browser's result, large images are shrunk in two steps: to the nearest half-size copy that is still large enough, then smoothly from there.
- The view scales the finished 512x512 picture to its own size in a fourth pass (a browser does that when it lays out the canvas element).
- The static per-Gaussian data and the per-frame triangle data are Metal buffers, not RGBA32F textures (same 32-bit floats).
- The draw order is read from a buffer by instance number, not from an instanced vertex attribute.
- Metal's first framebuffer row is the top one, so the fragment shader uses `position.y` where the GLSL has `uSize - gl_FragCoord.y`.
- Shaders are compiled from a string in `Sources/StorkLive/Shaders.swift` when the renderer starts, so `swift build` needs no Metal build step.
