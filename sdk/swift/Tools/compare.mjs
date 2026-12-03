#!/usr/bin/env node
// Compares two folders of PNG frames (native vs web) and reports PSNR per frame.
//
//   node compare.mjs <native dir> <web dir> [--min 35] [--diff <dir>]
//
// PSNR is over all pixels and the three colour channels, 8 bits: 10 * log10(255^2 / mean squared error).
// "worst block" is the lowest PSNR of any 32x32 block: a small thing drawn wrongly (the mark's bird, say) shows there, not in the whole-picture number.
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
console.log('frame                     PSNR dB   worst block dB   max |d|   pixels off by >8   lit pixels')
for (const f of names) {
  const a = decodePNG(fs.readFileSync(path.join(dirA, f))), b = decodePNG(fs.readFileSync(path.join(dirB, f)))
  if (a.width !== b.width || a.height !== b.height) { console.log(`${f}: sizes differ (${a.width}x${a.height} vs ${b.width}x${b.height})`); worst = -Infinity; continue }
  let se = 0, mx = 0, off = 0, lit = 0; const n = a.rgb.length, diff = opt.diff ? new Uint8Array(n) : null
  const BL = 32, bw = Math.ceil(a.width / BL), blocks = new Float64Array(bw * Math.ceil(a.height / BL)), counts = new Float64Array(blocks.length)
  for (let i = 0; i < n; i += 3) {
    let big = 0; const pxi = i / 3, blk = Math.floor(Math.floor(pxi / a.width) / BL) * bw + Math.floor((pxi % a.width) / BL); counts[blk] += 3
    for (let c = 0; c < 3; c++) { const d = Math.abs(a.rgb[i + c] - b.rgb[i + c]); se += d * d; blocks[blk] += d * d; if (d > mx) mx = d; if (d > big) big = d; if (diff) diff[i + c] = Math.min(255, d * 16) }
    if (big > 8) off++
    if (a.rgb[i] + a.rgb[i + 1] + a.rgb[i + 2] > 30) lit++
  }
  const db = (mse) => mse === 0 ? Infinity : 10 * Math.log10(255 * 255 / mse), show = (v) => (v === Infinity ? 'identical' : v.toFixed(2))
  const psnr = db(se / n); if (psnr < worst) worst = psnr
  let wb = Infinity; for (let k = 0; k < blocks.length; k++) wb = Math.min(wb, db(blocks[k] / counts[k]))
  console.log(`${f.replace(/\.png$/, '').padEnd(25)} ${show(psnr).padStart(7)}   ${show(wb).padStart(14)}   ${String(mx).padStart(7)}   ${String(off).padStart(16)}   ${String(lit).padStart(10)}`)
  if (diff) fs.writeFileSync(path.join(opt.diff, f), encodePNG(a.width, a.height, diff))
}
console.log(`worst frame: ${worst === Infinity ? 'identical' : worst.toFixed(2) + ' dB'}${min !== null ? ` (bar: ${min} dB)` : ''}`)
if (min !== null && worst < min) process.exit(1)
