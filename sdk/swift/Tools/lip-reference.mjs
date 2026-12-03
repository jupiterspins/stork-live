#!/usr/bin/env node
// The lip model's reference track: runs the web client's model (src/local-motion.js, untouched) over a 16 kHz WAV file fed in pieces,
// and dumps every output frame. With --compare it also reports how far another track (the Swift model's) is from it.
//
//   node lip-reference.mjs [--wav ../../../examples/sample.wav] [--chunk 1024] [--out js-track.json] [--compare swift-track.json]
//
// "raw" is the network alone (`Student`); "gated" is with the silence gate, as the client uses it (`LocalMotion`, rest mouth from assets/idle).
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const here = path.dirname(fileURLToPath(import.meta.url)), repo = path.resolve(here, '../../..')
const arg = (name, dflt) => { const i = process.argv.indexOf('--' + name); return i > 0 ? process.argv[i + 1] : dflt }
const expand = (p) => path.resolve(p.replace(/^~(?=\/|$)/, os.homedir()))
const wavFile = expand(arg('wav', path.join(repo, 'examples/sample.wav'))), chunk = +arg('chunk', 1024)
const { Student, LocalMotion } = await import(pathToFileURL(path.join(repo, 'src/local-motion.js')).href)

// the packs here hold plain float32 arrays only
function plain(base) {
  const man = JSON.parse(fs.readFileSync(base + '.json')), bin = fs.readFileSync(base + '.bin'), out = {}
  for (const [k, m] of Object.entries(man)) { if (k.startsWith('__')) continue; if (m.dtype !== 'float32') throw new Error(k + ' is not float32'); const n = m.shape.reduce((a, b) => a * b, 1); out[k] = new Float32Array(bin.buffer.slice(bin.byteOffset + m.offset, bin.byteOffset + m.offset + n * 4)) }
  return out
}
// 16-bit PCM WAV -> floats as Web Audio hands them over (value / 32768), channels averaged. The data chunk is looked for, not assumed at byte 44.
function readWav(file) {
  const d = fs.readFileSync(file); if (d.toString('latin1', 0, 4) !== 'RIFF' || d.toString('latin1', 8, 12) !== 'WAVE') throw new Error('not a WAV file')
  let p = 12, fmt = null
  while (p + 8 <= d.length) {
    const id = d.toString('latin1', p, p + 4), n = d.readUInt32LE(p + 4), body = p + 8
    if (id === 'fmt ') fmt = { format: d.readUInt16LE(body), channels: d.readUInt16LE(body + 2), rate: d.readUInt32LE(body + 4), bits: d.readUInt16LE(body + 14) }
    else if (id === 'data') {
      if (!fmt || fmt.format !== 1 || fmt.bits !== 16) throw new Error('WAV must be 16-bit PCM')
      const frames = Math.floor(Math.min(n, d.length - body) / (2 * fmt.channels)), pcm = new Float32Array(frames)
      for (let i = 0; i < frames; i++) { let s = 0; for (let c = 0; c < fmt.channels; c++) s += d.readInt16LE(body + (i * fmt.channels + c) * 2) / 32768; pcm[i] = s / fmt.channels }
      return { pcm, rate: fmt.rate }
    }
    p = body + n + (n & 1)
  }
  throw new Error('no data chunk')
}

const wav = readWav(wavFile); if (wav.rate !== 16000) throw new Error('the lip model takes 16 kHz sound')
const P = plain(path.join(repo, 'assets/motion')), rest = plain(path.join(repo, 'assets/idle')).rest
const pieces = []; for (let o = 0; o < wav.pcm.length; o += chunk) pieces.push(wav.pcm.subarray(o, Math.min(o + chunk, wav.pcm.length)))

const net = new Student(P), raw = []
for (const p of pieces) for (const [f, y] of net.push(p)) raw.push({ f, y: Array.from(y) })

const lm = new LocalMotion('unused', { rest: rest.slice() }); lm.net = new Student(P)      // open() would fetch the weights; they are already here
await lm.open()
const gated = []; lm.onFrames = (f0, v) => { for (let i = 0; i < v.length / 16; i++) gated.push({ f: f0 + i, y: Array.from(v.subarray(i * 16, i * 16 + 16)) }) }
for (const p of pieces) lm.push(p.slice())

const track = { samples: wav.pcm.length, chunk, lookAhead: net.LA, delay: (net.LA * 40 + 75 + 60) / 1000, raw, gated }
if (arg('out')) fs.writeFileSync(expand(arg('out')), JSON.stringify(track))
console.log(`JavaScript model: ${raw.length} frames from ${(wav.pcm.length / 16000).toFixed(2)} s of speech in pieces of ${chunk}; look-ahead ${net.LA} frames`)

if (arg('compare')) {
  const other = JSON.parse(fs.readFileSync(expand(arg('compare')))); let bad = false
  for (const kind of ['raw', 'gated']) {
    const a = track[kind], b = other[kind]; let mx = 0, at = '', sum = 0, n = 0, range = 0
    if (a.length !== b.length) { console.log(`${kind}: frame counts differ (${a.length} vs ${b.length})`); bad = true; continue }
    for (let i = 0; i < a.length; i++) { if (a[i].f !== b[i].f) { console.log(`${kind}: frame numbers differ at ${i}`); bad = true; break }
      for (let j = 0; j < 16; j++) { const d = Math.abs(a[i].y[j] - b[i].y[j]); sum += d; n++; range = Math.max(range, Math.abs(a[i].y[j])); if (d > mx) { mx = d; at = `frame ${a[i].f}, control ${j}` } } }
    console.log(`${kind}: ${a.length} frames x 16 controls; largest absolute difference ${mx.toExponential(3)} (${at}); mean ${(sum / n).toExponential(3)}; largest control value ${range.toFixed(2)}`)
    if (!(mx <= 1e-3)) bad = true
  }
  console.log(bad ? 'over the 1e-3 target' : 'within the 1e-3 target'); if (bad) process.exit(1)
}
