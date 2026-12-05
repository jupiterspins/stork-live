# Stork Live with Vapi

A Vapi assistant with a face. The page starts a Vapi web call, takes the assistant's voice from Vapi's web SDK, and gives it to the avatar. There is no server to run and nothing to add to the assistant.

## Files

| File | Purpose |
|---|---|
| `index.html` | Draws the avatar and starts the Vapi call. |

## What you need from Vapi

- Your **public key**. It is made to sit in a page. Never put a private key in a page.
- The **id of an assistant**.

Put both at the top of `index.html`, or pass them in the address for a quick try: `?key=...&assistant=...`.

## Run

Serve the folder from localhost (the microphone needs it), for example:

```sh
python3 -m http.server 8000
```

Open http://localhost:8000 and press "Start talking". Allow the microphone.

## The part that matters

```js
vapi.on('audio', (player) => {
  player.muted = true              // Vapi's own <audio> element: silence it
  live.speak(player.srcObject)     // the avatar plays the voice itself, in step with the lips
})
```

The avatar plays the assistant's voice about a third of a second late, so lips and sound line up. If Vapi's element is left unmuted the voice is heard twice.

## Notes

- On your own machine no Stork site key is needed. On a live site add `siteKey: 'pk_stork_…'` to `StorkLive.mount`; the key is free.
- Vapi bills the call for as long as it is open. Press "Stop" when you are done.
- Use headphones if the assistant hears itself through your speakers.
- Run end to end on 5 December 2026 against a default Vapi assistant, with `@vapi-ai/web` 3.1.1 and `stork-live` 0.2 in Chrome.
