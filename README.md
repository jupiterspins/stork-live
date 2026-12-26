# Stork Live

A talking face for voice agents, drawn on the visitor's own device. Give it any audio and the lips follow. No video is streamed and there is no rendering server.

![A Stork Live avatar speaking a sample sentence](https://raw.githubusercontent.com/jupiterspins/stork-live/main/docs/media/demo.gif)

**Try it in a browser:** [stork.ai/live](https://www.stork.ai/live)

**Run it on your machine, no account and no key:**

```bash
git clone --depth 1 https://github.com/jupiterspins/stork-live.git
cd stork-live
python3 -m http.server 8000
# open http://localhost:8000/examples/
```

- **How it works:** the face is a file of 3D Gaussians (about 8 MB to download) drawn with WebGL2. A 0.88 million parameter model, in plain JavaScript, turns sound into 16 mouth numbers, 25 times a second.
- **What is free:** the code is Apache-2.0. The eight library faces are free for any number of sessions and carry a "Powered by stork.ai" mark. A public site needs a [free site key](#the-site-key-and-what-is-counted).
- **What is paid:** a face of your own, without the mark, is $29 a month.
- **Limits:** head and shoulders only, drawn at 512 px, and the lip model was trained on English speech.

> Status: version 0.2. Numbers below were measured on 2026-12-01 and 2026-12-02.

## Use it

```html
<canvas id="avatar"></canvas>
<script type="module">
  import { StorkLive } from 'https://cdn.jsdelivr.net/npm/stork-live@0.2/src/stork-live.js'   // or: npm install stork-live, then import from 'stork-live'

  // 'a' to 'h' are faces from Stork's free library. The site key is free: https://www.stork.ai/dashboard/live
  const live = await StorkLive.mount(document.getElementById('avatar'), { avatar: 'a', siteKey: 'pk_stork_…' })

  // lips follow any sound you give it: an <audio> element, a WebRTC track or stream, or an AudioBuffer
  await live.speak(document.querySelector('audio'))
</script>
```

In React:

```jsx
import { StorkLiveAvatar } from 'stork-live/react'
<StorkLiveAvatar avatar="a" siteKey="pk_stork_…" audio={agentAudioTrack} style={{ width: 360 }} />
```

For LiveKit, Pipecat, OpenAI Realtime and Gemini Live see [docs/voice-agents.md](docs/voice-agents.md).

Short guides for every SDK and voice agent are at [stork.ai/live/docs](https://www.stork.ai/live/docs); each page has a Markdown copy for coding agents (add `.md`), and everything is in one file at https://www.stork.ai/live/docs/all.md.

TypeScript types are included. Helpers that follow an agent for you: `attachToRoom` from `stork-live/livekit` and `attachToPipecat` from `stork-live/pipecat`.

For LiveKit Agents there is also a plugin, [integrations/livekit](integrations/livekit): `stork.AvatarSession(avatar="a")` in the agent, `attachToRoom(room, canvas)` from `stork-live/livekit` in the page.


## The site key, and what is counted

Stork Live is free for any number of sessions, and each session is counted. A site key is free: sign in at [stork.ai/dashboard/live](https://www.stork.ai/dashboard/live), add your site's address (or your app's identifier), and pass the key as `siteKey`. The dashboard then shows your sessions and spoken minutes.

- **On your own machine** (localhost, a LAN address, a file) no key is needed.
- **On a real site without a key** the avatar still works and shows a small band asking for one.
- **What is sent:** when an avatar is mounted, the key, which face, and this client's name and version; while it speaks, for how long. The browser adds your site's address. Nothing about the visitor is sent: no identifier, no cookie, no audio.
- **The avatar never waits for these calls** and works the same if they fail. The code is in [`src/session.js`](src/session.js).

## Examples

Each folder is a complete starter. Copy it, fill in `.env`, and run it.

| Folder | What it is |
|---|---|
| [examples/livekit](examples/livekit) | A LiveKit Agents voice agent in Python, a token server and a page. |
| [examples/pipecat](examples/pipecat) | A Pipecat bot on `SmallWebRTCTransport` and a page. |
| [examples/openai-realtime](examples/openai-realtime) | Browser WebRTC to OpenAI Realtime, with a small server that mints the short-lived key. |
| [examples/vapi](examples/vapi) | A Vapi web call. One page, no server. |

The pages load the client from the CDN and use the free face `'a'`. The agent code needs no avatar plugin.

Between calls to `speak`, and in the pauses of a voice agent's stream, she blinks, breathes and keeps her mouth at rest; the head sways slowly, or holds still with `idle: 'still'`. The head moves like a speaker's only while sound is heard. That part needs nothing from a server.

| Call | What it does |
|---|---|
| `StorkLive.mount(canvas, options)` | Loads the avatar and starts drawing. Returns when the first frame is on screen. |
| `live.speak(source)` | Plays the sound and moves the lips in step with it. Resolves when the sound ends. |
| `live.stop()` | Stops speaking; the avatar goes back to idling. |
| `live.setIdle(mode)` | Changes how the head moves while she is silent (see `idle` below). |
| `live.destroy()` | Stops drawing and frees the worker. |

Options for `mount`:

| Option | Meaning |
|---|---|
| `avatar` | A library face by name (`'a'`), or the address of your own avatar file (`…/name` for `name.json` + `name.bin`). |
| `motion` | Default `{ local: true }`: a small model in the page, no server. `{ server: 'wss://…' }` uses a motion server instead. |
| `delay` | Seconds the sound is held back so lips and voice line up. Default about 0.3 for the in-page model, 0.7 for a server. |
| `idle` | How the head moves while she is silent. `'natural'` (default): a slow, small sway. `'still'`: only breathing and blinks. `'track'`: the speaking head movement all the time, as before 0.2.1. |
| `smooth` | How much the lips are smoothed between the model's 40 ms frames, from `0` (as the model gives them) to `1`. Default `0.8`: no flicker, no added delay. |
| `fps` | Most frames drawn per second, default `60`. Motion is worked out 25 times a second and blended in between. A device that cannot keep up drops to 30 by itself. |

## Where the mouth numbers come from

Two interchangeable sources:

- **A model in the page** (`src/local-motion.js`, the default). A network of 0.88 million parameters turns the sound into the 16 mouth numbers on the device, 155 ms ahead of what it shows. It is plain JavaScript: no WebAssembly and no ML runtime. Nothing leaves the device and there is nothing to pay per minute. The model file is 3.3 MB compressed.
- **A motion server.** Speech goes up a WebSocket as it is spoken, the numbers come back. Useful when the page cannot run the model.

Any avatar can be driven by either. Avatars other than the first presenter carry a small translation table, so one motion model serves every face.

## Driving it from a voice agent

`speak` takes whatever the agent's voice arrives as:

```js
// a WebRTC or LiveKit audio track
await live.speak(new MediaStream([remoteAudioTrack]))

// a text-to-speech reply fetched as a file
const clip = await audioContext.decodeAudioData(await (await fetch(ttsUrl)).arrayBuffer())
await live.speak(clip)
```

The avatar plays the sound itself, held back so the lips line up. Mute the original element or track so it is not heard twice.

**Budget for the delay.** With the in-page lip model the voice is held back by 0.22 s, plus up to 0.06 s in browsers whose audio callback gives less lead (Firefox). So every reply is heard about 0.2 to 0.3 s later than it would be without the avatar, and your agent does not see that delay. When the user interrupts, call `live.stop()` (or `face.live.stop()` with the helpers): it cuts the sound at once, including what was still held back.

**Sound quality.** The voice is played at the device's own sample rate, as your text-to-speech made it. Only the lip model gets a 16 kHz copy.

## In an app

For React Native and Expo there is a ready component: [`stork-live-react-native`](sdk/react-native).

The renderer is a web page, so on iOS and Android it runs inside the system web view: `WKWebView` on iOS, `WebView` on Android, with the page and avatar files bundled in the app or loaded from a server. It needs WebGL2, which every phone from the last several years has.

## Measured

| | Result |
|---|---|
| Avatar download | 8.1 to 8.5 MB (compressed transfer) |
| In-page motion model | 3.3 MB compressed; about 20 ms of processor time per second of speech |
| Lip movement against FlashHead on 18 unseen clips | 0.71 for the in-page model; FlashHead agrees with itself at about 0.90 |
| Draw rate, iPhone 15 Pro Max, Safari | 60 frames a second |
| Draw rate, Pixel 6 Pro, Chrome | 60 frames a second |
| Firefox 161 on a Mac (from 0.1.2) | Draws at the screen's rate; every lip frame on time |
| Picture against the reference GPU renderer | 45 dB (compact file), 52 dB (full file) |

## How it is built

- The avatar is about 137,600 small 3D Gaussians. Half are attached to a face mesh of 478 tracked points plus a short skirt past the jawline; the rest carry hair, neck, shoulders and background.
- 19 controls (16 mouth, 3 eyes) and 7 head-pose numbers set the mesh. Each Gaussian follows its triangle.
- A tiny network turns the controls into 24 blend weights, which mix stored offsets for the Gaussians that move with the face.
- The graphics chip does all of that in one vertex shader. JavaScript only moves the mesh and sorts the Gaussians back to front, in a worker.

## Files

| File | Purpose |
|---|---|
| `src/stork-live.js` | The public API, idle behaviour, audio timing. |
| `src/gpu.js` | The WebGL2 renderer. |
| `src/order.js`, `src/orderWorker.js` | Back-to-front draw order, off the main thread. |
| `src/pack.js` | Loader for avatar and model packs. |
| `src/local-motion.js` | The in-page motion model. |
| `src/livekit.js` | `attachToRoom`: draws the face a LiveKit agent names and follows its voice. |
| `src/pipecat.js` | `attachToPipecat`: draws the face a Pipecat bot names and follows its voice. |
| `integrations/livekit` | The LiveKit Agents plugin (Python). Not part of the npm package. |
| `sdk/swift` (and `Package.swift`) | The native iOS and macOS client: Swift + Metal, installable as a Swift package by this repository's URL. |
| `sdk/android` | The native Android client: Kotlin + OpenGL ES 3. On Maven Central as `ai.stork:storklive`. |
| `sdk/react-native` | `stork-live-react-native`, the React Native and Expo component. Its own npm package. |
| `integrations/pipecat` | `pipecat-stork`, the Pipecat processor (Python). Not part of the npm package. |
| `assets/idle.*` | Head-movement track, resting mouth, eye shapes. |
| `assets/motion.*` | The in-page motion model's weights. |
| `examples/index.html` | A page with a sample sentence and a microphone demo. |
| `examples/livekit`, `examples/pipecat`, `examples/openai-realtime`, `examples/vapi` | Voice agent starters. Not part of the npm package. |

## Free and paid

| | Price | What it is |
|---|---|---|
| Free | $0 | Stork's presenter library. Unlimited sessions, minutes and viewers, with a free site key. The picture carries "Powered by stork.ai", with Stork's bird landing on it |
| Your own avatar | $29 a month, flat | A face of your own, from a photo or made for you, without the Stork name. Any traffic |

The mark is part of the free avatar file, and free avatars may only be shown with it. Avatar files say they are AI-generated (`__format.ai_generated`); in the EU, people must also be told when they are talking to an AI, which is the page owner's job once the Stork mark is gone.

## The avatar file format

Version 1 is frozen. A file made today will be read by every later version of this client, and you may host avatar files yourself.

## Licence

Apache-2.0 for the code in this folder. Avatar files are licensed separately: free library avatars carry the Stork mark inside the file and may be used only with the mark showing; your own avatar files have no mark.
