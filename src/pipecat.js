// Stork Live with a Pipecat bot. Pairs with the pipecat-stork package, and works without it.
//
//   import { attachToPipecat } from 'stork-live/pipecat'
//   const face = attachToPipecat(client, canvas, { audioContext })      // before client.connect()
//
// It draws the avatar the bot names (the `stork-avatar` server message that StorkLiveAvatar sends; 'a' when it names none)
// and moves its lips with the bot's voice. Pass `options.avatar` to show a face at once, before the bot connects.
// The avatar plays the bot's voice itself, in step with the lips, so do not attach the bot's audio track to an <audio> element.
// Browsers only start sound after a click: open an AudioContext in your click handler and pass it as `options.audioContext`.
// This file does not import the Pipecat client: it only uses the client you hand it.
import { StorkLive } from './stork-live.js'

export const MESSAGE_TYPE = 'stork-avatar'

export function attachToPipecat(client, canvas, options = {}) {
  const { avatar: fallback = 'a', onAvatar, onError, audioContext, ...mountOptions } = options, eager = options.avatar != null
  const report = (e) => { if (onError) onError(e); else console.error('[stork-live]', e) }
  let graceUntil = 0, failed = null, live = null, shown = null, asked = null, track = null, spoken = null, queue = Promise.resolve(), detached = false

  const sync = () => (queue = queue.then(async () => {
    if (detached) return
    if (!live && !asked && !eager) {
      // no face named yet: wait for the bot's voice, and give the bot a moment to name one, rather than download a face only to swap it
      if (!track) return
      if (!graceUntil) { graceUntil = Date.now() + 800; setTimeout(sync, 820); return }
      if (Date.now() < graceUntil) return
    }
    const want = asked && asked !== failed ? asked : fallback
    if (want !== shown) {
      if (live) {   // a canvas keeps its drawing context, so a new face needs a new canvas in its place
        live.destroy(); live = null; spoken = null
        const fresh = canvas.cloneNode(false); canvas.replaceWith(fresh); canvas = fresh
      }
      try { live = await StorkLive.mount(canvas, { client: 'pipecat', ...mountOptions, avatar: want }) } catch (e) {
        // a face that cannot be loaded (a misspelt name, a file that is gone): say so and draw the default face instead of nothing
        if (want === fallback) throw e
        failed = want; report(new Error(`Stork Live could not load the avatar "${want}": ${e.message || e}`))
        const fresh = canvas.cloneNode(false); canvas.replaceWith(fresh); canvas = fresh
        live = await StorkLive.mount(canvas, { client: 'pipecat', ...mountOptions, avatar: fallback })
      }
      shown = want === failed ? fallback : want
      if (audioContext) live.ctx = audioContext   // one you opened in a click handler, so sound is allowed to start
      if (detached) { live.destroy(); live = null; return }
      if (onAvatar) onAvatar(shown, live)
    }
    if (track !== spoken) { spoken = track; if (track) live.speak(track); else live.stop() }
  }).catch(report))

  const onMessage = (data) => { if (data && data.type === MESSAGE_TYPE && typeof data.avatar === 'string' && data.avatar !== asked) { asked = data.avatar; sync() } }
  // with the WebRTC transport the bot's track arrives with no participant, so the test is "not local"
  const onTrack = (t, participant) => { if (t.kind === 'audio' && !(participant && participant.local)) { track = t; sync() } }
  const onTrackStopped = (t) => { if (t === track) { track = null; sync() } }
  const onGone = () => { track = null; spoken = null; if (live) live.stop() }
  const events = [['serverMessage', onMessage], ['trackStarted', onTrack], ['trackStopped', onTrackStopped], ['disconnected', onGone]]
  events.forEach(([e, f]) => client.on(e, f))
  if (eager) sync()

  return {
    get live() { return live },
    get canvas() { return canvas },
    get avatar() { return shown },
    detach() { detached = true; events.forEach(([e, f]) => client.off(e, f)); if (live) live.destroy(); live = null },
  }
}
