# pipecat-stork

[Stork Live](https://www.stork.ai/live) avatars for [Pipecat](https://github.com/pipecat-ai/pipecat): a talking avatar that the user's browser draws itself.

This integration is built and maintained by Stork, the company behind Stork Live.

## How it differs from a video service

A Stork Live avatar is a file of about 8 MB that the browser downloads and draws. A small model in the page moves the lips from the bot's voice. So:

- sessions are free and unlimited, and nothing is billed per minute. The page passes a free site key (`siteKey`, from stork.ai/dashboard/live; not needed on localhost). The library faces are free and carry a "Powered by stork.ai" mark;
- the bot produces no video, and its audio is not changed or redirected;
- the only thing the bot does is tell the page which face to draw.

`StorkLiveAvatar` is a pass-through processor that sends that name to the client as an RTVI server message.

## Installation

```bash
pip install pipecat-stork        # or: uv add pipecat-stork
```

## Usage with a Pipecat pipeline

```python
from pipecat_stork import StorkLiveAvatar

avatar = StorkLiveAvatar(avatar="a")   # "a" to "h" are free library faces

pipeline = Pipeline([transport.input(), stt, llm, tts, avatar, transport.output()])
```

`avatar` can also be the https address of an avatar file of your own, such as `https://cdn.example/faces/me`. The site that hosts it must allow your page to fetch it (CORS: `Access-Control-Allow-Origin`), unless it is the same site. When it is omitted, the processor reads `STORK_AVATAR`, then uses `"a"`. `await avatar.set_avatar("c")` switches the face during a call. RTVI must be enabled on the task, which is Pipecat's default.

In the page:

```js
import { attachToPipecat } from 'stork-live/pipecat'

const face = attachToPipecat(client, canvas, { audioContext, siteKey: 'pk_stork_…' })   // before client.connect()
```

`attachToPipecat` draws the face the bot named and moves its lips with the bot's voice. The avatar plays that voice itself, 0.2 to 0.3 seconds late, so lips and sound line up. Budget for that in your turn latency: the agent does not see it. When the user interrupts, call `face.live.stop()` to cut the sound at once. Do not also attach the bot's audio track to an `<audio>` element, or the voice is heard twice. If the named face cannot be loaded, it reports the error and draws the default face.

Browsers only start sound after a click. Open `new AudioContext()` in your click handler and pass it as `audioContext`.

## Running the example

[`example/`](example) is a bot that speaks a greeting, and a page.

```sh
cd example
cp .env.example .env          # then fill in OPENAI_API_KEY
python -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt

python bot.py                 # terminal 1, listens on http://localhost:7860
python -m http.server 8000    # terminal 2, serves the page
```

Open http://localhost:8000 and press "Start talking".

## Limits

- Head and shoulders at 512 pixels. No hands, no body, no camera moves.
- The lip model was trained on English.
- The page helper is for browsers. In a native app, run it in a web view.
- Interruptions need nothing special: the lips follow whatever audio the bot sends, and stop when it stops.

## Compatibility

Tested with Pipecat v1.17.0, `@pipecat-ai/client-js` 1.18 and `@pipecat-ai/small-webrtc-transport` 1.11 in Chrome, on 2 December 2026.

## Tests

```sh
uv run --with pytest --with-editable . pytest tests
```

## License

Apache-2.0. See [CHANGELOG.md](CHANGELOG.md) for changes.
