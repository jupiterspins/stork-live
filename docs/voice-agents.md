# Giving a voice agent a face

Stork Live needs nothing on the agent's side: no plugin, no API key, no extra participant in the room. The agent speaks as it already does. In the page, hand the agent's audio track to the avatar. The avatar plays the voice itself, about a third of a second late, so lips and sound line up. Do not also play that track through an `<audio>` element, or it is heard twice.

The audio-track path is covered by an automated test (a `MediaStreamTrack` in Chrome: every frame drawn on time). The framework snippets below follow each framework's documented client API; they have not yet been run against a live agent.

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

## Pipecat

```js
const pcClient = new PipecatClient({
  transport: new DailyTransport(),
  callbacks: {
    onTrackStarted: (track, participant) => {
      if (track.kind === 'audio' && participant && !participant.local) live.speak(track)
    },
  },
})
```

## OpenAI Realtime (WebRTC)

```js
const pc = new RTCPeerConnection()
pc.ontrack = (e) => live.speak(e.streams[0])     // instead of audioEl.srcObject = e.streams[0]
```

## Anything else

- A WebRTC track or stream: `live.speak(trackOrStream)`
- A reply fetched as a file: decode it and `live.speak(audioBuffer)`
- An `<audio>` element you already have: `live.speak(audioElement)`
- To cut her off when the user interrupts: `live.stop()`
