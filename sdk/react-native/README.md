# stork-live-react-native

[Stork Live](https://www.stork.ai/live) for React Native and Expo: a talking avatar for voice agents, free for unlimited sessions, with no per-minute charge.

```sh
npm install stork-live-react-native
```

In a native build (a bare React Native app, or an Expo development build) the avatar is drawn by the native iOS and Android SDKs. In Expo Go, where native code cannot be added, it is drawn by the web client in a web view; for that, also run `npx expo install react-native-webview`. The component and its calls are the same either way.

Native build requirements:

- **iOS:** React Native 0.75 or newer, and `platform :ios, '16.0'` in your Podfile (React Native's default is lower). Then `pod install`. The Swift package is fetched by CocoaPods; a warning about static linking is expected.
- **Android:** `minSdkVersion` 26 (React Native's template has 24), and a device with OpenGL ES 3.0. The library comes from Maven Central.

```jsx
import { useRef } from 'react'
import { StorkLiveAvatar } from 'stork-live-react-native'

export default function Screen() {
  const face = useRef(null)
  return (
    <StorkLiveAvatar
      ref={face}
      avatar="a"                                  // 'a' to 'h' are free library faces
      siteKey="pk_stork_…"                        // free; a development build needs none
      style={{ width: 340, height: 340 }}
      onReady={() => face.current.speak({ url: 'https://example.com/reply.mp3' })}
    />
  )
}
```

## Giving it a voice

| Call | Use it for |
|---|---|
| `face.current.speak({ url })` | An audio file, such as a text-to-speech reply. The page must be allowed to fetch it (CORS). |
| `face.current.pushAudio(base64Pcm16, sampleRate)` | A live voice agent. Forward each chunk of 16-bit mono PCM as it arrives; the default rate is 24000. |
| `face.current.stop()` | Stop speaking and drop queued audio, for example when the user interrupts. |

The avatar plays the sound itself, in step with the lips. Do not also play the same audio in the app, or it is heard twice.

## Props

| Prop | Meaning |
|---|---|
| `avatar` | A library face, or the https address of your own avatar file without its extension. Changing it swaps the face. |
| `siteKey` | Your free site key, issued for your app's identifier (the iOS bundle id and the Android application id). See below. |
| `style` | Size and position of the avatar's box. The picture is square and is fitted inside it. |
| `background` | Colour behind the avatar while it loads. Default black. |
| `onReady`, `onSpeaking`, `onError` | Called when a face is on screen, when speech starts or stops, and on a failure. |
| `webViewProps` | Extra props for the underlying web view. |

## The site key, and what is counted

Stork Live is free for any number of sessions, and each session is counted. Sign in at [stork.ai/dashboard/live](https://www.stork.ai/dashboard/live), add your app's identifiers (the iOS bundle id and the Android application id, separated by a space), and pass the key as `siteKey`. The dashboard then shows your sessions and spoken minutes.

- **A development build** needs no key and shows nothing.
- **A release build without a key** still works and shows a small band across the top of the avatar asking for one.
- **What is sent:** when an avatar loads, the key, which face, the SDK's version and your app's identifier; while it speaks, for how long. Nothing about the person using your app: no device or advertising identifier, no audio.
- The avatar never waits for these calls and works the same if they fail.
- In the web view form the page cannot prove which app it is in, so a valid key is accepted as it is.

## How it works, and what that means

- **Native build:** `StorkLiveView` from the [iOS (Metal)](../swift) and [Android (OpenGL ES 3)](../android) SDKs, wrapped as a React Native view. It works in the new architecture and the old one. `hasNativeView()` tells you which form you have; `renderer="webview"` or `renderer="native"` forces one.
- **Expo Go, or `renderer="webview"`:** the Stork Live web client inside `react-native-webview`, loaded from a CDN. It needs WebGL 2 in the system web view.
- Either way the face (about 8 MB) is downloaded on first use and then cached, so the first load needs a network connection.
- With the native view, `onSpeaking(false, stats)` also gives `lipFramesDrawn` and `lipFramesLate` for the reply that just ended. A live stream is taken to have ended after about a second without new audio.
- A call made before `onReady` is not queued: on Android it reports an error.

## Tested

26 December 2026, version 0.3.2 (Android SDK 0.3.2 from Maven Central; the iOS half is unchanged from 0.3.1 and was not run again), native view, release build of a new React Native 0.88.1 app on a Pixel 6 Pro: `speak({ url })` of a 4 s and a 22 s file gave speaking true, then false with 112 and 561 lip frames, 0 late. For the 22 s file `onSpeaking(true)` came 0.19 s after the call, 0.46 s with 0.3.1 (one run each).

19 December 2026, version 0.3.1 (iOS SDK 0.3.0, Android SDK 0.3.1), native view, release builds of a new React Native 0.88.1 app: on the iPhone 17 Pro simulator and the Pixel 7 emulator the face loaded and `speak({ url })` of a 4 s file gave speaking true, then false with 114 lip frames, 0 late, on both. Not run on a phone.

3 December 2026, native view, by events and lip-frame counts (nobody listened by ear):

| | iPhone 15 Pro Max | Pixel 6 Pro |
|---|---|---|
| React Native | 0.88.1 new architecture; 0.81.6 old architecture | 0.88.1 new architecture |
| `speak({ url })`, 9 s file | 236 lip frames, 0 late | 237 lip frames, 0 late (wav and mp3) |
| `pushAudio`, 32 s live stream | 827 lip frames, 0 late | 796 lip frames, 6 late |
| `stop()` | event within 20 ms | event within 0.1 s |

Not tested: Expo development builds, release builds with code shrinking on Android, React Native 0.75 to 0.87 other than 0.81, the old architecture on Android, other phones.

2 December 2026, web view form, in Expo Go (Expo SDK 58, React Native 0.88, react-native-webview 14) on a Pixel 6 Pro: the face loaded in about 1.6 seconds and spoke an audio file with the lips in step.

## Licence

Apache-2.0 for this code. The free library faces carry a "Powered by stork.ai" mark and may only be shown with it; see the [terms](https://www.stork.ai/live/terms).
