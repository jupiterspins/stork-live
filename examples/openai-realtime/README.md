# Stork Live with OpenAI Realtime

A speech-to-speech model with a face. The browser talks to OpenAI Realtime over WebRTC. The model's audio stream goes to the avatar. A small server trades your API key for a short-lived key, so the real key never reaches the page.

## Files

| File | Purpose |
|---|---|
| `server.mjs` | Serves the page and mints the short-lived key at `/session`. No dependencies. |
| `index.html` | Draws the avatar and opens the WebRTC call. |

## Environment variables

Copy `.env.example` to `.env` and fill in:

- `OPENAI_API_KEY`

Optional: `PORT` (default 8000) and `REALTIME_MODEL` (default `gpt-realtime`).

## Run

You need Node 20.6 or newer. There is nothing to install.

```sh
cp .env.example .env          # then fill it in
node --env-file=.env server.mjs
```

Open http://localhost:8000 and press "Start talking". Allow the microphone. The model greets you and the avatar's lips follow its voice. Then talk to her.

## The part that matters

```js
const pc = new RTCPeerConnection()
pc.ontrack = (e) => live.speak(e.streams[0])     // instead of audioEl.srcObject = e.streams[0]
```

The avatar plays the model's voice itself, about a third of a second late, so lips and sound line up. Do not also set the stream on an `<audio>` element.

## Notes

- `server.mjs` gives a short-lived key to anyone who can reach it. Add your own sign-in before you put it on the internet.
- Use headphones if the model hears itself through your speakers and cuts itself off.
- Realtime sessions are billed by OpenAI for as long as the call is open. Press "Stop" when you are done.
- Run end to end on 2 December 2026 with `gpt-realtime` in Chrome.
