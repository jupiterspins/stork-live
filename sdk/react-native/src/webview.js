// The web view form of the avatar: the Stork Live web client inside react-native-webview. Works in Expo Go.
import { createElement, forwardRef, useCallback, useImperativeHandle, useMemo, useRef } from 'react'
import { View } from 'react-native'

// react-native-webview is optional: an app that only uses the native view does not need it
let WebView = null
try { WebView = require('react-native-webview').WebView } catch (e) {}
import { bridgeHtml } from './bridge.js'

export const StorkLiveWebAvatar = forwardRef(function StorkLiveWebAvatar(
  { avatar = 'a', siteKey, style, background = '#000', clientUrl, onReady, onSpeaking, onError, webViewProps },
  ref,
) {
  if (!WebView) throw new Error('stork-live-react-native: install react-native-webview to draw the avatar in a web view (Expo Go), or make a native build to use the native view')
  const web = useRef(null), first = useRef(avatar)
  // the page is built once; a later change of `avatar` is sent as a message, so the page does not reload
  const source = useMemo(() => ({ html: bridgeHtml({ avatar: first.current, siteKey, debug: typeof __DEV__ !== 'undefined' && !!__DEV__, clientUrl, background }), baseUrl: 'https://cdn.jsdelivr.net/' }), [clientUrl, background, siteKey])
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
