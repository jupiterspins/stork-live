# StorkLive for Swift (Metal)

A native port of the [Stork Live](https://www.stork.ai/live) avatar renderer: the same ~137,600 Gaussians, drawn with Metal instead of WebGL2. iOS 16+ and macOS 13+, no third-party dependencies.

**Status: milestone 4.** She idles, speaks a sound file, and speaks for a live voice agent: hand the view the agent's audio as it arrives and her lips follow what is heard. The picture matches the web renderer's, the lip model matches the web client's to 3 parts in a million, and the mark of free avatars is drawn. It has run on one iPhone (15 Pro Max), including with a real agent (Gemini Live).

## Install

In Xcode: File > Add Package Dependencies, and give this repository's address. In a `Package.swift`:

```swift
dependencies: [.package(url: "https://github.com/jupiterspins/stork-live.git", from: "<version>")],
targets: [.target(name: "App", dependencies: [.product(name: "StorkLive", package: "stork-live")])]
```

The manifest at the repository's root offers the library only (iOS 16+, macOS 13+, no dependencies). This folder, `sdk/swift`, has its own manifest with the command-line tool and the tests.

## Use it

```swift
import SwiftUI
import StorkLive

struct Presenter: View {
    @State private var face: StorkLiveView?
    var body: some View {
        VStack {
            // "a" to "h" are free library faces; or "https://…/name", or a file path, without extension. The key is free (see below).
            StorkLiveAvatarView(avatar: "a", siteKey: "pk_stork_…") { face = $0 }
                .aspectRatio(1, contentMode: .fit)
            Button("Speak") {
                Task { try await face?.speak(url: Bundle.main.url(forResource: "reply", withExtension: "wav")!) }
            }
        }
    }
}
```

In UIKit or AppKit the view is `StorkLiveView(avatar: "a", siteKey: "pk_stork_…")`.

While sound is heard she moves her head like a speaker. Between sentences, and in the pauses of a voice agent's stream, the head sways slowly (`.natural`, the default) or holds still and only breathes and blinks (`.still`): `StorkLiveAvatarView(avatar: "a", idle: .still)`, or `view.idle = .still` at any time. `.track` keeps the speaking movement all the time, as before 0.2.1. Mouth controls given with `setMouth(_:)` count as speech too.

The lips are smoothed between the lip model's 40 ms frames (`view.smooth`, 0 to 1, default 0.8: no flicker, no added delay), and the view draws up to 60 frames a second (`view.maxFramesPerSecond`), blending mouth, blinks and head between the 25 motion steps a second. A device that falls behind draws 30, then one frame per step. Lip frames from `pushPlayedAudio` (host audio) are smoothed and blended the same way, and so are the listening nods and thinking glances. (0.2.2) The display link runs at 60 a second whatever the drawing rate and every callback does the per-step bookkeeping, so every 25 fps step is counted (spoken time, lip counters, blinks, head) at 60, 30, 25 or 20 pictures a second; `stats.framesDrawn` and `stats.fps` count pictures, `stats.stepsShown` and `stats.stepsSkipped` count steps. `onFrame` gets one picture per step, showing the step's own moment.

## Site key and what is counted

Stork Live is free for any number of sessions, and each session is counted. A site key is free: sign in at [stork.ai/dashboard/live](https://www.stork.ai/dashboard/live), add your app's bundle identifier, and pass the key as `siteKey`. The dashboard then shows your sessions and spoken minutes.

- **In a debug build** no key is needed, and the band below is never shown.
- **A release build without a key** works the same and shows a small band across the top of the picture asking for one. So does a key that belongs to another app. A tap on the band opens the dashboard.
- **What is sent:** when an avatar has loaded, the key, which face (a library letter, or just "own" for a file or address of yours), this client's name and version, the platform (`ios` or `macos`), the app's bundle identifier, and whether it is a debug build; while she speaks, for how long (at most once a minute, and once more when the view leaves its window or the app goes to the background). Nothing about the person using the app is sent: no device or advertising identifier, no cookie, no audio. The requests carry a fixed `User-Agent` (`stork-live-swift/0.3.0`) instead of the app's name and system version.
- **The avatar never waits for these calls** and works the same if they fail or the device is offline. The code is in [`Sources/StorkLive/Session.swift`](Sources/StorkLive/Session.swift).

"Debug" is how your app was built: the package is compiled from source with your app, in your app's configuration, and reads `#if DEBUG`.

## With a live agent

Voice agents (Gemini Live, OpenAI Realtime, your own text-to-speech) send a reply as pieces of PCM, usually faster than it can be spoken. Hand each piece over as it arrives, on the main thread:

```swift
// a piece of the agent's reply: 16-bit little-endian mono PCM at 24 kHz
func received(_ data: Data) {
    var samples = [Float](repeating: 0, count: data.count / 2)
    data.withUnsafeBytes { raw in
        for i in 0..<samples.count { samples[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 }
    }
    try? face.appendAudio(samples, sampleRate: 24000)
}

func userInterrupted() { face.stop() }          // drops what is queued; her mouth eases back to rest
```

- Pieces are queued and played without gaps at the rate they come in; the lip model gets them at once (resampled to 16 kHz), so her lips are ready before the sound is.
- The first piece of a reply is heard 0.32 s after it arrives (`speechDelay`): the lip model's head start. Lip frame f is due at tPlay + (f - 1) / 25, as on the web.
- If the stream stalls, the pause becomes silence and the reply carries on; after more than a second without sound the reply is over, and the next piece starts a new one. You do not have to say when a reply ends.
- After `stop()`, ignore what the agent still sends for that turn: a piece appended after `stop()` starts a new reply.
- `stats` has, for the newest reply: `speechAudioSeconds`, `firstLipFrameAfterSeconds`, `lipFramesDrawn`, `lipFramesLate`.

`Demo/StorkLiveDemo/AgentDemo.swift` is a complete Gemini Live client in about 100 lines of URLSession.

## In a call: host audio

When your app already owns the audio (a LiveKit or other WebRTC call with `.playAndRecord` / `.voiceChat` and echo cancellation, or your own player), the SDK must not play anything or touch `AVAudioSession`: setting `.playback` mid-call would cut the microphone and the echo canceller. Put the view in host-audio mode and show it what you played:

```swift
import LiveKit          // LiveKit Swift SDK 2.x
import StorkLive

let face = StorkLiveView(avatar: "a", siteKey: "pk_stork_…")
face.audioMode = .host                    // the SDK never touches AVAudioSession or an audio engine
face.conversationState = .listening       // nods while the person talks; .thinking glances aside; .speaking; .idle

/// Receives every buffer LiveKit renders for the agent's track, on LiveKit's audio thread.
final class LipFeed: NSObject, AudioRenderer {
    let face: StorkLiveView
    init(_ face: StorkLiveView) { self.face = face }
    func render(pcmBuffer: AVAudioPCMBuffer) {
        face.pushPlayedAudio(pcmBuffer)    // real-time safe: copies into a lock-free ring; Float32 or Int16, interleaved or not, any rate
    }
}
let feed = LipFeed(face)
agentTrack.add(audioRenderer: feed)       // the agent's RemoteAudioTrack; keep `feed` alive while the call lasts

// barge-in: the person talks over the agent
face.flush()                              // lip frames not yet shown are dropped; the mouth eases shut
```

- `pushPlayedAudio` takes an `AVAudioPCMBuffer` (Float32, Int16 or Int32; interleaved or planar; any channel count and sample rate) or raw `UnsafeBufferPointer<Float>` / `<Int16>` samples with `sampleRate` and `channels`. Call it from one thread at a time, in real time, as the sound is played. On the audio thread it only downmixes into a lock-free single-producer ring: no allocation, no lock. A queue drains the ring every 10 ms, resamples to 16 kHz (8th-order low-pass, then linear interpolation), runs the lip model and stamps each 40 ms frame with the moment its sound was pushed.
- **Lip sync.** The lip model needs to hear about 0.2 s ahead, so the lips trail the pushed sound by `face.lipLatency` (0.265 s: the model's look-ahead and working time 0.215 s, one 10 ms drain, one video frame; the mouth for a moment of sound is shown unblended 0.265 s after it was pushed). For lips and voice to meet, delay your playout by `lipLatency`: people notice sound that **leads** the lips by more than about 45 ms much sooner than sound that trails them. If you cannot delay the call's playout, the lips will trail the voice by `lipLatency`.
- Silence shuts the mouth (the lip model's gate); after a second of silence the model rests and the next sound wakes it with the 0.24 s before it. A gap of more than 0.5 s in the pushes ends the stream; the next push starts a new one.
- Tapped call audio can be quiet: `face.lipInputGain` multiplies what the model hears (never what is played), and `face.lipSilenceThreshold` (RMS, default 0.012) decides what counts as silence, for the mouth and for the head.
- `speak` and `appendAudio` throw `StorkLiveError.wrongAudioMode` in host mode. `.managed` (the default) is the behaviour before 0.3.
- In SwiftUI, `StorkLiveController` does the same without reaching for the view: `@StateObject var avatar = StorkLiveController(audioMode: .host)`, `StorkLiveAvatarView(avatar: "a", controller: avatar)`, then `avatar.pushPlayedAudio(_:)` from the audio thread, `avatar.conversationState`, and `@Published` `phase` (`.loading(progress)`, `.ready`, `.failed(error)`), `error`, `isSpeaking`, `isDegraded`.

## Settings for apps (0.3)

- **Audio session when the SDK plays** (`.managed` audio mode): `sessionPolicy = .managed` (default; `.playback` / `.spokenAudio`, activated on the first sound, as before), `.managed(category:mode:options:)` (for example `options: [.mixWithOthers]`), or `.hostManaged` (your app configures the session; the SDK only plays into it). An interruption (a phone call, Siri) or a lost route (headphones unplugged) ends the reply in progress; an engine reconfiguration (route or format change) ends it and reconnects the engine for the next one.
- **Avatar cache.** Avatars are kept in Application Support (excluded from backup), keyed by their full address. `try await StorkLiveAssets.prefetch("a", sha256: "…", progress: { … })` downloads ahead of time; `view.load(avatar: "a", sha256: "…")` loads from the cache. `sha256` is `cat a.json a.bin | shasum -a 256`: a download that does not match is refused and never stored, a cached copy that does not match is deleted. `view.load(contentsOf: Bundle.main.url(forResource: "anna", withExtension: "json")!)` loads a pack shipped in the app. `AvatarLoader.libraryBaseURL` points library names at your own server or a pinned release (`…/stork-live-avatars@1.0.3/`) instead of the moving `@1` tag. `StorkLiveAssets.maxCacheAge` (30 days) refreshes when online; offline the old copy is used. Errors reaching `onError` are `StorkLiveError` (`.network`, `.integrity`, `.format`, `.gpu`, …).
- **Telemetry.** `view.telemetryEnabled = false` (before the avatar loads) makes no counting call at all; `telemetryEndpoint` sends them to your own server. The asset download is then the only network use.
- **Lifecycle and power.** Drawing pauses in the background and when the view leaves its window; in `.managed` audio mode speech stops on backgrounding. The view draws up to `maxFramesPerSecond` (60; `normalFramesPerSecond` is the same setting), blended between the avatar's 25 steps a second, and at most 20 (`degradedFramesPerSecond`, still blended, every step still counted) when the device is hot (thermal state serious or critical) or in Low Power Mode: watch `isDegraded` / `onDegradedChange` to fall back to your own picture. `StorkLiveView.canRender()` says whether the device has Metal and enough memory.
- **Accessibility.** The view is an accessibility element labelled "AI avatar" (set `accessibilityLabel` / `isAccessibilityElement` as you like). With Reduce Motion on she holds her head still (no sway, nods or glances) and the mark's bird stays put (`respectsReduceMotion`). `watermarkTapsEnabled = false` stops taps on the mark and the band from opening links.
- `onSpeakingChange` / `isSpeaking` say when she is heard; `nod()` asks for one small nod (rate-limited), for example when the person finishes a sentence.

## What works

- `AvatarPack` reads an avatar file (`.json` + `.bin`) exactly as `src/pack.js` does, with all its compact encodings (`q16`, `bary2`, `as: int32`, `attrs`), and refuses a file whose `__format.version` is newer than 1.
- `AvatarRenderer` does what `GpuAvatar` in `src/gpu.js` does: the face mesh from the controls, the small network's 24 blend weights, the back-to-front sort on the processor (the 16-bit counting sort of `src/order.js`, with the exact-depth step the web client runs with), then three Metal passes: mix the stored offsets, place/project/blend every Gaussian, copy to an 8-bit 512x512 picture. The shaders are the GLSL translated to Metal Shading Language with the same constants.
- **The mark.** An avatar file that carries `wm_pill_png`, `wm_bird_png` and `wm_meta` (every free library face) is always drawn with the "Powered by stork.ai" lockup and the bird's 26-second round, a port of `setWatermark` / `_wmDraw`. There is no option to turn it off. A file without those entries shows none. In `StorkLiveView` the lockup is a link, as on the web.
- `StorkLiveView` (an `MTKView`; `StorkLiveAvatarView` in SwiftUI) runs the idle behaviour of `_tick` in `src/stork-live.js`: a 25-a-second clock, the blink schedule, the head movement of `_headPose` (the head track while sound is heard, a slow sway or stillness while silent) and resting mouth from the idle assets (bundled in the package), and `setMouth(_:)` for mouth controls from outside. It does not wait on the main thread: per-frame data goes into a ring of three buffers, the sort runs on a background queue and a frame is drawn with the newest order that has arrived (one frame old in practice), and frames are handed to the display without waiting for the graphics chip. `stats` reports frames drawn, frame time, processor and graphics-chip time.
- **The lip model.** `LipModel` is `src/local-motion.js` in Swift with Accelerate: log-mel front end (512-point FFT, 80 bands, 10 ms hop), two convolutions, two GRU layers, the output head, and the same streaming bookkeeping, so it can be fed pieces of any size. `LocalMotion` adds the silence gate. The weights (`assets/motion.*`) are bundled in the package. Nothing leaves the device.
- **Site key and counted sessions.** `Session` is `src/session.js`: one call when an avatar has loaded, the time she has spoken at most once a minute. The band of a release build without a key is `setNotice` / `_noticeDraw` of `src/gpu.js`, drawn with CoreText on the mark's layer (an avatar file without a mark gets that layer for it).
- **Speaking.** `speak(url:)`, `speak(pcm:sampleRate:)`, `appendAudio(_:sampleRate:)` and `stop()` on `StorkLiveView` follow `speak` in `src/stork-live.js`, with AVAudioEngine for Web Audio: the sound goes to the model at once (resampled to 16 kHz) and to the loudspeaker a moment later, video frame f is due at tPlay + (f - 1) / 25, the mouth eases back to rest when frames run out, and `stats.lipFramesDrawn` / `lipFramesLate` are counted as the web client counts `stats.drawn` / `stats.late`. On iOS the audio session is set to playback (spoken audio).
- **Live audio.** `appendAudio` takes a voice agent's reply in bursts at any sample rate: gapless queueing, pauses filled with silence, a new reply after a pause of more than a second, `stop()` as interruption, and nothing that grows over a long session (see "With a live agent").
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

- **No microphone helper.** `appendAudio` and `pushPlayedAudio` take samples; tapping a WebRTC track (for example with LiveKit's `AudioRenderer`, above) is up to the app.
- **No motion server.** Only the on-device model is ported (`ServerMotion` of the web client is not).
- A live stream that delivers slower than real time is played with pauses (each filled with silence); nothing stretches or skips sound to catch up. A stream that arrives in real time with more than about 30 ms of jitter gets short silences put in.
- The head start is 0.32 s, one video frame (0.04 s) more than the web client's, because this client looks a lip frame up once per video frame.
- Audio interruptions and route changes are handled in `.managed` mode (the reply ends; the next one plays on the new route) but have only been run in unit tests and on the simulator, not on a phone. Bluetooth's long output delay is not compensated.
- Host-audio mode has been tested in unit tests and on the simulator, not yet in a real LiveKit call on a phone.
- The sound is played mono at the sample rate it is given.
- Measured on one phone only (iPhone 15 Pro Max). Older and smaller devices, iPad, and Intel Macs are untested.
- The mark's bird is drawn by CoreGraphics where the web uses a 2D canvas: same place, size, angle and timing, but its edges are smoothed slightly differently (see the numbers below).

## Command line

```sh
swift build -c release
.build/release/storklive-render --avatar ~/repos/stork-live-avatars/a --frames frames.json --out out [--bench 200]
```

`frames.json` is a list of `{ "bs": [...], "pose": [...] }`, with an optional `"name"` per frame (the PNG's file name) and an optional `"t"` (the mark's clock in seconds, so its animation can be compared at a fixed moment). `--bench n` also reports the time for one frame. `--notice key` (or `site`) draws the band across the top as well.

```sh
.build/release/storklive-render --avatar a --live 10 --out out     # the live view in a window for 10 s, then its statistics and out/live.png
.build/release/storklive-render --avatar a --live 11 --speak ../../examples/sample.wav [--volume 0]    # the same, speaking a file
.build/release/storklive-render --avatar a --live 4 --site-key pk_stork_… --session-log                # with your site key; prints the counting calls and their answers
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

The app shows face `a` from the free library. Give it a site key registered for `ai.stork.livedemo` in the environment variable `STORK_SITE_KEY` (`-e '{"STORK_SITE_KEY":"pk_stork_…"}'` on the launch line); a Release build without one shows the band, in its recordings too. She idles for five seconds, says the web example's sentence (`examples/sample.wav`, 9 s) once while the app measures, and says it again while the app records. It leaves its evidence in its Documents folder: `stats.json`, `frame.png` (one finished picture), `speak.mp4` (every finished 512x512 picture of the second sentence at 25 a second, with the sound where the listener heard it), and `launch.txt`.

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

Thermal state at the end (about 27 s after launch): nominal. The recorded movie has 249 pictures (1 dropped by the recorder) over 9.96 s, and its sound starts 0.223 s in. (A longer idle run in milestone 2: 507 frames in 20 s, none skipped, 208 MB.) These numbers are from before the head start was lengthened from 0.215 s to 0.32 s; a re-run afterwards gave 236 lip frames drawn and none late for the sentence, and the movie's sound starting 0.355 s in.

### With a real agent

Launched with the environment variable `STORK_DEMO_MODE=agent` (or the argument `-agent`), the app connects to Google's Gemini Live API with a single-use token from Stork's backend, asks two things in text, and feeds the spoken replies to `appendAudio` as they arrive. The first reply is played to its end and recorded (`agent.mp4`); the second, sent after the first has finished, is interrupted with `stop()` 1.5 s after it starts.

```sh
xcrun devicectl device process launch --device <device id> --console -e '{"STORK_DEMO_MODE":"agent"}' ai.stork.livedemo
```

Measured on 2026-12-02 on the same iPhone 15 Pro Max (model `gemini-4-live`, 24 kHz audio; connecting and setting up took 1.5 s):

| | reply 1 (played to the end) | reply 2 (interrupted) |
|---|---|---|
| sound received | 10.54 s in 38 pieces, over 9.4 s | 2.89 s in 18 pieces before the stop |
| prompt sent to first piece | 0.61 s | 0.62 s |
| first piece to first lip frame on screen | 0.33 s | 0.31 s |
| lip frames | 276 drawn, 3 late | 39 drawn, 0 late |
| frames | 313 drawn, 0 skipped, 24.9 a second | 74 drawn, 0 skipped, 25.0 a second |
| silence put into the reply | none | none |
| `stop()` | | 1.50 s after her voice began: 1.39 s of queued sound dropped, no lip frame after it, 3 later pieces ignored |
| memory (phys_footprint) | 214 MB (while recording the movie) | 187 MB |

Thermal state at the end: nominal. The movie has 313 pictures over 12.6 s with the reply's sound starting 1.06 s in.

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
- Speaking: sound is queued in an AVAudioPlayerNode and the lip model is given it the moment it arrives, so for a file or a burst the model is far ahead of the voice. The web client pulls sound through a live audio graph in real time; where that graph would deliver silence (after the end of a reply, or when a stream stalls), this client gives the model silence itself. The moment a sample is heard includes the audio output's latency, which the web client does not account for.
- Shaders are compiled from a string in `Sources/StorkLive/Shaders.swift` when the renderer starts, so `swift build` needs no Metal build step.
