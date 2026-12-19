// Stork Live for React.
//
//   import { StorkLiveAvatar } from 'stork-live/react'
//   <StorkLiveAvatar avatar="a" siteKey="pk_stork_…" audio={agentAudioTrack} style={{ width: 360 }} />
//
// `siteKey` is your free site key (https://www.stork.ai/dashboard/live); on your own machine none is needed.
//
// `audio` is whatever the voice arrives as: a MediaStreamTrack or MediaStream (WebRTC, LiveKit, a microphone),
// an <audio> element, or an AudioBuffer. While it is null the avatar idles: she blinks and breathes, and `idle` ('natural', 'still' or 'track') sets how her head moves.
import { createElement, useEffect, useRef } from 'react'
import { StorkLive } from './stork-live.js'

export function StorkLiveAvatar({ avatar = 'a', siteKey, audio = null, motion, delay, idle, smooth, fps, onReady, onError, style, className }) {
  const canvas = useRef(null), live = useRef(null), wanted = useRef(audio)
  wanted.current = audio
  useEffect(() => {
    let gone = false, mine = null
    StorkLive.mount(canvas.current, { avatar, siteKey, motion, delay, idle, smooth, fps, client: 'react' }).then((l) => {
      if (gone) return l.destroy()
      mine = live.current = l; if (onReady) onReady(l); if (wanted.current) l.speak(wanted.current)
    }).catch((e) => { if (onError) onError(e); else console.error('stork-live:', e) })
    return () => { gone = true; if (mine) mine.destroy(); if (live.current === mine) live.current = null }
  }, [avatar])
  useEffect(() => { if (live.current) live.current.setIdle(idle) }, [idle])
  useEffect(() => { const l = live.current; if (!l) return; if (audio) l.speak(audio); else l.stop() }, [audio])
  return createElement('canvas', { ref: canvas, width: 512, height: 512, className, style: { aspectRatio: '1 / 1', ...style } })
}
