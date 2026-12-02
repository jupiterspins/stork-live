# Stork Live with Pipecat

A Pipecat bot with a face. The bot speaks over Pipecat's own WebRTC transport (`SmallWebRTCTransport`). The page hands the bot's audio track to the avatar. Nothing about the avatar runs in the bot.

## Files

| File | Purpose |
|---|---|
| `bot.py` | A small bot that speaks a greeting with OpenAI text to speech. |
| `index.html` | Draws the avatar and connects to the bot. |

`bot.py` is the smallest bot that produces a voice. It does not listen or answer yet. Add your speech-to-text and LLM services to the pipeline to make it a full agent. The page stays the same.

## Environment variables

Copy `.env.example` to `.env` and fill in:

- `OPENAI_API_KEY`

## Run

You need Python 3.11 or newer.

```sh
cp .env.example .env          # then fill it in
python -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt

python bot.py                 # terminal 1, listens on http://localhost:7860
python -m http.server 8000    # terminal 2, serves the page
```

Open http://localhost:8000 and press "Start talking". Allow the microphone. The bot speaks its greeting and the avatar's lips follow.

If the bot runs somewhere else, open `http://localhost:8000/?bot=http://host:port`.

## The part that matters

```js
onTrackStarted: (track, participant) => {
  if (track.kind === 'audio' && !participant?.local) live.speak(track)
}
```

With this transport the bot's track arrives with `participant` undefined. So the test is "not local", not "is the bot".

The avatar plays the bot's voice itself, about a third of a second late, so lips and sound line up. Do not also play the track through an `<audio>` element.

## Notes

- The Pipecat runner also serves its own test client at http://localhost:7860. That page has no avatar. Use the page in this folder.
- The runner allows requests from any origin by default. Restrict that before you deploy.
- The same callback works with `DailyTransport`.
- Tested with `pipecat-ai` 1.17, `@pipecat-ai/client-js` 1.18 and `@pipecat-ai/small-webrtc-transport` 1.11 in Chrome.
