# LiveKit Plugins Stork

Agent Framework plugin for [Stork Live](https://www.stork.ai/live?utm_source=livekit) avatars.

## Client-side rendering

A Stork Live avatar is drawn by the user's browser. The lip movement is also worked out there, from the agent's voice. So this plugin is small:

- No avatar worker joins the room, and there is no video track.
- The agent keeps publishing its voice to the room as usual. Nothing is redirected.
- Sessions are free and unlimited, with no per-minute charge. The page passes a free site key (`siteKey`, from stork.ai/dashboard/live; not needed on localhost). The library faces are free and carry a "Powered by stork.ai" mark.

The plugin tells the frontend which avatar to draw, through the `stork.avatar` attribute on the agent participant. Your frontend draws it with the [`stork-live`](https://www.npmjs.com/package/stork-live) npm package. A standard LiveKit video renderer shows nothing, because there is no video.

## Installation

```bash
pip install livekit-plugins-stork
```

## Usage

In the agent:

```python
from livekit.plugins import stork

avatar = stork.AvatarSession(avatar="a")  # "a" to "h" are free library faces
await avatar.start(session, room=ctx.room)

await session.start(room=ctx.room, agent=...)  # audio output stays enabled
```

`avatar` can also be the https address of an avatar file of your own, such as `https://cdn.example/faces/me`. The site that hosts it must allow your page to fetch it (CORS: `Access-Control-Allow-Origin`), unless it is the same site. When it is omitted, the plugin reads `STORK_AVATAR`, then uses `"a"`. `await avatar.set_avatar("c")` switches the face during a call.

In the frontend:

```js
import { attachToRoom } from 'stork-live/livekit'

const face = await attachToRoom(room, canvas, { audioContext, siteKey: 'pk_stork_…' })   // before or after room.connect()
```

`attachToRoom` draws the face the agent named and moves its lips with the agent's voice. The avatar plays that voice itself, 0.2 to 0.3 seconds late, so lips and sound line up. Budget for that in your turn latency: the agent does not see it. When the user interrupts, call `face.live.stop()` to cut the sound at once. Do not attach the agent's audio track to an `<audio>` element, and leave `<RoomAudioRenderer />` out, or the voice is heard twice.

Browsers only start sound after a click. Open `new AudioContext()` in your click handler and pass it as `audioContext`.

`attachToRoom` follows agent participants only, and ignores a `stork.avatar` attribute set by
anyone else. If the named face cannot be loaded, it reports the error and draws the default face.
An avatar address must end in the file's name, with no query string or fragment.

## Example

[`example/`](example) is a complete agent, token server and page.

```sh
cd example
cp .env.example .env          # then fill it in
python -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt

livekit-server --dev          # terminal 1, only if you run LiveKit locally
python agent.py dev           # terminal 2
python server.py              # terminal 3
```

Open http://localhost:8000 and press "Start talking".

## What it does not do

- It shows head and shoulders at 512 pixels. No hands, no body, no camera moves.
- `wait_for_join()` returns at once, because no participant joins.
- The lips follow the sound the browser receives. The plugin does not report playback start and finish to the agent session; the session's own audio output does that as usual.
- The frontend helper is for browsers. In a native app, run it in a web view.

## Compatibility

Run end to end on 2 December 2026 with `livekit-agents` 1.9.0 and on 22 December 2026 with 1.9.7 and `stork-live` 0.2.4, `livekit-server` 1.13 and `livekit-client` 2 in Chrome. This plugin is maintained by Stork, the company behind Stork Live.

## Tests

```sh
uv run --with pytest --with . pytest tests
```
