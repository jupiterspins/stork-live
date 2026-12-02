// Draw order (back to front). Shared by the page and by the background worker.
// Hot loops live in their own small functions: phone JavaScript engines do not fully optimise one very large function.
export function depthFace(zs, tid, bary, foff, td, NF) {
  for (let i = 0; i < NF; i++) { const o = tid[i] * 32, i3 = i * 3; zs[i] = bary[i3] * td[o + 2] + bary[i3 + 1] * td[o + 6] + bary[i3 + 2] * td[o + 10] + td[o + 14] * foff[i3] + td[o + 18] * foff[i3 + 1] + td[o + 22] * foff[i3 + 2] }
}
export function depthFree(zs, rp, rw, R, sc, twz, D, NF, NR) {
  const r6 = R[6], r7 = R[7], r8 = R[8]
  for (let j = 0; j < NR; j++) { const j3 = j * 3, z0 = rp[j3 + 2], w = rw[j]; zs[NF + j] = w * (sc * (r6 * rp[j3] + r7 * rp[j3 + 1] + r8 * (z0 - D)) + twz + D) + (1 - w) * z0 }
}
// Bz holds only each moving Gaussian's depth offsets: one signed byte per blend set
export function exactZ(zs, Bz, act, c2, NA, K) {
  for (let n = 0; n < NA; n++) { let s = 0; const b = n * K; for (let k = 0; k < K; k++) s += c2[k] * Bz[b + k]; zs[act[n]] += 6 * Math.tanh(s) }
}
export function sortBackToFront(zs, keys, counts, order, N) {
  let zmin = Infinity, zmax = -Infinity; for (let i = 0; i < N; i++) { const z = zs[i]; if (z < zmin) zmin = z; if (z > zmax) zmax = z }
  const kk = 65535 / Math.max(zmax - zmin, 1e-6); counts.fill(0)
  for (let i = 0; i < N; i++) { const key = 65535 - ((zs[i] - zmin) * kk | 0); keys[i] = key; counts[key]++ }
  let acc = 0; for (let j = 0; j < 65536; j++) { const n = counts[j]; counts[j] = acc; acc += n }
  for (let i = 0; i < N; i++) order[counts[keys[i]]++] = i
}

