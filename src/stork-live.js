// Stork Live: a talking avatar drawn in the browser.
//
//   import { StorkLive } from './stork-live.js'
//   const live = await StorkLive.mount(canvas, { avatar: 'https://…/avatar_a_c5', motion: { server: 'wss://…/ws' } })
//   await live.speak(audioElementOrStreamOrBuffer)     // her lips follow the sound; the sound is played in step with them
//
// The page draws everything itself. Per video frame it needs 16 mouth numbers; they come from a "motion source":
// a motion server (speech goes up a WebSocket, numbers come back) or a small model running in this page.
// Blinks, head movement and the resting face are produced here, so the avatar is alive before, between and after speech.
import { loadPack } from './pack.js'
import { To16k } from './resample.js'
import { GpuAvatar } from './gpu.js'
import { LocalMotion } from './local-motion.js'
import { Session, KEY_LINK, VERSION } from './session.js'
export { LocalMotion, VERSION }

const FPS = 25, KM = 16
export const LIBRARY = 'https://cdn.jsdelivr.net/npm/stork-live-avatars@1/'   // Stork's free library: the npm package stork-live-avatars, served by jsDelivr
const MARK_LINK = 'https://www.stork.ai/live?ref=live-mark'   // where the mark on a free avatar leads

/** Motion from a server: 16 kHz speech up, mouth numbers down. */
export class ServerMotion {
  constructor(url) { this.url = url; this.delay = 0.7; this.onFrames = null; this.sock = null }
  async open() {
    const s = this.sock = new WebSocket(this.url); s.binaryType = 'arraybuffer'
    await new Promise((res, rej) => { s.onopen = res; s.onerror = () => rej(new Error('cannot reach the motion server')) })
    s.onmessage = (e) => {
      if (typeof e.data === 'string') { const m = JSON.parse(e.data); if (m.hello) this.hello = m; return }
      const f0 = new Int32Array(e.data, 0, 1)[0], v = new Float32Array(e.data, 4), w = this.hello ? this.hello.cfg.controls + 7 : 26, n = v.length / w
      const out = new Float32Array(n * KM); for (let i = 0; i < n; i++) out.set(v.subarray(i * w, i * w + KM), i * KM)
      if (this.onFrames) this.onFrames(f0, out)
    }
  }
  push(pcm) { const i16 = new Int16Array(pcm.length); for (let i = 0; i < pcm.length; i++) i16[i] = Math.max(-32768, Math.min(32767, pcm[i] * 32768)); if (this.sock && this.sock.readyState === 1) this.sock.send(i16.buffer) }
  close() { try { this.sock && this.sock.close() } catch (e) {} this.sock = null }
}

export class StorkLive {
  /** canvas: a <canvas>; opts.avatar: address of the avatar pack without extension; opts.motion: { server } or a motion-source object;
   *  opts.siteKey: your free site key (https://www.stork.ai/dashboard/live); not needed on your own machine;
   *  opts.assets: where idle.json/idle.bin live (default: next to this file, ../assets/idle) */
  static async mount(canvas, opts = {}) {
    const live = new StorkLive(); await live._init(canvas, opts); return live
  }

  async _init(canvas, opts) {
    this.opts = opts; canvas.width = canvas.height = 512
    // a bare name ('a', 'b', …) is a face from Stork's free library; anything with a slash is an address of your own
    let A = await loadPack(/[/:]/.test(opts.avatar) ? opts.avatar : LIBRARY + opts.avatar)
    this.g = new GpuAvatar(canvas, A, { exactz: true, worker: true })
    const idle = await loadPack(opts.assets || new URL('../assets/idle', import.meta.url).href)
    // An avatar other than the first presenter carries a translation table: motion is always made for the first presenter's controls.
    this.rt = A.rt_W ? { W: A.rt_W.slice(), pm: A.rt_pred_mean.slice(), gain: A.rt_gain.slice(), mean: A.rt_mean.slice() } : null
    this.rest = (A.rt_rest || idle.rest).slice(); this.eyeOpen = (A.rt_eye_open || idle.eye_open).slice(); this.eyeClosed = (A.rt_eye_closed || idle.eye_closed).slice()
    this.KE = this.eyeOpen.length; this.head = idle.head; this.nHead = idle.__shape.head[0]
    this._initHead(opts.idle)
    this.bytes = A.__bytes; const png = (v) => URL.createObjectURL(new Blob([v.slice()], { type: 'image/png' })), wm = A.wm_pill_png ? [png(A.wm_pill_png), png(A.wm_bird_png), A.wm_meta.slice()] : null; A = null
    // motion: { local: true | address } runs the small model in this page (nothing leaves the device); { server: 'wss://…' } asks a motion server
    const mo = opts.motion || { local: true }
    this.motionSrc = mo.push ? mo : mo.local ? new LocalMotion(mo.local === true ? new URL('../assets/motion', import.meta.url).href : mo.local, { rest: idle.rest.slice() }) : null
    if (wm) {   // free avatars carry the "Powered by stork.ai" mark in the file itself; your own, licensed avatar files have none
      await this.g.setWatermark(...wm)
      const hit = (e) => { const r = canvas.getBoundingClientRect(), k = 512 / r.width, x = (e.clientX - r.left) * k, y = (e.clientY - r.top) * k, [px, py, pw, ph] = this.g.wmLink; return x >= px && x <= px + pw && y >= py && y <= py + ph }
      canvas.addEventListener('click', (e) => { if (hit(e)) window.open(MARK_LINK, '_blank', 'noopener') })
      canvas.addEventListener('mousemove', (e) => { canvas.style.cursor = hit(e) ? 'pointer' : '' })
    }
    await this.g.workerUp()
    this.bs = new Float32Array(KM + this.KE); this.mouth = new Float32Array(KM); this.tmp = new Float32Array(KM)
    this.frames = new Map(); this.speaking = null; this.blend = 0; this.lastMouth = this.rest.slice()
    this.t0 = performance.now(); this.shown = -1; this.nextBlink = 40; this.headI = Math.floor(Math.random() * (this.nHead - 600)); this.stats = { drawn: 0, late: 0 }
    this.fps = Math.max(25, Math.min(120, opts.fps || 60)); this.smoothW = Math.max(0, Math.min(1, opts.smooth === undefined ? 0.8 : opts.smooth)) / 4; this.slow = 0; this.missed = 0; this.lastMiss = 0; this.graceUntil = performance.now() + 3000; this.stepDrawn = false
    this.mix = new Float32Array(KM); this.poseA = new Float32Array(7); this.poseB = new Float32Array(7); this.poseNow = new Float32Array(7)
    { const p = this._headPose(0); this.poseA.set(p); this.poseB.set(p) }
    this._tick = this._tick.bind(this); this.alive = true; requestAnimationFrame(this._tick)
    this._count(canvas, opts)
  }

  // Counted sessions (session.js): tell Stork this avatar was mounted, then how long it speaks. Never awaited; a failure changes nothing here.
  _count(canvas, opts) {
    try {
      this.spoken = 0   // video frames during which this avatar was speaking, over its whole life
      const face = /[/:]/.test(opts.avatar) ? 'own' : String(opts.avatar)
      this.session = new Session({ siteKey: opts.siteKey, face, client: opts.client, platform: opts.platform, app: opts.app, debug: opts.debug, api: opts.api }, (why) => {
        // the band across the top: "free key" on a site without one, or a key that belongs to another site; a click leads to the key
        this.g.setNotice(why === 'site' ? 'This Stork Live key belongs to another site' : 'Stork Live: add your free site key', 'stork.ai/live')
        if (!this._noticeClick) {
          const hit = (e) => { const r = canvas.getBoundingClientRect(); return (e.clientY - r.top) * 512 / r.height <= this.g.noticeH }
          this._noticeClick = (e) => { if (hit(e)) window.open(KEY_LINK, '_blank', 'noopener') }
          canvas.addEventListener('click', this._noticeClick)
        }
      })
      this.session.start()
      const say = (last) => this.session.report(this.spoken / FPS * 1000, last)
      this._countTimer = setInterval(() => say(false), 60000)
      this._countBye = () => say(true)
      if (typeof addEventListener !== 'undefined') addEventListener('pagehide', this._countBye)
    } catch (e) {}
  }

  // ---- head movement
  // The track in idle.bin is a presenter's real head movement while TALKING. Played while the avatar is silent it looks like
  // a person speaking with the mouth shut, so it is used only while sound is heard. Between sentences the head settles on the
  // track's average pose and either sways slowly and breathes ('natural') or only breathes ('still'). 'track' keeps the old
  // behaviour: the talking track at all times.
  _initHead(mode) {
    const N = this.nHead, H = this.head, mean = new Float32Array(7), sd = new Float32Array(7)
    for (let i = 0; i < N; i++) for (let k = 0; k < 7; k++) mean[k] += H[i * 7 + k] / N
    for (let i = 0; i < N; i++) for (let k = 0; k < 7; k++) sd[k] += (H[i * 7 + k] - mean[k]) ** 2 / N
    for (let k = 0; k < 7; k++) sd[k] = Math.sqrt(sd[k])
    this.headMean = mean; this.headSd = sd; this.pose = new Float32Array(7); this.talk = 0; this.heardUntil = -1
    // slow sway: per channel, three sines with periods of 6 to 23 seconds and random phases
    this.sway = []; for (let k = 0; k < 7; k++) for (let j = 0; j < 3; j++) this.sway.push({ k, w: 2 * Math.PI / (6 + Math.random() * 17) / FPS, ph: Math.random() * 6.3 })
    this.setIdle(mode)
  }

  /** How the head moves while the avatar is silent: 'natural' (default), 'still' or 'track'. Can be changed at any time. */
  setIdle(mode) { this.idleMode = mode === 'still' || mode === 'track' ? mode : 'natural' }

  _headPose(i) {
    const p = this.pose, mean = this.headMean, sd = this.headSd, tr = this.head.subarray(this.headI * 7, this.headI * 7 + 7)
    if (this.idleMode === 'track') { p.set(tr); return p }
    // heard: sound above the noise floor at the moment the listener hears it; held 0.6 s so short pauses inside a sentence stay "talking"
    const sp = this.speaking, now = sp ? sp.ctx.currentTime : 0
    if (sp && sp.levels) { while (sp.levels.length && sp.levels[0][0] <= now) { const [, rms] = sp.levels.shift(); if (rms > 0.012) this.heardUntil = now + 0.6 } }
    const target = sp && now < this.heardUntil ? 1 : 0
    this.talk += (target - this.talk) * (target ? 0.07 : 0.035)          // about 0.6 s into talking, 1.2 s back to listening
    const t = this.talk * this.talk * (3 - 2 * this.talk)                // eased
    // breathing: about 15 breaths a minute, a fraction of a degree of pitch and a little rise
    const br = Math.sin(2 * Math.PI * 0.25 * i / FPS)
    const still = this.idleMode === 'still', amp = still ? 0 : 0.18     // sway at 18% of the talking movement
    for (let k = 0; k < 7; k++) p[k] = mean[k]
    if (amp) for (const s of this.sway) p[s.k] += amp * sd[s.k] * 0.8 * Math.sin(s.w * i + s.ph)
    p[0] += br * 0.012 * (still ? 0.6 : 1); p[4] += br * 0.006 * (still ? 0.6 : 1)
    for (let k = 0; k < 7; k++) p[k] += t * (tr[k] - p[k])
    return p
  }

  _retarget(m) {   // first presenter's 16 mouth controls -> this avatar's
    if (!this.rt) return m
    const { W, pm, gain, mean } = this.rt, o = this.tmp
    for (let j = 0; j < KM; j++) { let s = W[KM * KM + j]; for (let i = 0; i < KM; i++) s += m[i] * W[i * KM + j]; o[j] = mean[j] + (s - pm[j]) * gain[j] }
    return o
  }

  // Smoothed mouth for speech frame f: a short centred window over the model's frames ([w, 1-2w, w], w = smooth/4). The model's
  // output flickers from one 40 ms frame to the next (a shape, then partly back, then on again); drawn as it is, the lips move
  // in small hard steps. The frame after f has always arrived by the time f is drawn, so the window adds no delay.
  _mouthAt(f) {
    const c = this.frames.get(f); if (!c) return null
    const w = this.smoothW; if (!w) return c
    const a = this.frames.get(f - 1) || c, b = this.frames.get(f + 1) || c, o = this.sm || (this.sm = [new Float32Array(KM), new Float32Array(KM)])
    const out = o[this.smI ^= 1]; for (let j = 0; j < KM; j++) out[j] = w * a[j] + (1 - 2 * w) * c[j] + w * b[j]
    return out
  }

  // The audio clock moves in steps of 10 to 45 ms (one audio callback at a time). Between steps it is carried forward by the page
  // clock, so frames drawn between two steps still move on smoothly; it never runs backwards and never more than 60 ms ahead.
  _audioNow(sp, now) {
    const ct = sp.ctx.currentTime
    if (ct !== sp.ctLast) { sp.ctLast = ct; sp.ctAt = now }
    let t = ct + Math.min(0.06, (now - sp.ctAt) / 1000)
    if (sp.tLast !== undefined && t < sp.tLast) t = sp.tLast
    return (sp.tLast = t)
  }

  _tick(now) {
    if (!this.alive) return
    requestAnimationFrame(this._tick)
    now = now || performance.now()
    const x = (now - this.t0) / 1000 * FPS, i = Math.floor(x), fr = x - i
    const sp = this.speaking
    if (i !== this.shown) {
      // once per 40 ms, on every browser frame whether or not it is drawn: counting, blinks, head pose (the counts stay per 25 fps frame)
      // A device that misses 40 ms steps draws 30 a second, and one that keeps missing them one frame per step (lips still smoothed).
      // Only gaps of 2 to 5 steps count (a longer one is a hidden tab or a pause); none in the first 3 s after mount or after a pause;
      // one is forgiven every 10 s without a miss, so a device that was busy for a moment climbs back.
      const gapSteps = this.shown >= 0 ? i - this.shown : 1
      if (gapSteps > 5) this.graceUntil = now + 3000
      else if (gapSteps >= 2 && now >= this.graceUntil) { this.missed++; this.lastMiss = now }
      if (this.missed > 0 && now - this.lastMiss > 10000) { this.missed--; this.lastMiss = now }
      this.shown = i
      if (sp && sp.tPlay !== Infinity) { const f = Math.floor((sp.ctx.currentTime - sp.tPlay) * FPS) + 1; if (f >= 0) { this.spoken++; if (this.frames.get(f)) this.stats.drawn++; else if (sp.sent) this.stats.late++; for (const k of this.frames.keys()) { if (k < f - 2) this.frames.delete(k); else break } } }
      if (i - this.nextBlink >= 4) this.nextBlink = i + 62 + Math.floor(Math.random() * 63)
      this.headI = this.headI + 1 < this.nHead ? this.headI + 1 : 50
      const p = this._headPose(i); this.poseA.set(this.poseB); this.poseB.set(p)
      if (this.missed >= 6) this.stepDrawn = false
    }
    // draw at most `fps` times a second (default 60), 30 once steps are being missed, or once per step if they keep being missed
    if (this.missed >= 6) { if (this.stepDrawn) return; this.stepDrawn = true }
    else { const gap = 1000 / (this.costly || this.missed >= 2 ? 30 : this.fps); if (this.lastDraw !== undefined && now - this.lastDraw < gap - 2) return }
    const dt = this.lastDraw === undefined ? 40 : Math.min(100, now - this.lastDraw); this.lastDraw = now
    // mouth: the smoothed speech frames either side of this moment, blended by where it falls between them; else ease to rest
    let m = null
    if (sp && sp.tPlay !== Infinity) {
      const t = (this._audioNow(sp, now) - sp.tPlay) * FPS, f = Math.floor(t), u = t - f   // same average timing as one frame held per step
      if (f >= 0) {
        const a = this._mouthAt(f), b = this._mouthAt(f + 1)
        if (a && b) { const o = this.mix; for (let j = 0; j < KM; j++) o[j] = a[j] + u * (b[j] - a[j]); m = o } else m = a || b
      }
    }
    const k = dt / 40
    if (m) { this.lastMouth = this._retarget(m).slice(); this.blend = Math.min(1, this.blend + 0.34 * k) } else this.blend = Math.max(0, this.blend - 0.2 * k)
    for (let j = 0; j < KM; j++) this.bs[j] = this.rest[j] + this.blend * (this.lastMouth[j] - this.rest[j])
    // eyes: a blink is four frames (closing, closed, opening, nearly open), every 2.5 to 5 seconds, blended between frames
    const W = [0, 0.55, 1, 0.75, 0.25, 0], wb = (n) => { const b = n - this.nextBlink; return b >= 0 && b < 4 ? W[b + 1] : 0 }, w = wb(i) + fr * (wb(i + 1) - wb(i))
    for (let q = 0; q < this.KE; q++) this.bs[KM + q] = this.eyeOpen[q] + w * (this.eyeClosed[q] - this.eyeOpen[q])
    // head: the pose of the last two 40 ms steps, blended (40 ms behind, which nobody sees, and no steps)
    const P = this.poseNow; for (let q = 0; q < 7; q++) P[q] = this.poseA[q] + fr * (this.poseB[q] - this.poseA[q])
    const t0 = performance.now(); this.g.frame(this.bs, P); const c = performance.now() - t0
    this.cost = this.cost === undefined ? c : this.cost * 0.95 + c * 0.05
    if (!this.costly && this.cost > 12 && ++this.slow > 30) this.costly = true
  }

  /** source: a MediaStream or one audio track (microphone, WebRTC, a voice agent), an <audio>/<video> element, or an AudioBuffer. Resolves when it ends (never, for a stream; call stop()). */
  async speak(source, { seconds } = {}) {
    this.stop()
    if (typeof MediaStreamTrack !== 'undefined' && source instanceof MediaStreamTrack) source = new MediaStream([source])
    // the voice is played at the device's own rate; only the lip model gets a 16 kHz copy (an audio context you set on `ctx` is used as it is)
    const AC = window.AudioContext || window.webkitAudioContext, ctx = this.ctx || (this.ctx = new AC()); if (ctx.state !== 'running') await ctx.resume()
    const to16 = ctx.sampleRate === 16000 ? null : new To16k(ctx.sampleRate)
    const motion = this.motionSrc || new ServerMotion(this.opts.motion.server)
    await motion.open(); const delay = this.opts.delay || motion.delay || 0.7
    let node, ended = null
    if (source instanceof AudioBuffer) { node = ctx.createBufferSource(); node.buffer = source; ended = new Promise((r) => { node.onended = r }) }
    else if (source instanceof MediaStream) {
      // Chrome only feeds a WebRTC stream into Web Audio while some media element is also playing it; this one is silent
      const keep = this._keep || (this._keep = new Audio()); keep.muted = true; keep.srcObject = source; keep.play().catch(() => {})
      node = ctx.createMediaStreamSource(source)
    }
    else { node = this._elNode && this._el === source ? this._elNode : (this._el = source, this._elNode = ctx.createMediaElementSource(source)); ended = new Promise((r) => source.addEventListener('ended', r, { once: true })) }
    // blocks of 43 to 64 ms at any rate: short enough to stay close to live, long enough that a busy page rarely misses one
    const proc = ctx.createScriptProcessor(ctx.sampleRate > 32000 ? 2048 : 1024, 1, 1), dl = ctx.createDelay(3); dl.delayTime.value = delay
    const sp = this.speaking = { ctx, motion, node, proc, dl, tPlay: Infinity, sent: 0 }; this.frames.clear(); this.stats = { drawn: 0, late: 0 }
    motion.onFrames = (f0, v) => { if (this.speaking !== sp) return; for (let i = 0; i < v.length / KM; i++) this.frames.set(f0 + i, v.slice(i * KM, (i + 1) * KM)) }
    proc.onaudioprocess = (e) => {
      const d = e.inputBuffer.getChannelData(0); e.outputBuffer.getChannelData(0).set(d)        // pass the sound through; it is heard `delay` later, in step with the lips
      if (sp.tPlay === Infinity) {
        // Chrome hands over each block 64 ms ahead of the audio clock, Firefox about 8 ms. Hold the sound back by the difference, so the lips have the same head start everywhere.
        const d = delay + Math.min(0.1, Math.max(0, 0.064 - (e.playbackTime - ctx.currentTime)))
        dl.delayTime.value = d; sp.tPlay = e.playbackTime + d                                  // sample 0 of the stream is heard at this audio-clock time
      }
      // The lip model counts time in samples; the listener hears by the audio clock. A busy page hands over slightly fewer samples than
      // the clock has run (a missed block, or a little lost at a time), and every later lip frame would then come late for the rest of
      // the stream. So whenever the count is more than 12 ms behind the clock, the model is given that much silence to catch up.
      const rate = ctx.sampleRate; if (sp.t0 === undefined) { sp.t0 = e.playbackTime; sp.fed = 0 }
      const lack = Math.round((e.playbackTime - sp.t0) * rate) - sp.fed
      if (lack > 0.012 * rate) { const z = new Float32Array(lack); motion.push(to16 ? to16.push(z) : z); sp.fed += lack; sp.caughtUp = (sp.caughtUp || 0) + lack / rate }
      sp.fed += d.length
      // loudness of this block, stamped with the time the listener hears it (head movement follows real speech, not an open stream)
      let ss = 0; for (let k = 0; k < d.length; k++) ss += d[k] * d[k]
      ;(sp.levels || (sp.levels = [])).push([sp.tPlay - sp.t0 + e.playbackTime, Math.sqrt(ss / d.length)]); if (sp.levels.length > 200) sp.levels.shift()
      motion.push(to16 ? to16.push(d) : d); sp.sent += d.length
    }
    node.connect(proc); proc.connect(dl); dl.connect(ctx.destination)
    if (source instanceof AudioBuffer) node.start(); else if (source.play) { try { await source.play() } catch (e) {} }
    if (seconds) ended = new Promise((r) => setTimeout(r, seconds * 1000))
    if (!ended) return
    await ended; await new Promise((r) => setTimeout(r, (delay + 0.4) * 1000)); if (this.speaking === sp) this.stop()
  }

  stop() {
    const sp = this.speaking; if (!sp) return
    this.speaking = null
    try { sp.proc.onaudioprocess = null; sp.node.disconnect(); sp.proc.disconnect(); sp.dl.disconnect(); if (sp.node.stop) sp.node.stop() } catch (e) {}
    if (!this.motionSrc) sp.motion.close()
  }

  destroy() {
    this.stop(); this.alive = false; if (this.g.worker) this.g.worker.terminate()
    try { clearInterval(this._countTimer); if (this._countBye) { this._countBye(); removeEventListener('pagehide', this._countBye) } } catch (e) {}
  }
}
