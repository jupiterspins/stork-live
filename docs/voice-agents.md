# Giving a voice agent a face

Stork Live needs nothing on the agent's side: no plugin, no key on the agent, no extra participant in the room. (The page that shows the face passes a free site key; see the README.) The agent speaks as it already does. In the page, hand the agent's audio track to the avatar. The avatar plays the voice itself, about a third of a second late, so lips and sound line up. Do not also play that track through an `<audio>` element, or it is heard twice.

Each snippet below was run against a real agent on 2 December 2026, in Chrome, with `stork-live` 0.1.0 loaded from the CDN. In every run the lips followed the agent's voice and no frame arrived late.

| Stack | What it was run against |
|---|---|
| LiveKit, plain JavaScript | `livekit-server` 1.13 and a `livekit-agents` 1.9 worker using OpenAI Realtime |
| LiveKit, React | the same agent, with `useVoiceAssistant` from `@livekit/components-react` 2 |
| Pipecat | a Pipecat 1.17 bot speaking through its WebRTC transport |
| OpenAI Realtime | a `gpt-realtime` session over WebRTC |
| Gemini Live | a `gemini-4-live` session over WebSocket, with `stork-live` 0.1.4 |
| Vapi | a default Vapi assistant on a web call, with `@vapi-ai/web` 3.1.1 and `stork-live` 0.2, on 5 December 2026 |

Runnable starters, with the agent code and run steps: [examples/livekit](../examples/livekit), [examples/pipecat](../examples/pipecat), [examples/openai-realtime](../examples/openai-realtime), [examples/vapi](../examples/vapi).

## LiveKit Agents

```jsx
import { useVoiceAssistant } from '@livekit/components-react'
import { StorkLiveAvatar } from 'stork-live/react'

function AgentFace() {
  const { audioTrack } = useVoiceAssistant()                 // the agent's voice
  const track = audioTrack?.publication?.track?.mediaStreamTrack ?? null
  return <StorkLiveAvatar avatar="a" audio={track} style={{ width: 360 }} />
}
```

Leave `<RoomAudioRenderer />` out (or mute the agent in it): the avatar plays the agent's voice. The agent code does not change, and there is no avatar worker to start.

Without React:

```js
room.on(RoomEvent.TrackSubscribed, (track) => {
  if (track.kind === 'audio') live.speak(track.mediaStreamTrack)   // do not call track.attach()
})
```

### With the LiveKit plugin

If you would rather choose the face in the agent's code, use the plugin in [integrations/livekit](../integrations/livekit). It starts no worker and needs no key. It sets one attribute on the agent, and the page draws the face it names:

```python
from livekit.plugins import stork

avatar = stork.AvatarSession(avatar="a")
await avatar.start(session, room=ctx.room)
```

```js
import { attachToRoom } from 'stork-live/livekit'
const face = await attachToRoom(room, canvas, { audioContext })
```

## Pipecat

```js
const pcClient = new PipecatClient({
  transport: new SmallWebRTCTransport(),      // or DailyTransport
  callbacks: {
    onTrackStarted: (track, participant) => {
      if (track.kind === 'audio' && !participant?.local) live.speak(track)
    },
  },
})
```

With the WebRTC transport the bot's track arrives with no participant, so test for "not local" as above.

To choose the face in the bot's code, use [pipecat-stork](../integrations/pipecat): `StorkLiveAvatar(avatar="a")` in the pipeline and `attachToPipecat(client, canvas, { audioContext })` from `stork-live/pipecat` in the page.

## OpenAI Realtime (WebRTC)

```js
const pc = new RTCPeerConnection()
pc.ontrack = (e) => live.speak(e.streams[0])     // instead of audioEl.srcObject = e.streams[0]
```

## Gemini Live (WebSocket)

Gemini Live sends the reply as chunks of 24 kHz PCM, not as a WebRTC track. Play the chunks into a stream and give the avatar the stream:

```js
const ctx = live.ctx = new AudioContext()   // in a click handler
const out = ctx.createMediaStreamDestination()
live.speak(out.stream)

let playAt = 0
function play(pcm16) {                                // one decoded chunk, an Int16Array
  const buf = ctx.createBuffer(1, pcm16.length, 24000)
  buf.getChannelData(0).set(Float32Array.from(pcm16, (v) => v / 32768))
  const src = ctx.createBufferSource(); src.buffer = buf; src.connect(out)
  playAt = Math.max(playAt, ctx.currentTime + 0.05); src.start(playAt); playAt += buf.duration
}
```

Connect `src` to `out` only, not to `ctx.destination`: the avatar plays the sound. The demo on [stork.ai/live](https://www.stork.ai/live) works this way, run on 2 December 2026 with `gemini-4-live` in Chrome.

## Vapi

```js
import Vapi from '@vapi-ai/web'

const vapi = new Vapi(VAPI_PUBLIC_KEY)
vapi.on('audio', (player) => {
  player.muted = true              // Vapi's own <audio> element: silence it
  live.speak(player.srcObject)     // the avatar plays the assistant's voice, in step with the lips
})
await vapi.start(ASSISTANT_ID)
```

Vapi's web SDK plays the assistant through an `<audio>` element of its own and hands it over in the `audio` event. Mute that element, or the voice is heard twice. Nothing changes in the assistant. Starter: [examples/vapi](../examples/vapi).

## Anything else

- A WebRTC track or stream: `live.speak(trackOrStream)`
- A reply fetched as a file: decode it and `live.speak(audioBuffer)`
- An `<audio>` element you already have: `live.speak(audioElement)`
- To cut her off when the user interrupts: `live.stop()`
