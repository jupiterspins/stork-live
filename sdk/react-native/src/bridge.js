// The page that runs inside the web view. It loads the Stork Live client from the CDN, draws the avatar,
// and takes orders from the app as JSON messages. Kept as a string so the package needs no asset pipeline.
//
// App -> page:  {type:'speakUrl', url}            play an audio file and lip-sync to it
//               {type:'pcm', data, rate}          a chunk of 16-bit mono PCM, base64 (a live voice agent's audio)
//               {type:'stop'}                     stop speaking, drop queued audio
//               {type:'avatar', avatar}           switch face
// Page -> app:  {type:'ready', avatar, loadMs} | {type:'speaking', value} | {type:'error', message}
export const CLIENT_VERSION = '0.2'

export function bridgeHtml({ avatar = 'a', siteKey, debug = false, clientUrl, background = '#000' } = {}) {
  // what the page tells Stork about this avatar (the web client's session.js): the app's free site key, and whether this is a development build
  const count = JSON.stringify({ siteKey: siteKey || undefined, debug: !!debug, client: 'react-native-webview' })
  const client = clientUrl || `https://cdn.jsdelivr.net/npm/stork-live@${CLIENT_VERSION}/src/stork-live.js`
  return `<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
<style>html,body{margin:0;height:100%;background:${background};overflow:hidden}#w{width:100%;height:100%;display:flex;align-items:center;justify-content:center}canvas{width:100%;height:100%;object-fit:contain;display:block}</style>
</head><body><div id="w"><canvas id="c"></canvas></div>
<script type="module">
const send = (m) => { const s = JSON.stringify(m); if (window.ReactNativeWebView) window.ReactNativeWebView.postMessage(s); else if (window.parent !== window) window.parent.postMessage(s, '*'); (window.__out = window.__out || []).push(m) }
const fail = (e) => send({ type: 'error', message: String((e && e.message) || e) })
window.addEventListener('error', (e) => fail(e.message)); window.addEventListener('unhandledrejection', (e) => fail(e.reason))
let StorkLive, live = null, ctx = null, out = null, playAt = 0, queue = Promise.resolve(), wanted = ${JSON.stringify(avatar)}, speakingUrl = 0
const playing = new Set()
const audio = () => { if (!ctx) { const AC = window.AudioContext || window.webkitAudioContext; ctx = new AC() } if (ctx.state !== 'running') ctx.resume(); if (live) live.ctx = ctx; return ctx }
const mount = (name) => (queue = queue.then(async () => {
  const t0 = performance.now()
  if (live) { live.destroy(); live = null; out = null; const c = document.getElementById('c'), f = c.cloneNode(false); c.replaceWith(f) }
  live = await StorkLive.mount(document.getElementById('c'), { avatar: name, ...${count} }); if (ctx) live.ctx = ctx
  send({ type: 'ready', avatar: name, loadMs: Math.round(performance.now() - t0) })
}).catch(fail))
const dropQueued = () => { playing.forEach((s) => { try { s.stop() } catch (e) {} }); playing.clear(); playAt = 0 }
const stop = () => { speakingUrl++; dropQueued(); out = null; if (live) live.stop(); send({ type: 'speaking', value: false }) }
async function speakUrl(url) {
  const me = ++speakingUrl; dropQueued(); out = null
  const c = audio(), buf = await c.decodeAudioData(await (await fetch(url)).arrayBuffer())
  if (me !== speakingUrl || !live) return
  send({ type: 'speaking', value: true }); await live.speak(buf)
  if (me === speakingUrl) send({ type: 'speaking', value: false })
}
function pcm(data, rate) {
  if (!live) return
  const c = audio()
  if (!out) { speakingUrl++; out = c.createMediaStreamDestination(); live.speak(out.stream); send({ type: 'speaking', value: true }) }
  const raw = atob(data), n = raw.length >> 1, buf = c.createBuffer(1, n, rate || 24000), ch = buf.getChannelData(0)
  for (let i = 0; i < n; i++) { const v = raw.charCodeAt(2 * i) | (raw.charCodeAt(2 * i + 1) << 8); ch[i] = (v >= 0x8000 ? v - 0x10000 : v) / 0x8000 }
  const src = c.createBufferSource(); src.buffer = buf; src.connect(out)
  playAt = Math.max(playAt, c.currentTime + 0.05); src.start(playAt); playAt += buf.duration
  playing.add(src); src.onended = () => playing.delete(src)
}
const onMessage = (e) => {
  let m = e.data; if (typeof m === 'string') { try { m = JSON.parse(m) } catch (x) { return } }
  if (!m || typeof m !== 'object') return
  queue.then(() => {
    if (m.type === 'speakUrl') speakUrl(m.url).catch(fail)
    else if (m.type === 'pcm') pcm(m.data, m.rate)
    else if (m.type === 'stop') stop()
    else if (m.type === 'avatar' && m.avatar !== wanted) { wanted = m.avatar; mount(wanted) }
  })
}
window.addEventListener('message', onMessage); document.addEventListener('message', onMessage)   // iOS and Android deliver differently
try { ({ StorkLive } = await import(${JSON.stringify(client)})); mount(wanted) } catch (e) { fail(e) }
</script></body></html>`
}
