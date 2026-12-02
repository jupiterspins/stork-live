// Stork Live: mouth motion computed in this page, with no server.
// A small network (two strided convolutions + two GRU layers) turns 16 kHz speech into the 16 mouth controls, 25 times a second.
// Everything here is plain arithmetic on typed arrays: no WebAssembly, no ML runtime.
import { loadPack } from './pack.js'

const NFFT = 512, WIN = 400, HOP = 160, NMEL = 80, KM = 16

function fftReal(re, im) {   // in-place radix-2 FFT, length 512
  const n = re.length
  for (let i = 1, j = 0; i < n; i++) { let bit = n >> 1; for (; j & bit; bit >>= 1) j ^= bit; j ^= bit; if (i < j) { const t = re[i]; re[i] = re[j]; re[j] = t; const u = im[i]; im[i] = im[j]; im[j] = u } }
  for (let len = 2; len <= n; len <<= 1) {
    const ang = -2 * Math.PI / len, wr = Math.cos(ang), wi = Math.sin(ang)
    for (let i = 0; i < n; i += len) { let cr = 1, ci = 0
      for (let k = 0; k < len / 2; k++) { const a = i + k, b = a + len / 2, xr = re[b] * cr - im[b] * ci, xi = re[b] * ci + im[b] * cr; re[b] = re[a] - xr; im[b] = im[a] - xi; re[a] += xr; im[a] += xi; const t = cr * wr - ci * wi; ci = cr * wi + ci * wr; cr = t } }
  }
}
const sigmoid = (x) => 1 / (1 + Math.exp(-x)), silu = (x) => x / (1 + Math.exp(-x))

/** The network itself. push(pcm) returns [[videoFrameIndex, Float32Array(16)], …] for every frame that became computable. */
export class Student {
  constructor(P) {
    this.P = P; this.LA = P.meta[0]; this.H = P.meta[1]
    this.hann = new Float32Array(WIN); for (let i = 0; i < WIN; i++) this.hann[i] = 0.5 - 0.5 * Math.cos(2 * Math.PI * i / WIN)
    // sparse mel filters: for each band, the first bin and its weights
    this.fbStart = new Int32Array(NMEL); this.fbW = []
    for (let m = 0; m < NMEL; m++) { let a = -1, b = -1; for (let k = 0; k < 257; k++) if (P.fb[m * 257 + k] > 0) { if (a < 0) a = k; b = k } this.fbStart[m] = Math.max(a, 0); this.fbW.push(a < 0 ? new Float32Array(0) : P.fb.slice(m * 257 + a, m * 257 + b + 1)) }
    this.re = new Float32Array(NFFT); this.im = new Float32Array(NFFT)
    this.reset()
  }
  reset() {
    this.buf = new Float32Array(0); this.base = 0   // samples not yet fully consumed; base = stream index of buf[0]
    this.mel = []; this.melBase = 0; this.nMel = 0  // normalised mel frames still needed by conv1
    this.c1 = []; this.c1Base = 0; this.nC1 = 0; this.nOut = 0
    this.h1 = new Float32Array(this.H); this.h2 = new Float32Array(this.H)
  }
  _mel(off) {   // one normalised log-mel frame from buf[off .. off+400)
    const { re, im, hann, buf, P } = this; re.fill(0); im.fill(0); for (let i = 0; i < WIN; i++) re[i] = buf[off + i] * hann[i]
    fftReal(re, im); const out = new Float32Array(NMEL)
    for (let m = 0; m < NMEL; m++) { const w = this.fbW[m], s0 = this.fbStart[m]; let s = 0; for (let k = 0; k < w.length; k++) { const b = s0 + k; s += w[k] * (re[b] * re[b] + im[b] * im[b]) } out[m] = (Math.log(Math.max(s, 1e-5)) - P.mmu[m]) / P.msd[m] }
    return out
  }
  _conv(frames, W, b, cin, cout) {   // kernel 4 over 4 queued frames -> one output frame, SiLU
    const out = new Float32Array(cout)
    for (let o = 0; o < cout; o++) { let s = b[o]; const wo = o * cin * 4; for (let c = 0; c < cin; c++) { const wc = wo + c * 4; s += W[wc] * frames[0][c] + W[wc + 1] * frames[1][c] + W[wc + 2] * frames[2][c] + W[wc + 3] * frames[3][c] } out[o] = silu(s) }
    return out
  }
  _gru(x, h, Wi, Wh, bi, bh, nin) {   // PyTorch gate order: reset, update, new
    const H = this.H, gi = new Float32Array(3 * H), gh = new Float32Array(3 * H)
    for (let r = 0; r < 3 * H; r++) { let a = bi[r], wi = r * nin; for (let c = 0; c < nin; c++) a += Wi[wi + c] * x[c]; gi[r] = a; let d = bh[r], wh = r * H; for (let c = 0; c < H; c++) d += Wh[wh + c] * h[c]; gh[r] = d }
    for (let j = 0; j < H; j++) { const r = sigmoid(gi[j] + gh[j]), z = sigmoid(gi[H + j] + gh[H + j]), n = Math.tanh(gi[2 * H + j] + r * gh[2 * H + j]); h[j] = (1 - z) * n + z * h[j] }
  }
  push(pcm) {
    const P = this.P, nb = new Float32Array(this.buf.length + pcm.length); nb.set(this.buf); nb.set(pcm, this.buf.length); this.buf = nb; const res = []
    while (this.nMel * HOP + WIN <= this.base + this.buf.length) { this.mel.push(this._mel(this.nMel * HOP - this.base)); this.nMel++ }   // mel frame t = samples [160 t, 160 t + 400)
    while (this.nC1 * 2 + 4 <= this.nMel) { const i = this.nC1 * 2 - this.melBase; this.c1.push(this._conv(this.mel.slice(i, i + 4), P.c1w, P.c1b, NMEL, 128)); this.nC1++ }   // conv1 j = mel 2j .. 2j+3
    let d = this.nC1 * 2 - this.melBase; if (d > 0) { this.mel.splice(0, d); this.melBase += d }
    while (this.nOut * 2 + 4 <= this.nC1) {                                                                                               // conv2 f = conv1 2f .. 2f+3
      const i = this.nOut * 2 - this.c1Base, x = this._conv(this.c1.slice(i, i + 4), P.c2w, P.c2b, 128, 192)
      this._gru(x, this.h1, P.g0wi, P.g0wh, P.g0bi, P.g0bh, 192); this._gru(this.h1, this.h2, P.g1wi, P.g1wh, P.g1bi, P.g1bh, this.H)
      const y = new Float32Array(KM); for (let o = 0; o < KM; o++) { let s = P.ob[o]; const wo = o * this.H; for (let c = 0; c < this.H; c++) s += P.ow[wo + c] * this.h2[c]; y[o] = P.ymu[o] + P.gain[o] * s * P.ysd[o] }
      const frame = this.nOut - this.LA; if (frame >= 0) res.push([frame, y]); this.nOut++   // network row f is video frame f - LA
    }
    d = this.nOut * 2 - this.c1Base; if (d > 0) { this.c1.splice(0, d); this.c1Base += d }
    const keep = Math.max(0, this.nMel * HOP - this.base); if (keep > 0) { this.buf = this.buf.slice(keep); this.base += keep }
    return res
  }
}

/** A motion source for StorkLive.mount({ motion: new LocalMotion(url) }): same interface as the server one, nothing leaves the device. */
export class LocalMotion {
  constructor(url, { rest } = {}) { this.url = url; this.rest = rest || null; this.onFrames = null; this.net = null; this.delay = 0.3 }
  async open() {
    if (!this.net) { this.net = new Student(await loadPack(this.url)); this.delay = (this.net.LA * 40 + 75 + 60) / 1000 } else this.net.reset()
    this.rms = []; this.acc = new Float32Array(0); this.gate = 0
  }
  push(pcm) {
    // loudness per 40 ms frame, for the silence gate (same rule as the server: speech within 2 frames back / 3 ahead opens it at once)
    const a = new Float32Array(this.acc.length + pcm.length); a.set(this.acc); a.set(pcm, this.acc.length); let o = 0
    for (; o + 640 <= a.length; o += 640) { let s = 0; for (let i = 0; i < 640; i++) s += a[o + i] * a[o + i]; this.rms.push(Math.sqrt(s / 640)) } this.acc = a.slice(o)
    const out = this.net.push(pcm); if (!out.length || !this.onFrames) return
    const v = new Float32Array(out.length * KM)
    out.forEach(([f, y], i) => {
      if (this.rest) { let loud = 0; for (let k = Math.max(0, f - 2); k < Math.min(this.rms.length, f + 4); k++) loud = Math.max(loud, this.rms[k]); const tgt = loud > 0.012 ? 1 : 0; this.gate = tgt > this.gate ? tgt : Math.max(0, this.gate - 0.17); for (let j = 0; j < KM; j++) y[j] = this.rest[j] + this.gate * (y[j] - this.rest[j]) }
      v.set(y, i * KM)
    })
    this.onFrames(out[0][0], v)
  }
  close() {}
}
