// Brings sound at any sample rate to the 16 kHz the lip model hears, piece by piece as it arrives.
// Only the model gets this copy: the voice itself is played at its own rate, so nothing above 8 kHz is lost to the listener.
const PHASES = 32

export class To16k {
  constructor(rate, taps, cut) {
    this.step = rate / 16000; this.pos = 0
    // A windowed-sinc low-pass, sampled at 33 positions between two source samples. It keeps everything up to just under 8 kHz,
    // which the model uses, and removes what would fold back. About 8 ms long at every source rate, so its edge is as sharp at 48 kHz as at 24 kHz.
    const N = this.N = taps || 2 * Math.round(rate * 0.004), fc = Math.min(0.5, (cut || 7900) / rate), rows = this.rows = []
    for (let ph = 0; ph <= PHASES; ph++) {
      const h = new Float32Array(N + 1), d = ph / PHASES; let sum = 0
      for (let k = 0; k <= N; k++) {
        const x = k - N / 2 - d, u = (k - d) / N, w = u < 0 || u > 1 ? 0 : 0.42 - 0.5 * Math.cos(2 * Math.PI * u) + 0.08 * Math.cos(4 * Math.PI * u)
        h[k] = (Math.abs(x) < 1e-9 ? 2 * fc : Math.sin(2 * Math.PI * fc * x) / (Math.PI * x)) * w; sum += h[k]
      }
      for (let k = 0; k <= N; k++) h[k] /= sum
      rows.push(h)
    }
    this.tail = new Float32Array(N / 2)   // half a filter of silence first, so each 16 kHz sample is centred on its own moment in the source (no shift in time)
  }

  /** x: Float32Array at the source rate. Returns the 16 kHz samples that became computable. */
  push(x) {
    const N = this.N, rows = this.rows, buf = new Float32Array(this.tail.length + x.length); buf.set(this.tail); buf.set(x, this.tail.length)
    const out = new Float32Array(Math.max(0, Math.ceil((buf.length - N - 1 - this.pos) / this.step) + 1)); let n = 0, p = this.pos
    while (Math.floor(p) + 1 + N < buf.length) {
      const i = Math.floor(p), q = (p - i) * PHASES, a = Math.floor(q), t = q - a, h0 = rows[a], h1 = rows[a + 1]; let y0 = 0, y1 = 0
      for (let k = 0; k <= N; k++) { const v = buf[i + k]; y0 += v * h0[k]; y1 += v * h1[k] }
      out[n++] = y0 + (y1 - y0) * t; p += this.step
    }
    const keep = Math.floor(p); this.tail = buf.slice(keep); this.pos = p - keep
    return n === out.length ? out : out.subarray(0, n)
  }
}
