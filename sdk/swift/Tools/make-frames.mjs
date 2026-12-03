#!/usr/bin/env node
// Builds the test frames for the native/web comparison from real data: the idle assets and the avatar's own mesh.
//
//   node make-frames.mjs --avatar ~/repos/stork-live-avatars/a [--idle ../../../assets/idle] [--out frames.json]
//
// Frames (each is { name, bs, pose }; bs = 16 mouth controls + 3 eye controls, as src/stork-live.js builds it):
//   rest        the resting mouth and open eyes, head pose all zeros
//   open-mouth  rest with the first mouth control moved to the end of its range that parts the lips
//   head-turn   rest with the row of idle.head that has the largest rotation
//   blink-turn  eyes closed, mouth open, another strongly turned head row (covers the eye controls)
//   mark-*      the resting face at fixed moments of the mark's 26 s round: fading in with the bird large (0.25 s), mid-flight (0.9 s),
//               taking off (22.7 s), away (24.5 s). The four frames above are at 10 s, the bird at rest on the lockup.
// "t" is the mark's clock in seconds; it only matters for avatar files that carry the mark (the free library faces).
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import { fileURLToPath } from 'node:url'

const here = path.dirname(fileURLToPath(import.meta.url))
const arg = (name, dflt) => { const i = process.argv.indexOf('--' + name); return i > 0 ? process.argv[i + 1] : dflt }
const expand = (p) => path.resolve(p.replace(/^~(?=\/|$)/, os.homedir()))
const avatar = expand(arg('avatar', '') || (console.error('--avatar is required'), process.exit(1)))
const idleBase = expand(arg('idle', path.join(here, '../../../assets/idle')))
const out = expand(arg('out', 'frames.json'))

// the plain (not compacted) arrays of a pack, which is all this script needs
function plain(base) {
  const man = JSON.parse(fs.readFileSync(base + '.json')), bin = fs.readFileSync(base + '.bin')
  const T = { float32: Float32Array, int32: Int32Array }
  const get = (k) => { const m = man[k]; if (!m) return null; if (!T[m.dtype] || m.q16 || m.bary2 || m.as || m.attrs) throw new Error(k + ' is not a plain array'); const n = m.shape.reduce((a, b) => a * b, 1); return new T[m.dtype](bin.buffer.slice(bin.byteOffset + m.offset, bin.byteOffset + m.offset + n * 4)) }
  return { man, get }
}
const I = plain(idleBase), A = plain(avatar)
// as in StorkLive._init: an avatar other than the first presenter carries its own rest and eye numbers
const rest = A.get('rt_rest') || I.get('rest'), eyeOpen = A.get('rt_eye_open') || I.get('eye_open'), eyeClosed = A.get('rt_eye_closed') || I.get('eye_closed')
const head = I.get('head'), nHead = I.man.head.shape[0]
const KM = A.man.rig_Bm.shape[0], KE = A.man.rig_Be.shape[0]
if (rest.length !== KM || eyeOpen.length !== KE) throw new Error('idle assets do not fit this avatar')

// How far apart the inner lips are for a given set of mouth controls (mesh points 13 and 14 of the 478-point face mesh), in world units.
const mean = A.get('rig_mean'), lower = A.get('rig_lower'), Bm = A.get('rig_Bm'), std = A.get('rig_std')
function lipGap(m) {
  const pos = (v) => { const i = lower.indexOf(v), p = [mean[v * 3], mean[v * 3 + 1], mean[v * 3 + 2]]; if (i >= 0) for (let k = 0; k < KM; k++) { const w = m[k] * std[k], b = (k * lower.length + i) * 3; p[0] += w * Bm[b]; p[1] += w * Bm[b + 1]; p[2] += w * Bm[b + 2] } return p }
  const a = pos(13), b = pos(14); return Math.hypot(a[0] - b[0], a[1] - b[1], a[2] - b[2])
}
// The controls are standardised (the renderer multiplies each by its standard deviation, rig_std), so +-2.5 is the edge of what the data covers.
const RANGE = 2.5
const tryOpen = (v) => { const m = rest.slice(); m[0] = v; return lipGap(m) }
const openValue = tryOpen(-RANGE) > tryOpen(RANGE) ? -RANGE : RANGE
const mouthOpen = rest.slice(); mouthOpen[0] = openValue

const angle = (i) => Math.hypot(head[i * 7], head[i * 7 + 1], head[i * 7 + 2]) / 5        // radians, as gpu.js reads the pose
const rows = Array.from({ length: nHead }, (_, i) => i).sort((a, b) => angle(b) - angle(a))
const turn = rows[0]
// a second strongly turned row, rotating about a different axis than the first
const axisDot = (i, j) => (head[i * 7] * head[j * 7] + head[i * 7 + 1] * head[j * 7 + 1] + head[i * 7 + 2] * head[j * 7 + 2]) / (25 * angle(i) * angle(j))
const turn2 = rows.slice(0, Math.floor(nHead / 4)).sort((a, b) => axisDot(turn, a) - axisDot(turn, b))[0]
const pose = (i) => Array.from(head.subarray(i * 7, i * 7 + 7))

const bs = (m, e) => [...m, ...e]
const zero = [0, 0, 0, 0, 0, 0, 0]
const frames = [
  { name: 'rest', bs: bs(rest, eyeOpen), pose: zero, t: 10 },
  { name: 'open-mouth', bs: bs(mouthOpen, eyeOpen), pose: zero, t: 10 },
  { name: 'head-turn', bs: bs(rest, eyeOpen), pose: pose(turn), t: 10 },
  { name: 'blink-turn', bs: bs(mouthOpen, eyeClosed), pose: pose(turn2), t: 10 },
  { name: 'mark-00.25-fade-in', bs: bs(rest, eyeOpen), pose: zero, t: 0.25 },
  { name: 'mark-00.90-flying-in', bs: bs(rest, eyeOpen), pose: zero, t: 0.9 },
  { name: 'mark-22.70-taking-off', bs: bs(rest, eyeOpen), pose: zero, t: 22.7 },
  { name: 'mark-24.50-away', bs: bs(rest, eyeOpen), pose: zero, t: 24.5 },
]
fs.writeFileSync(out, JSON.stringify(frames, null, 1))
console.log(`wrote ${out}`)
console.log(`  rest mouth control 0 = ${rest[0].toFixed(3)} (lip gap ${lipGap(rest).toFixed(2)}); open value ${openValue} (lip gap ${tryOpen(openValue).toFixed(2)}; the other end gives ${tryOpen(-openValue).toFixed(2)})`)
console.log(`  head-turn: idle.head row ${turn}, ${(angle(turn) * 180 / Math.PI).toFixed(1)} degrees; blink-turn: row ${turn2}, ${(angle(turn2) * 180 / Math.PI).toFixed(1)} degrees`)
