// Loads a Stork Live data pack (a .json index + a .bin blob) and unpacks the compact number formats.
export const FORMAT_VERSION = 1
export async function loadPack(base) {
  const man = await (await fetch(base + '.json')).json()
  const buf = await (await fetch(base + '.bin')).arrayBuffer()
  const T = { float32: Float32Array, int32: Int32Array, int8: Int8Array, uint8: Uint8Array, uint16: Uint16Array }
  const out = { __bytes: buf.byteLength, __shape: {} }
  // Avatar files say which format they are. Version 1 is frozen: a later client will always read a version-1 file.
  const fmt = man.__format; if (fmt && fmt.version > FORMAT_VERSION) throw new Error(`this avatar file is format version ${fmt.version}; this client reads up to ${FORMAT_VERSION}. Update stork-live.`)
  out.__format = fmt || null
  for (const [k, m] of Object.entries(man)) {
    if (k.startsWith('__')) continue
    const n = m.shape.reduce((a, b) => a * b, 1); let a = new T[m.dtype](buf, m.offset, n); let shape = m.shape
    if (m.q16) {            // 16-bit numbers with a per-column range -> floats
      const cols = n / m.shape[0], f = new Float32Array(n), lo = m.q16.lo, sc = m.q16.scale
      for (let i = 0; i < n; i++) { const c = i % cols; f[i] = lo[c] + a[i] * sc[c] } a = f
    } else if (m.bary2) {   // two barycentric weights stored, the third is what is left
      const r = m.shape[0], f = new Float32Array(r * 3); for (let i = 0; i < r; i++) { const u = a[i * 2] / 65535, v = a[i * 2 + 1] / 65535; f[i * 3] = u; f[i * 3 + 1] = v; f[i * 3 + 2] = 1 - u - v } a = f; shape = [r, 3]
    } else if (m.as === 'int32') { a = Int32Array.from(a)
    } else if (m.attrs) {   // offsets stored for some attributes only -> the full 14 the renderer indexes, zeros elsewhere
      const [NA, K, C] = m.shape, f = new Int8Array(NA * K * 14); for (let i = 0; i < NA * K; i++) for (let c = 0; c < C; c++) f[i * 14 + m.attrs[c]] = a[i * C + c]; a = f; shape = [NA, K, 14]
    }
    out[k] = a; out.__shape[k] = shape
  }
  return out
}
