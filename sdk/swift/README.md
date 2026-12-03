# StorkLive for Swift (Metal)

A native port of the [Stork Live](https://www.stork.ai/live) avatar renderer: the same ~137,600 Gaussians, drawn with Metal instead of WebGL2. iOS 16+ and macOS 13+, no third-party dependencies.

**Status: milestone 3.** She idles, and she speaks: give the view a sound file or a live audio stream and her lips follow it, with the sound played in step. The picture matches the web renderer's, the lip model matches the web client's to 3 parts in a million, and the mark of free avatars is drawn. It has run on one iPhone (15 Pro Max).

## Use it

Add the package (`sdk/swift` of this repository), then in SwiftUI:

```swift
import SwiftUI
import StorkLive

struct Presenter: View {
    @State private var face: StorkLiveView?
    var body: some View {
        VStack {
            StorkLiveAvatarView(avatar: "a") { face = $0 }        // "a" to "h" are free library faces; or "https://…/name", or a file path, without extension
                .aspectRatio(1, contentMode: .fit)
            Button("Speak") {
                Task { try await face?.speak(url: Bundle.main.url(forResource: "reply", withExtension: "wav")!) }
            }
        }
    }
}
```

Live sound from a voice agent, piece by piece as it arrives (mono floats at any sample rate):

```swift
try face.appendAudio(samples, sampleRate: 24000)   // the first piece starts her speaking; each piece is heard 0.215 s after you append it
face.stop()                                         // when the turn is over
```

## What works

- `AvatarPack` reads an avatar file (`.json` + `.bin`) exactly as `src/pack.js` does, with all its compact encodings (`q16`, `bary2`, `as: int32`, `attrs`), and refuses a file whose `__format.version` is newer than 1.
- `AvatarRenderer` does what `GpuAvatar` in `src/gpu.js` does: the face mesh from the controls, the small network's 24 blend weights, the back-to-front sort on the processor (the 16-bit counting sort of `src/order.js`, with the exact-depth step the web client runs with), then three Metal passes: mix the stored offsets, place/project/blend every Gaussian, copy to an 8-bit 512x512 picture. The shaders are the GLSL translated to Metal Shading Language with the same constants.
- **The mark.** An avatar file that carries `wm_pill_png`, `wm_bird_png` and `wm_meta` (every free library face) is always drawn with the "Powered by stork.ai" lockup and the bird's 26-second round, a port of `setWatermark` / `_wmDraw`. There is no option to turn it off. A file without those entries shows none. In `StorkLiveView` the lockup is a link, as on the web.
- `StorkLiveView` (an `MTKView`; `StorkLiveAvatarView` in SwiftUI) runs the idle behaviour of `_tick` in `src/stork-live.js`: a 25-a-second clock, the blink schedule, the head track and resting mouth from the idle assets (bundled in the package), and `setMouth(_:)` for mouth controls from outside. It does not wait on the main thread: per-frame data goes into a ring of three buffers, the sort runs on a background queue and a frame is drawn with the newest order that has arrived (one frame old in practice), and frames are handed to the display without waiting for the graphics chip. `stats` reports frames drawn, frame time, processor and graphics-chip time.
- **The lip model.** `LipModel` is `src/local-motion.js` in Swift with Accelerate: log-mel front end (512-point FFT, 80 bands, 10 ms hop), two convolutions, two GRU layers, the output head, and the same streaming bookkeeping, so it can be fed pieces of any size. `LocalMotion` adds the silence gate. The weights (`assets/motion.*`) are bundled in the package. Nothing leaves the device.
- **Speaking.** `speak(url:)`, `speak(pcm:sampleRate:)`, `appendAudio(_:sampleRate:)` and `stop()` on `StorkLiveView` follow `speak` in `src/stork-live.js`, with AVAudioEngine for Web Audio: the sound is resampled to 16 kHz, goes to the model at once and to the loudspeaker 0.215 s later, video frame f is due at tPlay + (f - 1) / 25, the mouth eases back to rest when frames run out, and `stats.lipFramesDrawn` / `lipFramesLate` are counted as the web client counts `stats.drawn` / `stats.late`. On iOS the audio session is set to playback (spoken audio).
- `storklive-render` (macOS command line) draws frames offscreen and writes PNG files, opens the live view for a few seconds (optionally speaking a file) and prints its statistics, or dumps the lip model's track for a WAV file.
- `Demo/` is an iOS app that shows one library face full width, has her say a sentence, and records what it drew.
- Parity tools in `Tools/` compare the picture and the lip model's output with the web client's.

```swift
import StorkLive

// one picture, offscreen
let pack = try AvatarPack(base: "/path/to/a")            // a.json + a.bin
let renderer = try AvatarRenderer(pack: pack)
try renderer.frame(bs: controls, pose: [0, 0, 0, 0, 0, 0, 0])   // 16 mouth + 3 eye controls, 7 head-pose numbers
let image = renderer.makeCGImage()                        // or renderer.readRGBA()
```

## What does not work yet

- **No microphone helper.** `appendAudio` takes samples; capturing a microphone or a WebRTC track and handing its samples over is up to the app.
- **No motion server.** Only the on-device model is ported (`ServerMotion` of the web client is not).
- A live stream that arrives in bursts or stalls is played as it comes; if the stream falls behind real time the lips run ahead of the voice until the next `stop()`. (The web client has the same weakness in a different form.)
- The sound is played at 16 kHz mono, as the web client plays it.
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
.build/release/storklive-render --avatar a --live 11 --speak ../../examples/sample.wav [--volume 0]    # the same, speaking a file
.build/release/storklive-render --lip ../../examples/sample.wav --out track.json [--chunk 1024]        # the lip model's mouth controls for a 16 kHz WAV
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

## Checking the lip model against the web client

```sh
Tools/lip-parity.sh            # examples/sample.wav in pieces of 1,024 samples; or: Tools/lip-parity.sh speech.wav 480
```

`Tools/lip-reference.mjs` runs the web client's own model (`src/local-motion.js`, untouched) in Node over the WAV file and dumps every frame; `storklive-render --lip` does the same with the Swift model; the script prints the largest difference over all frames and controls and fails above 1e-3.

Measured on 2026-12-02 for `examples/sample.wav` (9 s, 221 frames x 16 controls, values up to 2.66): largest absolute difference **2.6e-6**, mean 3.4e-7, for the network alone and with the silence gate, and the same for pieces of 160, 777, 1,024 and 4,096 samples. The Swift model takes about 1.3 ms per second of speech on an Apple M5.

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

The app shows face `a` from the free library. She idles for five seconds, says the web example's sentence (`examples/sample.wav`, 9 s) once while the app measures, and says it again while the app records. It leaves its evidence in its Documents folder: `stats.json`, `frame.png` (one finished picture), `speak.mp4` (every finished 512x512 picture of the second sentence at 25 a second, with the sound where the listener heard it), and `launch.txt`.

```sh
xcrun devicectl device copy from --device <device id> --domain-type appDataContainer --domain-identifier ai.stork.livedemo \
  --source Documents/speak.mp4 --destination speak.mp4
```

Measured on 2026-12-02 on an iPhone 15 Pro Max (A17 Pro, iOS 27.2.1), Release build, 1290-pixel-wide drawable:

| | idling (5 s) | speaking (9 s sentence) |
|---|---|---|
| frames | 131 drawn, 0 skipped, 25.0 a second | 242 drawn, 0 skipped, 25.1 a second |
| lip frames | | 236 drawn, 1 late |
| lip model | | 1.7 ms per second of speech |
| main thread per frame | 0.9 ms mean, 2.3 ms at the 95th percentile | 0.7 ms mean, 0.8 ms at the 95th percentile |
| graphics chip per frame | 9.3 ms mean, 16.8 ms at the 95th percentile | 9.3 ms mean, 16.7 ms at the 95th percentile |
| start of a frame's work to drawn | 11.3 ms mean, 18.6 ms at the 95th percentile | 11.1 ms mean, 18.5 ms at the 95th percentile |
| memory (phys_footprint) | 198 MB | 184 MB after the sentence; 212 MB after recording the movie |

Thermal state at the end (about 27 s after launch): nominal. The recorded movie has 249 pictures (1 dropped by the recorder) over 9.96 s, and its sound starts 0.223 s in. (A longer idle run in milestone 2: 507 frames in 20 s, none skipped, 208 MB.)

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
- Speaking: a sound file is handed to the lip model all at once (followed by the same stretch of silence the web client's audio graph would add), not in real time; the model is far ahead of the voice, so frames are never late for a file. The moment the first sample is heard includes the audio output's latency, which the web client does not account for.
- Shaders are compiled from a string in `Sources/StorkLive/Shaders.swift` when the renderer starts, so `swift build` needs no Metal build step.
