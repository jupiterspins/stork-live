# StorkLive for Android (OpenGL ES 3)

A native port of the [Stork Live](https://www.stork.ai/live) avatar renderer: the same ~137,600 Gaussians, drawn with OpenGL ES 3.0 instead of WebGL2, in Kotlin. Android 8.0+ (API 26), no third-party dependencies.

**Status: first working version, measured on one phone (Pixel 6 Pro).** She idles and she speaks: give the view speech samples and her lips follow them, with the sound played in step. The picture matches the web renderer's (52 dB PSNR, no pixel off by more than 4 of 255), the lip model's output is identical to the web client's, and the mark of free avatars is drawn. **With the web client's shaders unchanged it does not reach 25 pictures a second on that phone** (18 to 19; the phone was also hot, see the numbers). A two-line change to the vertex shader (`tightQuads`) gives the same pixels at 24 to 25 a second; it was optional when this was written and has been the default since 0.2.0 (see below).

**Since these measurements `tightQuads` is on by default** (the same change is now in the web and Swift renderers). The "web shader" columns below are the old default; set `tightQuads = false` to reproduce them.

## Use it

```kotlin
dependencies {
    implementation("ai.stork:storklive:0.3.1")      // Maven Central
}
```

The library's own manifest brings two things into your app, so there is nothing to add by hand:

- `android.permission.INTERNET`, to download avatars and to count sessions (see "Site key and what is counted");
- `<uses-feature android:glEsVersion="0x00030000" android:required="true" />`: the avatar needs OpenGL ES 3.0, and with this line Google Play does not offer your app to the few devices without it. If the avatar is an optional part of your app, override it in your own manifest with `<uses-feature android:glEsVersion="0x00030000" android:required="false" tools:replace="android:required" />` and handle `onError`.

Its only dependency is the Kotlin standard library. It needs no ProGuard/R8 rules. minSdk 26.

```kotlin
import ai.stork.live.StorkLiveView

val face = StorkLiveView(context)
layout.addView(face)                       // any size; the square picture is centred in it
face.onReady = { /* she is on screen */ }
face.onError = { e -> Log.e("app", "avatar failed", e) }
face.siteKey = "pk_stork_…"                // free: https://www.stork.ai/dashboard/live; not needed in a debug build
face.load("a")                             // "a" to "h" are free library faces; or "https://…/name", or a file path, without extension

face.speak(pcm, 24000)                     // a whole sentence: mono floats at any sample rate
```

Live sound from a voice agent, piece by piece as it arrives:

```kotlin
face.appendAudio(samples, 24000)           // the first piece starts her speaking; each piece is heard 0.215 s after you append it
face.stop()                                // when the turn is over
```

While sound is heard she moves her head like a speaker. Between sentences, and in the pauses of a voice agent's stream, the head sways slowly (`StorkLiveIdle.NATURAL`, the default) or holds still and only breathes and blinks: `face.idle = StorkLiveIdle.STILL`, at any time. `StorkLiveIdle.TRACK` keeps the speaking movement all the time, as before 0.2.2.

The lips are smoothed between the lip model's 40 ms frames (`face.smooth`, 0 to 1, default 0.8: no flicker, no added delay), and the view draws up to 60 frames a second (`face.maxFramesPerSecond`), blending mouth, blinks and head between the 25 motion steps a second. A phone that falls behind draws 30, then one frame per step; misses are ignored for 3 s after a load or a resume and one is forgotten every 10 s without one, so a phone climbs back. Steps passed between two pictures (below 25 a second, or a hitch) are still counted and stepped through; `stats.framesDrawn` and `stats.fps` count pictures, `stats.stepsShown` and `stats.stepsSkipped` count steps (`framesSkipped` is deprecated: it always counted steps). Lips from `pushPlayedAudio` (host audio) are smoothed and blended the same way (no added delay), and so are the listening nods and looks aside.

Call `face.onResume()` / `face.onPause()` from your activity (it is a `GLSurfaceView`), and `face.destroy()` when done. `face.stats` reports frames drawn and skipped, processor and graphics-chip time per frame (mean and 95th percentile), lip frames drawn and late, and the lip model's cost. `face.tightQuads = true` before `load()` turns on the faster quads described below.

Since 0.3.0 the view can follow a lifecycle instead: `face.bindLifecycle(lifecycleOwner)` pauses drawing and speech on ON_STOP, resumes on ON_START and calls `destroy()` on ON_DESTROY (the library is compiled against `androidx.lifecycle:lifecycle-common` but does not bring it in; any app with a `LifecycleOwner` has it). Without it, the view also frees itself when it is detached from an Activity that is finishing (`releaseWhenActivityFinishes`, default true). A second `load()` while one is still loading now replaces it (before 0.3.0 it was silently ignored); `isLoading` and `onLoadProgress(bytes, total)` report the download.

## Lips only: your app plays the sound (a LiveKit / WebRTC call)

When the voice already comes out of your own audio path (a WebRTC call with `USAGE_VOICE_COMMUNICATION` and echo cancellation, your own player), the view must not play it a second time. Switch it to **host-audio mode** and tell it what was played:

```kotlin
face.audioMode = AudioMode.HOST            // the view creates no AudioTrack and never requests audio focus

// livekit-android 2.x: a sink on the agent's remote audio track
val sink = object : AudioTrackSink {       // livekit.org.webrtc.AudioTrackSink
    override fun onData(audioData: ByteBuffer, bitsPerSample: Int, sampleRate: Int, numberOfChannels: Int, numberOfFrames: Int, absoluteCaptureTimestampMs: Long) {
        face.pushPlayedAudio(audioData, bitsPerSample, sampleRate, numberOfChannels, numberOfFrames)
    }
}
remoteAudioTrack.addSink(sink)             // and removeSink(sink) when the call ends

face.flush()                               // barge-in: the user interrupted, forget what was pushed and not yet on her lips
face.setConversationState(ConversationState.LISTENING)   // optional: nods while the user talks, a look aside while THINKING
```

- `pushPlayedAudio` may be called from any thread, including WebRTC's audio thread. It copies the samples out of the buffer before it returns (WebRTC reuses it), mixing the channels to mono in the same pass, into a ring buffer allocated up front: **no allocation on that path** (a unit test measures it), and only a short lock. 16-bit (signed little-endian, what WebRTC delivers whatever the `ByteBuffer`'s own byte order says), 32-bit float and 8-bit samples; any rate; the buffer's position is not changed. There are also `ShortArray` and `FloatArray` overloads. Pushes before an avatar has loaded are ignored.
- A worker thread of its own converts to the lip model's 16 kHz and runs the model; the mouth is smoothed and blended as for managed speech (up to 60 pictures a second) and closes in silence (the model's silence gate, `mouthGateThreshold`; the size of the movement is `mouthGain`). Loud sound also moves the head like a speaker's (`isSpeaking`, `onSpeakingChanged`).
- `speak` / `appendAudio` throw in this mode; `pushPlayedAudio` throws in the default `AudioMode.MANAGED`.

### Keeping lips and voice together

A pushed piece is taken to be heard when it is pushed (`AudioTrackSink.onData` runs when the mixer takes the sound for the loudspeaker). The lip model needs to hear a little of what comes after a sound before it can shape the mouth for it (its look-ahead and analysis window), so **the lips trail the pushed sound by `lipLatencyMs`: about 265 ms** (look-ahead 80 ms + window and convolutions 155 ms + 30 ms for the worker; computed, and checked in `HostAudioTest` with the clock stepped by hand; not yet measured on a phone).

People notice sound leading the picture by more than about 45 ms (lips lagging is tolerated somewhat more). What the listener actually sees is `lipLatencyMs` minus the output latency after the sink (the device's buffer: tens of ms on the loudspeaker, often 150 to 250 ms on Bluetooth). So:

1. **Best: delay the playout by `lipLatencyMs`** (minus your output latency) so the sound reaches the ear when the mouth moves. With your own player that is a delay line before the AudioTrack. **LiveKit Android does not offer a playout delay** for remote tracks as far as we know (its audio device module plays what the mixer gives it; the `AudioTrackSink` route itself is the one discussed in livekit/client-sdk-android issue 681); doing it means a custom audio device module, which we have not built or tested.
2. **On Bluetooth** the headset's own latency already makes up most of the gap.
3. **Otherwise accept the lead on the loudspeaker** (about 200 ms: noticeable on a close-up face, less so on a small avatar), or give the avatar the sound earlier than the call plays it: if your agent can send its speech audio ahead (a data stream), push that instead of the played sound, at the moment it is due to be heard.
4. `setMouth(controls)` takes ready-made mouth controls (16 numbers per frame, as the Swift package's `setMouth`) if you compute them elsewhere.

## The managed voice (`AudioMode.MANAGED`, the default)

- **After 0.3.1** (not yet released): a long clip given to `speak()` starts as soon as a short one, and holds up the calling thread less. Pixel 6 Pro, a 22 s clip at 24 kHz, `speak()` to her first speech frame: 0.74 s before, 0.47 s after (release build); 1.65 s before, 0.47 s after (debuggable build).
- Since 0.3.0 the sound is **played at the rate you give it** (24 kHz stays 24 kHz); only the lip model's copy is converted to 16 kHz. Before, the 16 kHz copy was played (narrow-band).
- `audioAttributes` (default `USAGE_MEDIA` / `CONTENT_TYPE_SPEECH`; `USAGE_VOICE_COMMUNICATION` is allowed) and `preferredDevice` apply from the next stream; `volume` applies at once.
- `requestAudioFocus` (default true): transient focus while she speaks. Another app's short sound ducks her voice; a transient loss pauses voice and lips together; a permanent loss stops her. Unplugging a headset (`ACTION_AUDIO_BECOMING_NOISY`) stops her too.

## Avatar files, integrity, telemetry

- Downloads are kept in the app's **files** folder (`files/stork-live/avatars`, not the cache folder), one folder per address + version + expected hash. A download is written to a `.part` file and kept only when complete: its length must match `Content-Length` and it must not be empty (a cut-off download raises `StorkLiveError.Truncated`), and with an expected SHA-256 it must match (`StorkLiveError.IntegrityMismatch`; the file is deleted). The free library's `@1` address moves with each release, so a copy without a pinned hash or version is checked again after `StorkLiveAssets.revalidateAfterMs` (24 h) with a conditional request (nothing is downloaded if unchanged); offline the kept copy is used.
- `face.load("a", sha256 = "…")`; `StorkLiveAssets.prefetch(context, "a", sha256) { bytes, total -> }` (suspending, plain Kotlin: no kotlinx.coroutines; cancelling the caller does not stop a download in progress) or `prefetchBlocking`; `face.load("asset:///faces/anna")` reads `faces/anna.json` / `.bin` from your APK; `StorkLiveAssets.libraryBaseUrl` points the free library elsewhere; `StorkLiveAssets.clearCache(context)`.
- Errors are `StorkLiveError` (`Network`, `Truncated`, `IntegrityMismatch`, `Unsupported`, `Render`) or `AvatarPackException` for a file that is not an avatar.
- `telemetryEnabled = false` sends nothing at all (the band for a release build without a key is decided on the device and still shows); `telemetryEndpoint` changes where sessions are reported.

## Heat, battery, devices, accessibility

- Pictures are drawn up to `maxFramesPerSecond` (60) and blended between the 25 motion steps; at a capped rate below 30 the view asks the Choreographer for a callback only when the next picture is due.
- `adaptivePerformance` (default true): at thermal status "severe" (`PowerManager.addThermalStatusListener`, Android 10+) or in battery saver it draws at most `degradedFramesPerSecond` (20) pictures a second, still blended (the clock still steps through every frame, so blinks and head movement keep their timing, and every step is counted); the missed-step fallback and this cap combine as their minimum; the drawing surface is limited to 720 px at "moderate" and 512 px at "severe". `performance` / `onPerformanceChanged` report it; `suggestFallback` turns true at "critical", for showing a still picture instead.
- `StorkLive.canRender(context)`: OpenGL ES 3.0 present and enough memory (a heuristic). Without OpenGL ES 3.0 `load` reports `StorkLiveError.Unsupported` instead of crashing.
- Accessibility: `contentDescription` defaults to "AI avatar" (set your own), and the view is important for accessibility. With the system's "Remove animations" (`ANIMATOR_DURATION_SCALE` = 0) she holds her head still and makes no gestures, the lips still move (`respectReduceMotion`). `watermarkTapsEnabled = false` stops taps on the mark and the band from opening links.

## Jetpack Compose

A separate artifact, so that apps without Compose never get it through `ai.stork:storklive`: `ai.stork:storklive-compose` (module `storklive-compose`, not yet published; it brings `compose-ui` 1.7.6 and `lifecycle-runtime-compose` 2.8.7 as minimums, your newer versions win).

```kotlin
val avatar = rememberStorkLiveState()
StorkLiveAvatar("a", Modifier.size(240.dp), state = avatar, siteKey = "pk_stork_…", audioMode = AudioMode.HOST,
    conversationState = if (userTalking) ConversationState.LISTENING else ConversationState.IDLE)
if (avatar.isLoading) LinearProgressIndicator(progress = { avatar.progress ?: 0f })
avatar.error?.let { Text("No avatar: ${it.message}") }
// avatar.view?.pushPlayedAudio(...) / speak(...) / flush()
```

It pauses drawing while the screen is stopped and destroys the view when the composable leaves (`AndroidView`'s `onRelease`).


The app needs the `INTERNET` permission to download avatars (the library's manifest asks for it). Avatar files: the free library is the npm package [`stork-live-avatars`](https://www.npmjs.com/package/stork-live-avatars), served by jsDelivr; a downloaded avatar is kept in the app's cache folder.

## Site key and what is counted

Stork Live is free for any number of sessions, and each session is counted. A site key is free: sign in at [stork.ai/dashboard/live](https://www.stork.ai/dashboard/live), add your app's identifier (its package name, such as `com.example.app`), and set the key as `face.siteKey` before `load()`. The dashboard then shows your sessions and spoken minutes.

- **In a debug build** (a debuggable app: `ApplicationInfo.FLAG_DEBUGGABLE`) no key is needed, and the band is never shown.
- **In a release build without a key** the avatar still works and shows a small band across the top of the picture asking for one. The band is also shown when the server does not know the key or the key belongs to another app. A tap on it opens the dashboard.
- **What is sent:** when an avatar has loaded (once per `load`), the key, which face (a library letter, or just `own` for an avatar file of your own), this client's name and version (`android`, `0.2.0`), your app's package name, and whether the build is debuggable; while she speaks, for how long (a running total, at most once a minute, and once more when the view is detached or the app goes to the background). Nothing about the person using your app is sent: no device or advertising identifier, no audio; the request's `User-Agent` is `stork-live-android/0.2.0`, not the phone's model.
- **The avatar never waits for these calls** and works the same if they fail (they are made on their own thread, with an 8-second timeout). The code is in [`Session.kt`](storklive/src/main/kotlin/ai/stork/live/Session.kt), a port of [`src/session.js`](../../src/session.js).

To see what was sent and answered in a release build: `adb shell setprop log.tag.StorkLive DEBUG`, then `adb logcat -s StorkLive` (a debuggable app logs it without the property). The key itself is not logged.

## What works

- `AvatarPack` reads an avatar file (`.json` + `.bin`) exactly as `src/pack.js` does, with its compact encodings (`q16`, `bary2`, `as: int32`, `attrs`), and refuses a file whose `__format.version` is newer than 1. It has no Android dependency (its own small JSON reader), so it is unit-tested on a desktop JVM.
- `AvatarRig` + `DrawOrder` are the processor's part of `GpuAvatar.frame` in `src/gpu.js` and of `src/order.js`: the face mesh from the controls, the triangle frames, the small network's 24 blend weights, one depth per Gaussian with the exact-depth step, and the 16-bit counting sort. Sums are kept in doubles and stored as 32-bit floats, as JavaScript does with `Float32Array`, so the numbers handed to the graphics chip are the web client's.
- `AvatarRenderer` is the OpenGL ES 3.0 part, pass for pass: mix the stored offsets into a 16-bit float texture, place/project/blend every Gaussian into a 16-bit float picture, copy to an 8-bit 512x512 picture. **The GLSL is the web client's, character for character** (`Shaders.kt`); one pass is added that scales the finished picture to the view (a browser does that for a canvas). The draw order is worked out on a background thread and a frame is drawn with the newest order that has arrived (measured: always the one made from the frame before), as the web client does with its worker.
- **The mark.** An avatar file that carries `wm_pill_png`, `wm_bird_png` and `wm_meta` (every free library face) is always drawn with the "Powered by stork.ai" lockup and the bird's 26-second round, a port of `setWatermark` / `_wmDraw`, drawn with `android.graphics.Canvas`. There is no option to turn it off. A file without those entries shows none. In `StorkLiveView` the lockup is a link, as on the web.
- `IdleDriver` is the per-frame part of `_tick` in `src/stork-live.js`: the 25-a-second clock, the blink schedule, the head movement of `_headPose` (the head track while sound is heard, a slow sway or stillness while silent) and resting mouth from the idle assets, the translation table of faces other than the first (`_retarget`).
- `LipModel` is `src/local-motion.js`: log-mel front end (512-point FFT, 80 bands, 10 ms hop), two convolutions, two GRU layers, the output head and gains, with the same streaming bookkeeping, so it takes pieces of any size. `LocalMotion` adds the silence gate. Plain Kotlin arithmetic, no ML runtime. Nothing leaves the device.
- **Speaking.** `speak`, `appendAudio` and `stop` follow `speak` in `src/stork-live.js` with `AudioTrack` for Web Audio: the sound is resampled to 16 kHz (`Resampler`, a windowed-sinc filter), goes to the model at once and to the loudspeaker `delay` = 0.215 s later (that much silence is written ahead of the first sample), and video frame f is due when the listener hears stream time (f - 1) / 25. "What the listener hears now" is read from the AudioTrack's own clock (`getTimestamp`), so the phone's output latency is accounted for, and a stream that stalls stalls the lips with it.
- `StorkLiveView` is a `GLSurfaceView`: a `Choreographer` callback asks for frames up to `maxFramesPerSecond`, blended between the 25-a-second motion steps, rebuilds its textures when the graphics context is lost (written, not yet exercised), and keeps statistics.
- `OffscreenGl` + `AvatarRenderer.readRGBA()` draw pictures with no view (tests, snapshots).
- The idle assets and the lip model's weights (`assets/idle.*`, `assets/motion.*`, 3.7 MB) are bundled in the library.
- `demo/` is a small app: face `a` from the CDN, a Speak button, and scripted tests driven from adb.

## What does not work yet

- **Speed with the web shader on a Mali chip.** See the numbers: 18 to 19 pictures a second on a (hot) Pixel 6 Pro; the graphics chip needs about 50 ms per picture. `tightQuads` fixes it on that phone without changing a pixel, but it is a change to the web shader, so it is off until someone decides.
- **Measured on one phone only**, and that phone reported thermal status "severe" throughout because of another app. No other graphics chip (Adreno, PowerVR, Xclipse, older Mali) has run this code. A chip without a float render target (`EXT_color_buffer_half_float` or `EXT_color_buffer_float`) is refused with an error; there is no fallback.
- **Lip sync was checked against the audio clock, not by ear or with a microphone.** The test runs had the volume at 0.
- **No microphone helper and no motion server.** `appendAudio` and `pushPlayedAudio` take samples; capturing a microphone or a WebRTC track is up to the app. `ServerMotion` of the web client is not ported.
- A live stream's last frames: the model needs sound that comes after a frame (two frames of look-ahead), so when a stream simply stops, its last few frames are never made and are counted as late until `stop()`. (A file gets trailing silence, as the web client's audio graph provides.)
- Since 0.3.0 the sound is played at its own rate (before: 16 kHz mono, as the web client plays it).
- **0.3.0 additions (host-audio mode, focus, lifecycle, frame pacing, heat, Compose, conversation states) are unit-tested on the desktop JVM only**: not yet run on a phone. The listening nods, lifted eyes (a brow-raise stand-in: the rig has no brow controls) and looks aside are sized from the presenter's own head movement but have not been looked at on screen.
- The avatar's whole file (13.7 MB) stays in memory while the view lives, so that the textures can be rebuilt after the graphics context is lost.
- The mark's bird is drawn by `android.graphics` where the web uses a 2D canvas: same place, size, angle and timing, but its outline is smoothed slightly differently (see the numbers). The bird's drop shadow while flying is built by hand (a blurred copy of its alpha).
- Version 0.1.0 is on Maven Central (released 2 December 2026, and installed from there into a fresh project). Version 0.2.0 added the site key and counted sessions (3 December 2026). Version 0.2.1 fixes a crash on start when the avatar file is already cached and the surface is not up yet. Version 0.2.2 (18 December 2026) moves the head like a speaker only while sound is heard, and sways slowly or holds still between sentences (`idle`). Version 0.2.3 (19 December 2026) smooths the lips and draws up to 60 frames a second.

## Build

Needs the Android SDK (platform 36) and a JDK that Gradle 9.4 runs on (built here with OpenJDK 21). Android Gradle Plugin 9.2.1, Kotlin 2.3.21.

```sh
cd sdk/android
echo "sdk.dir=$HOME/Library/Android/sdk" > local.properties      # or set ANDROID_HOME
./gradlew test                       # loader encodings, lip model against the JavaScript model, resampler (desktop JVM)
./gradlew :demo:assembleRelease      # demo/build/outputs/apk/release/demo-release.apk (optimised by R8, signed with the debug key)
adb install -r demo/build/outputs/apk/release/demo-release.apk
adb shell am start -n ai.stork.livedemo/.MainActivity            # add: --es siteKey pk_stork_…   (a release build without one shows the "free key" band)
```

A site key is registered for an app identifier. `-PdemoAppId=<id>` builds the same demo under another identifier (it is then started as `<id>/ai.stork.livedemo.MainActivity`).

To use the library from another project, include the `storklive` folder as a module (`include(":storklive")`, `project(":storklive").projectDir = file("…/sdk/android/storklive")`) and depend on `project(":storklive")`.

## The public interface

The module is compiled in Kotlin's explicit-API mode. Public: `StorkLiveView` (with `siteKey`, `idle`, and since 0.3.0 `audioMode`, `pushPlayedAudio`, `flush`, `lipLatencyMs`, `setMouth`, `setSpeaking`, `setConversationState`, the audio, telemetry, performance and accessibility settings), `bindLifecycle`, `AudioMode`, `ConversationState`, `StorkLiveError`, `StorkLivePerformance`, `StorkLiveAssets`, `StorkLive.canRender`, `StorkLiveIdle` and `StorkLiveStats`; `AvatarPack` (and `AvatarPackException`) for loading an avatar yourself; `AvatarRenderer` with `OffscreenGl` for drawing pictures without a view; `LipModel`, `LocalMotion` and `LipFrames` for the mouth controls alone; `readWav`. Everything else (`AvatarRig`, `DrawOrder`, `IdleDriver`, `Resampler`, the shaders, the mark and the band, the audio sessions and the host-audio ring, the download store, the counted session) is `internal`; the idle behaviour is driven through the view (`idle`, `setConversationState`, `setMouth`).

## Publishing

`ai.stork:storklive` goes to Maven Central through the Central Portal with the [`com.vanniktech.maven.publish`](https://github.com/vanniktech/gradle-maven-publish-plugin) Gradle plugin (build-time only). What is published: the release AAR, a sources jar, an empty javadoc jar (Central requires the file; the KDoc is in the sources), the POM and Gradle's module file, each with a signature.

```sh
./gradlew :storklive:publishToMavenLocal                  # into ~/.m2, unsigned, no credentials needed
```

A release is made by `.github/workflows/publish-android.yml` (run it by hand, or push a tag `android-v<version>`): unit tests, then `./gradlew :storklive:publishAndReleaseToMavenCentral`, which uploads, waits for Central's validation and releases automatically. The version is the third argument of `coordinates(...)` in `storklive/build.gradle.kts`; a version can be released once and never changed. Credentials and the signing key come only from Gradle properties (`mavenCentralUsername`, `mavenCentralPassword`, `signingInMemoryKey`, `signingInMemoryKeyPassword`; in CI the environment variables `ORG_GRADLE_PROJECT_…`), never from a file in the repository; nothing is signed when `signingInMemoryKey` is not set.

## Checking it against the web renderer

```sh
tools/parity.sh <adb serial>         # needs Node, Google Chrome and playwright-core (see sdk/swift/Tools/reference.mjs)
```

This builds and installs the demo, has it draw the test frames **offscreen at 512x512 on the phone** (read back with `glReadPixels`, saved as PNG in the app's external files folder, pulled with `adb pull`), draws the same frames with the web renderer in headless Chrome, and prints PSNR. The frames and the web side are the Swift port's tools, reused unchanged: `sdk/swift/Tools/make-frames.mjs` (resting face, open mouth, the most turned head pose of `assets/idle`, a blink with the head turned another way, and four moments of the mark's round), `reference.mjs` (which uses `src/gpu.js` untouched) and `compare.mjs`.

- **Without the mark:** the comparison uses a copy of the avatar's index with the three mark entries left out, on both sides (the demo makes the copy in memory, the script makes one for Chrome). The library itself has no switch for the mark.
- **With the mark:** the avatar file as it is; the mark's clock is set to a fixed time on both sides (`AvatarRenderer.frame(bs, pose, markTime)`; `reference.mjs` does the same to `_wmDraw` on its own object).

Measured on 2026-12-02. Phone: Pixel 6 Pro (Tensor, Mali-G78, "OpenGL ES 3.2 v1.r54p3", Android 17). Web: Chrome's WebGL2 on ANGLE/Metal, Apple M5.

| frame, no mark | whole picture | worst 32x32 block | largest difference | pixels off by more than 8 |
|---|---|---|---|---|
| rest | 51.82 dB | 42.72 dB | 4 of 255 | 0 |
| open-mouth | 52.19 dB | 43.04 dB | 4 | 0 |
| head-turn | 51.99 dB | 43.62 dB | 4 | 0 |
| blink-turn | 52.24 dB | 43.83 dB | 4 | 0 |

The bar was 35 dB. I looked at the pictures: upright, not mirrored, colours right, no holes.

**Where the remaining difference is.** It is one-sided and grows with brightness: over the whole resting picture the phone is never darker than the web, and in the bright half of the range (skin, collar) it is brighter by 1.1 to 1.2 of 255 on average, against 0.07 in the darkest eighth. That is the signature of rounding in the 16-bit float picture the Gaussians are blended into (a 16-bit float's step is proportional to its value, and dozens of layers are blended per pixel), handled differently by Mali and by Apple's chip. The Swift port, on Apple's chip like the reference, is within 1 of 255. I did not isolate it further (it would take a 32-bit float target on the phone to say which side is nearer the exact sum).

| frame, with the mark | whole picture | worst 32x32 block | largest difference | pixels off by more than 8 |
|---|---|---|---|---|
| lockup only, bird away (24.5 s) | 51.83 dB | 42.72 dB | 4 | 0 |
| fading in, bird not yet visible (0.25 s) | 51.75 dB | 42.72 dB | 9 | 1 |
| bird at rest on the lockup (10 s; four poses) | 49.35 to 49.59 dB | 32.54 dB | 82 | 111 |
| flying in (0.9 s) | 49.45 dB | 34.05 dB | 60 | 180 |
| taking off (22.7 s) | 46.78 dB | 28.12 dB | 109 | 217 |

The lockup matches as well as the avatar does. The low block numbers are the bird's outline: 100 to 200 pixels, all on its edge; position, size and angle agree (looked at enlarged, side by side). The Swift port has the same kind of difference (28 to 34 dB worst block).

**The optional tighter quads** (`tightQuads = true`): the four no-mark frames are **byte-identical** to the phone's own pictures with the web shader (so 51.82 to 52.24 dB against the web too).

## Checking the lip model against the web client

```sh
./gradlew test                       # on the desktop JVM (LipModelTest)
tools/lip.sh <adb serial>            # on the phone
```

Both feed `examples/sample.wav` (9 s) in pieces of 1,024 samples and compare with `src/local-motion.js` run in Node (`sdk/swift/Tools/lip-reference.mjs`; the unit test compares with a track that script wrote, `storklive/src/test/resources/lip-reference-sample-1024.json`).

Measured on 2026-12-02: 221 frames x 16 controls, values up to 2.66. **Largest absolute difference: 0** (the outputs are identical, bit for bit), on the desktop JVM and on the Pixel 6 Pro, for the network alone and with the silence gate. Pieces of 160, 777, 4,096 samples and the whole file at once give the same track as 1,024 (unit test). The target was 1e-3.

## Live on the phone

```sh
tools/live.py --serial <adb serial> [--idle 10] [--volume 0] [--tight] [--stream]
node tools/lip-sync-check.mjs parity-out/live/lip-log.json
```

The demo idles for 10 s, then says `examples/sample.wav` (bundled), and writes `stats.json` and `lip-log.json` to its external files folder; the script pulls them and takes screenshots during the sentence. `lip-log.json` is what was on screen, sampled every 10 ms: the number of the speech frame in the picture and its 16 mouth controls. `lip-sync-check.mjs` compares that with the JavaScript model's track.

Measured on 2026-12-02 on a Pixel 6 Pro (Tensor, Mali-G78, Android 17), release build, 1440x1440-pixel view on the 120 Hz display, volume 0. **The phone reported thermal status "severe" before and after every run** (skin temperature 44 to 45 °C): another app in the foreground between runs (Expo Go with a WebView) had been using 60 to 80 % of a processor for about an hour. These numbers are therefore from a throttled phone; a cool one has not been measured.

| | idle, 10 s | speaking, 9 s sentence | idle, `tightQuads` | speaking, `tightQuads` |
|---|---|---|---|---|
| pictures drawn / skipped | 178 / 71 | 187 / 57 | 243 / 7 | 244 / 1 |
| pictures a second | 17.8 | 19.2 | 24.3 | 25.1 |
| processor per picture (drawing thread), mean / 95th percentile | 6.9 / 11.5 ms | 5.0 / 8.4 ms | 8.4 / 14.8 ms | 7.1 / 11.1 ms |
| graphics chip per picture (timer query), mean / 95th | 52.2 / 57.2 ms | 50.1 / 53.9 ms | 25.3 / 27.6 ms | 24.5 / 27.1 ms |
| processor + graphics chip, mean / 95th | 59.1 / 65.7 ms | 55.1 / 60.6 ms | 33.8 / 40.7 ms | 31.7 / 37.1 ms |
| background sort per order; age of the order used | 13.5 ms; 1 frame | 11.7 ms; 1 frame | 14.0 ms; 1 frame | 17.4 ms; 1 frame |
| lip frames drawn / late | | 181 / 0 | | 237 / 0 |
| lip model, ms per second of speech | | 41 | | 51 |

- **Lip frames on screen** (`lip-sync-check.mjs`): every picture drawn with a speech frame carried exactly the JavaScript track's controls for that frame (difference 0 over 164 and 217 pictures); frames in order, 40.01 ms apart on average, at most 23 ms (web shader) or 12 ms (`tightQuads`) off an even pace; the first speech frame was on screen 304 to 340 ms after `speak()` (0.215 s of hold-back plus the phone's output latency). At 18 to 19 pictures a second about a quarter of the 236 speech frames are skipped; with `tightQuads` all 236 are shown.
- **Streamed** (`--stream`: 40 ms pieces in real time through `appendAudio`, then `stop()`; web shader): 167 lip frames drawn, 11 late. The 11 are the stretch after the last piece (see "What does not work yet"); frames 0 to 219 came in order at 40.03 ms a frame. The lip model cost 180 ms per second of speech this way (many small wake-ups on slow cores) against 41 to 63 ms when fed in one go.
- **Memory:** Java heap 27 to 53 MB in use (limit 256 MB), native heap 26 MB, graphics 255 MB steady over 40 s of idling (window buffers 122 MB, OpenGL 132 MB; `dumpsys meminfo`), total PSS about 315 MB (247 to 347 MB at the moments `stats.json` samples it).
- **Screenshots** (looked at): mouth closed at rest, open with teeth showing in several of the eight taken during the sentence, the mark in the bottom right corner of every one.
- **Offscreen, one frame at a time** (draw, then `glFinish`; sort on the same thread): 95 to 98 ms with the web shader, 58 ms with `tightQuads`, 9 to 14 ms with rasterisation switched off (so the time is in filling pixels, not in the vertex stage), 0.1 ms for mesh and blend weights. Setting up the renderer (textures, shaders) takes 0.16 to 0.53 s; the first launch, with the 13.7 MB download, about 8 s.
- The lip model alone (`tools/lip.sh`): 61 to 63 ms per second of speech on the phone; 14 to 21 ms on an Apple M5 JVM, not warmed up.

## The tighter quads

The web vertex shader draws each Gaussian as a square that reaches 3.33 standard deviations of its longer axis. The fragment shader then throws away every pixel whose alpha is under 1/255. With `tightQuads` the quad is instead the upright box around the pixels that can pass that test, which depends on the Gaussian's own opacity and on its extent along x and y separately:

```glsl
// web:    float mid = 0.5 * (A + Cc), lam = mid + sqrt(max(0.1, mid * mid - det)), radius = ceil(3.33 * sqrt(lam));  …  px = vCenter + aCorner * radius;
float k2 = min(3.33 * 3.33, 2.0 * log(255.0 * sig(op)) + 0.02);
if (k2 <= 0.0) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); return; }
vec2 ext = sqrt(k2 * vec2(A, Cc));  …  px = vCenter + aCorner * ext;
```

Nothing else changes. On the Pixel 6 Pro the pictures are byte-identical and the graphics chip's time halves (50 to 25 ms). The same two lines would work in `src/gpu.js`.

## How it differs from the web code

- A fourth pass scales the finished 512x512 picture to the view (bilinear), so pass 3 writes to an 8-bit texture instead of the canvas.
- The first frame is drawn with its own order (sorted on the drawing thread once); the web client's first frame is drawn before any order has arrived.
- The order buffer is replaced (`glBufferData`) rather than overwritten, so the driver need not wait for a frame in flight.
- The mark is drawn into a bitmap with `android.graphics.Canvas`, converted to not-premultiplied bytes (what WebGL gets from a 2D canvas) and uploaded; large images are shrunk in two steps (nearest half-size copy that is still large enough, then smoothly), as in the Swift port.
- Speaking: a sentence given whole is handed to the lip model all at once, not in real time, so its frames are never late; the frame clock is the AudioTrack's playback position rather than a time fixed when the first sound arrives.
- `tightQuads` (on by default since 0.2.0; `false` gives the web shader), above.

## Tests

```sh
./gradlew test
```

`AvatarPackTest`: each encoding against values worked out by hand from `src/pack.js`'s formulas, refusal of a newer format and of broken files, and a real library face (read from `$STORKLIVE_AVATARS`, or a `stork-live-avatars` folder next to this repository; skipped without it). `LipModelTest`: the JavaScript track, piece-size independence, the delay rule, the resampler. `IdleDriverTest`: the head while silent (natural, still, the old track) and while sound is heard, and no jump at the switches. `SessionTest`: counted sessions against a small server on the same machine: the exact fields sent, no `Origin`, the band's rules (at once without a key, when the server says so, never in a debug build), usage only with a session and only when the total grew, that failures are silent, and that `telemetryEnabled = false` makes no request at all. `HostAudioTest`: the ring buffer (order across the wrap, dropping the oldest), the copy out of direct and heap `ByteBuffer`s (16-bit little-endian whatever the buffer's byte order, 32-bit float, stereo downmix, position untouched), 48 kHz stereo to 16 kHz (a tone comes through at over 30 dB SNR), the lips appearing about `lipLatencyMs` after the pushed sound and resting in silence, `flush`, and no allocation per push. `VoiceTest` (fake AudioTrack and audio focus): host mode creates no AudioTrack and asks for no focus; managed speech plays at the source rate with the samples untouched; ducking and focus loss. `AvatarStoreTest` (a local server): download once, a wrong hash refused and deleted, a cut-off download refused and not kept, conditional revalidation and updates under a moving address, offline use, typed errors. `IdleDriverTest` also covers the listening gestures' rate, the look aside while thinking, and "Remove animations".
