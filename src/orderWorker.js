// Works out the back-to-front draw order off the main thread, so a slow phone never stalls a frame on it.
// It is handed only the few arrays it needs (about 4 MB), not the whole avatar.
import { depthFace, depthFree, exactZ, sortBackToFront } from './order.js'
let I = null, zs, keys, counts
onmessage = (e) => {
  const m = e.data
  if (m.init) { I = m.init; const N = I.NF + I.NR; zs = new Float32Array(N); keys = new Uint16Array(N); counts = new Uint32Array(65536); postMessage({ ready: true }); return }
  const t = performance.now(), N = I.NF + I.NR, order = new Uint32Array(N)
  depthFace(zs, I.tid, I.bary, I.f_off, m.td, I.NF); depthFree(zs, I.r_pos, I.r_w, m.R, m.sc, m.twz, I.D, I.NF, I.NR); exactZ(zs, I.Bz, I.act, m.c2, I.NA, I.K)
  sortBackToFront(zs, keys, counts, order, N)
  postMessage({ order, seq: m.seq, ms: performance.now() - t }, [order.buffer])
}
