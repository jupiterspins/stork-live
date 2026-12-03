// Stork Live in a LiveKit room. Pairs with the livekit-plugins-stork agent plugin, and works without it.
//
//   import { attachToRoom } from 'stork-live/livekit'
//   const face = await attachToRoom(room, canvas)        // before or after room.connect()
//
// It draws the avatar the agent asked for (the `stork.avatar` attribute the plugin sets on the agent participant;
// 'a' when it names none). Pass `options.avatar` to show a face at once, before the agent joins.
// It moves its lips with the agent's voice. The avatar plays that voice
// itself, in step with the lips, so do not attach the agent's audio track to an <audio> element as well.
// Browsers only start sound after a click: open an AudioContext in your click handler and pass it as `options.audioContext`.
// It follows agent participants only; pass `options.identity` to follow some other participant.
// This file does not import livekit-client: it only uses the room you hand it.
import { StorkLive } from './stork-live.js'

export const ATTRIBUTE_AVATAR = 'stork.avatar'

export async function attachToRoom(room, canvas, options = {}) {
  const { avatar: fallback = 'a', onAvatar, onError, audioContext, identity, ...mountOptions } = options, eager = options.avatar != null
  const report = (e) => { if (onError) onError(e); else console.error('[stork-live]', e) }
  let graceUntil = 0, failed = null, live = null, shown = null, speaker = null, track = null, queue = Promise.resolve(), detached = false

  const remotes = () => [...room.remoteParticipants.values()]
  const audioOf = (p) => { for (const pub of p.trackPublications.values()) if (pub.kind === 'audio' && pub.track) return pub.track; return null }
  // The participant to follow is an agent: the one that names an avatar, else the first. Any participant may be allowed to set
  // its own attributes, so one that is not an agent is never followed, and its `stork.avatar` is ignored, unless you name it in `options.identity`.
  const pick = () => {
    if (identity) return room.remoteParticipants.get(identity) || null
    const agents = remotes().filter((p) => p.isAgent)
    return agents.find((p) => p.attributes && p.attributes[ATTRIBUTE_AVATAR]) || agents[0] || null
  }

  const sync = () => (queue = queue.then(async () => {
    if (detached) return
    const p = pick(), asked = p && p.attributes && p.attributes[ATTRIBUTE_AVATAR]
    if (!live && !asked && !eager) {
      // no face named yet: wait for the agent, and give it a moment to announce one, rather than download a face only to swap it
      if (!p) return
      if (!graceUntil) { graceUntil = Date.now() + 800; setTimeout(sync, 820); return }
      if (Date.now() < graceUntil) return
    }
    const want = asked && asked !== failed ? asked : fallback
    if (want !== shown) {
      if (live) {   // a canvas keeps its drawing context, so a new face needs a new canvas in its place
        live.destroy(); live = null; track = null
        const fresh = canvas.cloneNode(false); canvas.replaceWith(fresh); canvas = fresh
      }
      try { live = await StorkLive.mount(canvas, { client: 'livekit', ...mountOptions, avatar: want }) } catch (e) {
        // a face that cannot be loaded (a misspelt name, a file that is gone): say so and draw the default face instead of nothing
        if (want === fallback) throw e
        failed = want; report(new Error(`Stork Live could not load the avatar "${want}": ${e.message || e}`))
        const fresh = canvas.cloneNode(false); canvas.replaceWith(fresh); canvas = fresh
        live = await StorkLive.mount(canvas, { client: 'livekit', ...mountOptions, avatar: fallback })
      }
      shown = want === failed ? fallback : want
      if (audioContext) live.ctx = audioContext   // one you opened in a click handler, so sound is allowed to start
      if (detached) { live.destroy(); live = null; return }
      if (onAvatar) onAvatar(shown, live)
    }
    const t = p ? audioOf(p) : null
    if (t !== track || p !== speaker) {
      speaker = p; track = t
      if (t) live.speak(t.mediaStreamTrack); else live.stop()
    }
  }).catch(report))

  const events = ['participantConnected', 'participantDisconnected', 'participantAttributesChanged', 'trackSubscribed', 'trackUnsubscribed', 'connected']
  const gone = () => { if (live) live.stop(); track = null; speaker = null }
  events.forEach((e) => room.on(e, sync)); room.on('disconnected', gone)
  await sync()

  return {
    get live() { return live },
    get canvas() { return canvas },
    get avatar() { return shown },
    detach() { detached = true; events.forEach((e) => room.off(e, sync)); room.off('disconnected', gone); if (live) live.destroy(); live = null },
  }
}
