// Stork Live for React Native and Expo: a talking avatar with no API key and no per-minute charge.
//
//   import { StorkLiveAvatar } from 'stork-live-react-native'
//   const face = useRef(null)
//   <StorkLiveAvatar ref={face} avatar="a" style={{ width: 300, height: 300 }} />
//   face.current.speak({ url })                 // an audio file, for example a text-to-speech reply
//   face.current.pushAudio(base64Pcm16, 24000)  // or a live voice agent's audio, piece by piece
//
// In a native build the avatar is drawn by the native iOS and Android SDKs. Where the native view is not in the
// app (Expo Go), it is drawn by the web client inside react-native-webview. `renderer="webview"` forces the latter.
import { createElement, forwardRef } from 'react'
import { bridgeHtml } from './bridge.js'
import { StorkLiveNativeAvatar, hasNativeView } from './native.js'
import { StorkLiveWebAvatar } from './webview.js'

export { bridgeHtml, hasNativeView, StorkLiveNativeAvatar, StorkLiveWebAvatar }

export const StorkLiveAvatar = forwardRef(function StorkLiveAvatar({ renderer, ...props }, ref) {
  const native = renderer === 'native' || (renderer !== 'webview' && hasNativeView())
  return createElement(native ? StorkLiveNativeAvatar : StorkLiveWebAvatar, { ...props, ref })
})

export default StorkLiveAvatar
