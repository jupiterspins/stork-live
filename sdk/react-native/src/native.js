// The native form of the avatar: StorkLiveView from the iOS (Metal) and Android (OpenGL ES 3) SDKs.
// Needs a native build (a development build with Expo, or a bare React Native app); it is not in Expo Go.
//
// Contract with the native side (ios/ and android/ in this package):
//   view            'StorkLiveNativeView'
//   props           avatar: string, siteKey?: string
//   events          onStorkReady    { avatar: string, loadMs: number }
//                   onStorkSpeaking { speaking: boolean, lipFramesDrawn?: number, lipFramesLate?: number }
//                   onStorkError    { message: string }
//   view commands   speakUrl(url: string)                       an audio file by address
//                   pushAudio(base64Pcm16: string, rate: number) a piece of 16-bit little-endian mono PCM
//                   stop()
import { createElement, forwardRef, useCallback, useImperativeHandle, useRef } from 'react'
import { UIManager, View, findNodeHandle, requireNativeComponent } from 'react-native'

export const NATIVE_VIEW = 'StorkLiveNativeView'

/** True when this app was built with the native view. */
export function hasNativeView() {
  try { return UIManager.hasViewManagerConfig ? !!UIManager.hasViewManagerConfig(NATIVE_VIEW) : !!UIManager.getViewManagerConfig(NATIVE_VIEW) } catch (e) { return false }
}

let Native = null
const nativeView = () => Native || (Native = requireNativeComponent(NATIVE_VIEW))

export const StorkLiveNativeAvatar = forwardRef(function StorkLiveNativeAvatar(
  { avatar = 'a', siteKey, style, background = '#000', onReady, onSpeaking, onError },
  ref,
) {
  const view = useRef(null)
  const send = useCallback((name, args) => {
    const tag = findNodeHandle(view.current)
    if (tag != null) UIManager.dispatchViewManagerCommand(tag, name, args)
  }, [])

  useImperativeHandle(ref, () => ({
    speak: ({ url }) => send('speakUrl', [url]),
    pushAudio: (base64Pcm16, sampleRate = 24000) => send('pushAudio', [base64Pcm16, sampleRate]),
    stop: () => send('stop', []),
  }), [send])

  // the box takes the caller's size and colour; the square picture is fitted inside it
  return createElement(View, { style: [{ backgroundColor: background, overflow: 'hidden' }, style] },
    createElement(nativeView(), {
      ref: view,
      avatar,
      siteKey: siteKey || undefined,
      style: { flex: 1 },
      onStorkReady: (e) => onReady && onReady({ avatar: e.nativeEvent.avatar, loadMs: e.nativeEvent.loadMs }),
      onStorkSpeaking: (e) => onSpeaking && onSpeaking(!!e.nativeEvent.speaking, { lipFramesDrawn: e.nativeEvent.lipFramesDrawn, lipFramesLate: e.nativeEvent.lipFramesLate }),
      onStorkError: (e) => { const err = new Error(e.nativeEvent.message); if (onError) onError(err); else console.warn('[stork-live]', err.message) },
    }))
})
