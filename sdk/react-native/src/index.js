// Stork Live for React Native and Expo: a talking avatar with no API key and no per-minute charge.
//
//   import { StorkLiveAvatar } from 'stork-live-react-native'
//   const face = useRef(null)
//   <StorkLiveAvatar ref={face} avatar="a" style={{ width: 300, height: 300 }} />
//   face.current.speak({ url })                 // an audio file, for example a text-to-speech reply
//   face.current.pushAudio(base64Pcm16, 24000)  // or a live voice agent's audio, chunk by chunk
//
// The avatar is drawn by the Stork Live web client inside a web view, so this needs react-native-webview.
import { createElement, forwardRef, useCallback, useImperativeHandle, useMemo, useRef } from 'react'
import { View } from 'react-native'
import { WebView } from 'react-native-webview'
import { bridgeHtml } from './bridge.js'

export { bridgeHtml }

export const StorkLiveAvatar = forwardRef(function StorkLiveAvatar(
  { avatar = 'a', style, background = '#000', clientUrl, onReady, onSpeaking, onError, webViewProps },
  ref,
) {
  const web = useRef(null), first = useRef(avatar)
  // the page is built once; a later change of `avatar` is sent as a message, so the page does not reload
  const source = useMemo(() => ({ html: bridgeHtml({ avatar: first.current, clientUrl, background }), baseUrl: 'https://cdn.jsdelivr.net/' }), [clientUrl, background])
  const post = useCallback((m) => { if (web.current) web.current.postMessage(JSON.stringify(m)) }, [])
  const shown = useRef(avatar)
  if (shown.current !== avatar) { shown.current = avatar; post({ type: 'avatar', avatar }) }

  useImperativeHandle(ref, () => ({
    /** Play an audio file by address and lip-sync to it. */
    speak: ({ url }) => post({ type: 'speakUrl', url }),
    /** Feed live audio: 16-bit mono PCM, base64, at `sampleRate` (default 24000). */
    pushAudio: (base64Pcm16, sampleRate = 24000) => post({ type: 'pcm', data: base64Pcm16, rate: sampleRate }),
    /** Stop speaking and drop queued audio. */
    stop: () => post({ type: 'stop' }),
  }), [post])

  const onMessage = useCallback((e) => {
    let m; try { m = JSON.parse(e.nativeEvent.data) } catch (x) { return }
    if (m.type === 'ready' && onReady) onReady(m)
    else if (m.type === 'speaking' && onSpeaking) onSpeaking(m.value)
    else if (m.type === 'error') { if (onError) onError(new Error(m.message)); else console.warn('[stork-live]', m.message) }
  }, [onReady, onSpeaking, onError])

  // the box takes the caller's size; the web view fills it (a web view given a size directly ignores it on Android)
  return createElement(View, { style: [{ backgroundColor: background, overflow: 'hidden' }, style] },
    createElement(WebView, {
      ref: web,
      source,
      originWhitelist: ['*'],
      onMessage,
      javaScriptEnabled: true,
      domStorageEnabled: true,
      allowsInlineMediaPlayback: true,
      mediaPlaybackRequiresUserAction: false,
      scrollEnabled: false,
      bounces: false,
      overScrollMode: 'never',
      androidLayerType: 'hardware',
      style: { flex: 1, backgroundColor: 'transparent' },
      ...webViewProps,
    }))
})

export default StorkLiveAvatar
