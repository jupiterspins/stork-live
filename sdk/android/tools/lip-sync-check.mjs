#!/usr/bin/env node
// Checks what the phone had on screen while speaking against the JavaScript model's track.
//   node tools/lip-sync-check.mjs <lip-log.json from the demo's live test> [reference track, default the unit test's]
// lip-log.json rows: [ms since speak(), speech frame number (-1: none), 16 mouth controls drawn]. For every row with a frame number the controls
// must be the reference track's for that frame (after the first frames, while the mouth eases from rest: blend +0.34 per frame, as on the web).
// Also reports when each frame was on screen relative to when it was due: frame f is due when the listener hears (f - 1) / 25 s of the stream.
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
const here = path.dirname(fileURLToPath(import.meta.url))
const log = JSON.parse(fs.readFileSync(process.argv[2]))
const ref = JSON.parse(fs.readFileSync(process.argv[3] || path.join(here, '../storklive/src/test/resources/lip-reference-sample-1024.json'))).gated
const byF = new Map(ref.map((r) => [r.f, r.y]))
const rows = log.filter((r) => r[1] >= 0)
let worst = 0, n = 0, steady = 0, first = null, seen = new Set(), outOfOrder = 0, prev = -1
for (const [ms, f, bs] of rows) {
  if (first === null) first = { ms, f }
  if (f < prev) outOfOrder++; prev = f; seen.add(f)
  const y = byF.get(f); if (!y) continue
  n++
  if (n > 4) { steady++; for (let j = 0; j < 16; j++) worst = Math.max(worst, Math.abs(bs[j] - y[j])) }     // blend reaches 1 on the third speech frame
}
const lastRow = rows[rows.length - 1]
// the sampler sees a frame within 10 ms of its being drawn; slope of (time on screen) against (frame number) should be 40 ms per frame
const xs = rows.map((r) => r[1]), ys = rows.map((r) => r[0]), mx = xs.reduce((a, b) => a + b, 0) / xs.length, my = ys.reduce((a, b) => a + b, 0) / ys.length
const slope = xs.reduce((a, x, i) => a + (x - mx) * (ys[i] - my), 0) / xs.reduce((a, x) => a + (x - mx) * (x - mx), 0)
const resid = rows.map((r) => r[0] - (my + slope * (r[1] - mx))), rmax = Math.max(...resid.map(Math.abs))
console.log(`${rows.length} pictures drawn with a speech frame; ${seen.size} different frames of ${ref.length} (frames ${first.f} to ${lastRow[1]}); out of order: ${outOfOrder}`)
console.log(`controls on screen vs the JavaScript track for the same frame: largest difference ${worst.toExponential(2)} over ${steady} pictures`)
console.log(`first speech frame on screen ${first.ms.toFixed(0)} ms after speak(); pace ${slope.toFixed(2)} ms per frame (40 expected); largest departure from an even pace ${rmax.toFixed(0)} ms`)
const open = rows.filter((r) => r[2][0] < -0.5).length
console.log(`pictures with the mouth clearly open (control 0 below -0.5; rest is ${ref[70].y[0] > 1 ? '1.15' : '?'}): ${open}`)
if (worst > 1e-3 || outOfOrder) process.exit(1)
