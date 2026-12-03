# StorkLive for Swift (Metal)

A native port of the [Stork Live](https://www.stork.ai/live) avatar renderer: the same ~137,600 Gaussians, drawn with Metal instead of WebGL2. iOS 16+ and macOS 13+, no third-party dependencies.

**Status: milestone 1, the renderer only.** It draws a still frame for a given set of controls and head pose, and that frame matches the web renderer's.

## What works

- `AvatarPack` reads an avatar file (`.json` + `.bin`) exactly as `src/pack.js` does, with all its compact encodings (`q16`, `bary2`, `as: int32`, `attrs`), and refuses a file whose `__format.version` is newer than 1.
- `AvatarRenderer` does what `GpuAvatar` in `src/gpu.js` does: the face mesh from the controls, the small network's 24 blend weights, the back-to-front sort on the processor (the 16-bit counting sort of `src/order.js`, with the exact-depth step the web client runs with), then three Metal passes: mix the stored offsets, place/project/blend every Gaussian, copy to an 8-bit 512x512 picture. The shaders are the GLSL translated to Metal Shading Language with the same constants.
- `storklive-render` (macOS command line) draws frames offscreen and writes PNG files.
- A parity harness in `Tools/` draws the same frames with the web renderer in headless Chrome and reports PSNR.

```swift
import StorkLive

let pack = try AvatarPack(base: "/path/to/a")            // a.json + a.bin
let renderer = try AvatarRenderer(pack: pack)
try renderer.frame(bs: controls, pose: [0, 0, 0, 0, 0, 0, 0])   // 16 mouth + 3 eye controls, 7 head-pose numbers
let image = renderer.makeCGImage()                        // or renderer.readRGBA()
```

## What does not work yet

- **No lips.** The model that turns speech into mouth controls (`src/local-motion.js`) is not ported. You supply the controls.
- **No audio.** Nothing is played or listened to.
- **No watermark.** Free library avatars carry a "Powered by stork.ai" mark that the web client draws; this renderer does not draw it yet, so do not ship it with those avatars until it does.
- **No idle animation, no view.** There is no `MTKView`, no blink, no head movement loop; `frame()` draws one picture offscreen and waits for it.
- **No iOS demo app**, and nothing here has run on an iPhone or iPad. The library compiles for iOS; that is all that has been checked.
- The web client's draw-order worker is not mirrored: the sort runs on the calling thread every frame (about 1 ms on an Apple M5).

## Command line

```sh
swift build -c release
.build/release/storklive-render --avatar ~/repos/stork-live-avatars/a --frames frames.json --out out [--bench 200]
```

`frames.json` is a list of `{ "bs": [...], "pose": [...] }`, with an optional `"name"` per frame (the PNG's file name). `--bench n` also reports the time for one frame. Avatar files: the free library is the npm package [`stork-live-avatars`](https://www.npmjs.com/package/stork-live-avatars).

## Checking it against the web renderer

```sh
Tools/parity.sh ~/repos/stork-live-avatars/a
```

This builds the package, makes four test frames from real data (`Tools/make-frames.mjs`: resting face, open mouth, the most turned head pose of `assets/idle`, and a blink with the head turned another way), draws them natively and in headless Chrome (`Tools/reference.mjs`, which uses `src/gpu.js` untouched and no watermark), and prints PSNR per frame (`Tools/compare.mjs`). It exits with an error if any frame is under 35 dB.

`reference.mjs` needs Node, Google Chrome, and `playwright-core` installed somewhere: set `PLAYWRIGHT_FROM` to a folder whose `node_modules` has it.

Measured on 2026-12-02, Apple M5, Chrome's WebGL2 on ANGLE/Metal, faces `a` to `d`, four frames each: 92.9 to 99.3 dB, and no pixel differs by more than 1 step out of 255.

## Tests

```sh
swift test
```

The tests read face `a` from `$STORKLIVE_AVATARS`, or from a `stork-live-avatars` folder next to this repository; without it those tests are skipped.

## How it differs from the web code

- The static per-Gaussian data and the per-frame triangle data are Metal buffers, not RGBA32F textures (same 32-bit floats).
- The draw order is read from a buffer by instance number, not from an instanced vertex attribute.
- Metal's first framebuffer row is the top one, so the fragment shader uses `position.y` where the GLSL has `uSize - gl_FragCoord.y`.
- Shaders are compiled from a string in `Sources/StorkLive/Shaders.swift` when the renderer starts, so `swift build` needs no Metal build step.
