# stork-live-react-native

[Stork Live](https://www.stork.ai/live) for React Native and Expo: a talking avatar for voice agents with no API key and no per-minute charge.

```sh
npx expo install react-native-webview
npm install stork-live-react-native
```

```jsx
import { useRef } from 'react'
import { StorkLiveAvatar } from 'stork-live-react-native'

export default function Screen() {
  const face = useRef(null)
  return (
    <StorkLiveAvatar
      ref={face}
      avatar="a"                                  // 'a' to 'd' are free library faces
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
| `style` | Size and position of the avatar's box. The picture is square and is fitted inside it. |
| `background` | Colour behind the avatar while it loads. Default black. |
| `onReady`, `onSpeaking`, `onError` | Called when a face is on screen, when speech starts or stops, and on a failure. |
| `webViewProps` | Extra props for the underlying web view. |

## How it works, and what that means

This package is a thin wrapper. The avatar is drawn by the Stork Live web client inside a web view, loaded from a CDN on first use (about 8 MB for the face and 3.3 MB for the lip model, then cached by the web view).

- It needs a network connection the first time.
- It needs WebGL 2 in the system web view, which phones from the last several years have.
- It is not a native renderer. A native SDK for iOS and Android is planned.

## Tested

Run on 2 December 2026 in Expo Go (Expo SDK 58, React Native 0.88, react-native-webview 14) on a Pixel 6 Pro: the face loaded in about 1.6 seconds and spoke an audio file with the lips in step. The live-audio path (`pushAudio`) has been run in a desktop browser only. It has not been run on iOS yet.

## Licence

Apache-2.0 for this code. The free library faces carry a "Powered by stork.ai" mark and may only be shown with it; see the [terms](https://www.stork.ai/live/terms).
