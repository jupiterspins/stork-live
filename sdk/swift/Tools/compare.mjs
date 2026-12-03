#!/usr/bin/env node
// Compares two folders of PNG frames (native vs web) and reports PSNR per frame.
//
//   node compare.mjs <native dir> <web dir> [--min 35] [--diff <dir>]
//
// PSNR is over all pixels and the three colour channels, 8 bits: 10 * log10(255^2 / mean squared error).
// --min: exit with status 1 if any frame is below this many dB.  --diff: also write |a - b| x 16 as PNG files.
import fs from 'node:fs'
import path from 'node:path'
import { decodePNG, encodePNG } from './png.mjs'

const pos = [], opt = {}
for (let i = 2; i < process.argv.length; i++) { const a = process.argv[i]; if (a.startsWith('--')) opt[a.slice(2)] = process.argv[++i]; else pos.push(a) }
if (pos.length !== 2) { console.error('usage: node compare.mjs <native dir> <web dir> [--min 35] [--diff <dir>]'); process.exit(1) }
const [dirA, dirB] = pos, min = opt.min ? +opt.min : null
const names = fs.readdirSync(dirA).filter((f) => f.endsWith('.png') && fs.existsSync(path.join(dirB, f))).sort()
if (!names.length) { console.error('no PNG files with the same name in both folders'); process.exit(1) }
if (opt.diff) fs.mkdirSync(opt.diff, { recursive: true })

let worst = Infinity
console.log('frame              PSNR dB   mean |d|   max |d|   pixels off by >8   lit pixels')
for (const f of names) {
  const a = decodePNG(fs.readFileSync(path.join(dirA, f))), b = decodePNG(fs.readFileSync(path.join(dirB, f)))
  if (a.width !== b.width || a.height !== b.height) { console.log(`${f}: sizes differ (${a.width}x${a.height} vs ${b.width}x${b.height})`); worst = -Infinity; continue }
  let se = 0, sa = 0, mx = 0, off = 0, lit = 0; const n = a.rgb.length, diff = opt.diff ? new Uint8Array(n) : null
  for (let i = 0; i < n; i += 3) {
    let big = 0
    for (let c = 0; c < 3; c++) { const d = Math.abs(a.rgb[i + c] - b.rgb[i + c]); se += d * d; sa += d; if (d > mx) mx = d; if (d > big) big = d; if (diff) diff[i + c] = Math.min(255, d * 16) }
    if (big > 8) off++
    if (a.rgb[i] + a.rgb[i + 1] + a.rgb[i + 2] > 30) lit++
  }
  const psnr = se === 0 ? Infinity : 10 * Math.log10(255 * 255 / (se / n)); if (psnr < worst) worst = psnr
  console.log(`${f.replace(/\.png$/, '').padEnd(18)} ${(psnr === Infinity ? 'identical' : psnr.toFixed(2)).padStart(7)}   ${(sa / n).toFixed(4).padStart(8)}   ${String(mx).padStart(7)}   ${String(off).padStart(16)}   ${String(lit).padStart(10)}`)
  if (diff) fs.writeFileSync(path.join(opt.diff, f), encodePNG(a.width, a.height, diff))
}
console.log(`worst frame: ${worst === Infinity ? 'identical' : worst.toFixed(2) + ' dB'}${min !== null ? ` (bar: ${min} dB)` : ''}`)
if (min !== null && worst < min) process.exit(1)
