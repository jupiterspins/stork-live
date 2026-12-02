# Stork Live with LiveKit Agents

A LiveKit voice agent with a face. The agent is an ordinary LiveKit Agents worker. The page joins the room and hands the agent's audio track to the avatar. There is no avatar plugin and no extra participant.

## Files

| File | Purpose |
|---|---|
| `agent.py` | The voice agent (OpenAI Realtime through `livekit-agents`). |
| `server.py` | Serves the page and mints a room token at `/token`. |
| `index.html` | Draws the avatar and connects to the room. |

## Environment variables

Copy `.env.example` to `.env` and fill in:

- `LIVEKIT_URL`
- `LIVEKIT_API_KEY`
- `LIVEKIT_API_SECRET`
- `OPENAI_API_KEY`

For a local server started with `livekit-server --dev`, the URL is `ws://localhost:7880` and the key and secret are the public dev pair `devkey` and `secret`. For LiveKit Cloud, use the values of your project.

## Run

You need Python 3.10 or newer and a LiveKit server.

```sh
cp .env.example .env          # then fill it in
python -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt

livekit-server --dev          # terminal 1, only if you run LiveKit locally
python agent.py dev           # terminal 2
python server.py              # terminal 3
```

Open http://localhost:8000 and press "Start talking". Allow the microphone. The agent greets you and the avatar's lips follow its voice.

## The part that matters

```js
room.on(RoomEvent.TrackSubscribed, (track) => {
  if (track.kind === 'audio') live.speak(track.mediaStreamTrack)   // do not call track.attach()
})
```

The avatar plays the agent's voice itself, about a third of a second late, so lips and sound line up. If you also attach the track to an `<audio>` element, the voice is heard twice.

## Notes

- `server.py` gives a token to anyone who can reach it. Add your own sign-in before you put it on the internet.
- Each page load gets a new room, so the worker is dispatched to it. If you give your agent an `agent_name`, dispatch it yourself.
- `python agent.py dev` prints a notice that `lk agent dev` is the newer way to start a worker. Both start the same agent.
- In React, use `useVoiceAssistant` and `StorkLiveAvatar`. See [docs/voice-agents.md](../../docs/voice-agents.md).
- Tested with `livekit-agents` 1.9, `livekit-server` 1.13 and `livekit-client` 2 in Chrome.
