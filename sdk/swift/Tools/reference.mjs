#!/usr/bin/env node
// Reference pictures from the web renderer, for comparing with the native one.
//
//   node reference.mjs --avatar ~/repos/stork-live-avatars/a --frames frames.json --out web-out
//
// Serves this repository on a local port, opens headless Chrome, builds `GpuAvatar` (src/gpu.js, untouched) for the avatar,
// calls frame(bs, pose) with each entry of frames.json and saves the canvas as PNG.
//  - The mark: if the avatar file carries one (wm_pill_png, wm_bird_png, wm_meta), it is set exactly as StorkLive._init does, through
//    setWatermark(). frame() draws the mark by the clock; so that pictures can be compared, this script replaces `_wmDraw` ON ITS OWN
//    GpuAvatar OBJECT with a call to the real one at the frame's fixed time "t" (seconds since the mark appeared). src/gpu.js is not changed.
//  - Options are those of the shipping client ({ exactz: true }) minus the worker: the draw order is computed by the same
//    functions (src/order.js) on the page, so every frame is drawn with its own order instead of one that is a frame or two old.
//  - The canvas is read in the same task as the draw (and gpu.js asks for preserveDrawingBuffer anyway).
//
// playwright-core is not a dependency of this repository. Point PLAYWRIGHT_FROM at a folder that has it installed
// (default: /Users/coco/repos/cr-recon/). Chrome itself must be installed.
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import http from 'node:http'
import { createRequire } from 'node:module'
import { fileURLToPath } from 'node:url'

const here = path.dirname(fileURLToPath(import.meta.url)), repo = path.resolve(here, '../../..')
const arg = (name, dflt) => { const i = process.argv.indexOf('--' + name); return i > 0 ? process.argv[i + 1] : dflt }
const expand = (p) => path.resolve(p.replace(/^~(?=\/|$)/, os.homedir()))
if (!arg('avatar') || !arg('frames') || !arg('out')) { console.error('usage: node reference.mjs --avatar <pack without extension> --frames <frames.json> --out <dir> [--dump]'); process.exit(1) }
const avatar = expand(arg('avatar')), framesFile = expand(arg('frames')), out = expand(arg('out')), dump = process.argv.includes('--dump')
const frames = JSON.parse(fs.readFileSync(framesFile))
const { chromium } = createRequire(process.env.PLAYWRIGHT_FROM || '/Users/coco/repos/cr-recon/')('playwright-core')

// ---- a static server: the repository at /, the avatar's folder at /__avatar/
const types = { '.js': 'text/javascript', '.mjs': 'text/javascript', '.json': 'application/json', '.html': 'text/html', '.bin': 'application/octet-stream' }
const server = http.createServer((req, res) => {
  const url = decodeURIComponent(new URL(req.url, 'http://x').pathname)
  if (url === '/__harness.html') { res.writeHead(200, { 'content-type': 'text/html' }); return res.end('<!doctype html><meta charset="utf-8"><canvas id="c"></canvas>') }
  const root = url.startsWith('/__avatar/') ? path.dirname(avatar) : repo, rel = url.startsWith('/__avatar/') ? url.slice('/__avatar/'.length) : url.slice(1)
  const file = path.resolve(root, rel)
  if (!file.startsWith(root + path.sep) || !fs.existsSync(file) || !fs.statSync(file).isFile()) { res.writeHead(404); return res.end('not found') }
  res.writeHead(200, { 'content-type': types[path.extname(file)] || 'application/octet-stream' }); fs.createReadStream(file).pipe(res)
})
await new Promise((r) => server.listen(0, '127.0.0.1', r))
const origin = `http://127.0.0.1:${server.address().port}`

// ---- headless Chrome on the real graphics chip (ANGLE on Metal), started as a server so its process id is known and can be killed exactly
const bs = await chromium.launchServer({ channel: 'chrome', headless: true, args: ['--enable-gpu', '--ignore-gpu-blocklist', '--use-angle=metal'] })
const pid = bs.process().pid
console.log(`server ${origin} (node pid ${process.pid}), chrome pid ${pid}`)
let failed = null
try {
  const browser = await chromium.connect(bs.wsEndpoint())
  const page = await browser.newPage()
  page.on('console', (m) => { if (m.type() === 'error') console.error('page:', m.text()) })
  await page.goto(origin + '/__harness.html')
  const result = await page.evaluate(async ({ frames, name, dump }) => {
    const { loadPack } = await import('/src/pack.js'), { GpuAvatar } = await import('/src/gpu.js')
    const canvas = document.getElementById('c'); canvas.width = canvas.height = 512              // as StorkLive._init does
    const A = await loadPack('/__avatar/' + name)
    const wmData = A.wm_pill_png ? [A.wm_pill_png, A.wm_bird_png, A.wm_meta.slice()] : null
    const g = new GpuAvatar(canvas, A, { exactz: true })
    if (wmData) {
      const png = (v) => URL.createObjectURL(new Blob([v.slice()], { type: 'image/png' }))
      await g.setWatermark(png(wmData[0]), png(wmData[1]), wmData[2])
    }
    const realDraw = Object.getPrototypeOf(g)._wmDraw
    const b64 = (u8) => { let s = ''; for (let i = 0; i < u8.length; i += 32768) s += String.fromCharCode.apply(null, u8.subarray(i, i + 32768)); return btoa(s) }
    const pngs = [], dumps = []
    for (const f of frames) {
      if (g.wm && typeof f.t === 'number') { g.wm.state = ''; g._wmDraw = () => realDraw.call(g, f.t) } else delete g._wmDraw
      g.frame(new Float32Array(f.bs), new Float32Array(f.pose))
      pngs.push(canvas.toDataURL('image/png'))                                                    // same task as the draw
      if (dump) dumps.push({ order: b64(new Uint8Array(g.order.buffer)), td: b64(new Uint8Array(g.triData.buffer, 0, g.NT * 32 * 4)), ck: Array.from(g.ck), R: Array.from(g.R) })
    }
    return { pngs, dumps, gpu: g.gpu, watermark: !!g.wm, n: g.N, size: g.SIZE }
  }, { frames, name: path.basename(avatar), dump })
  fs.mkdirSync(out, { recursive: true })
  result.pngs.forEach((u, i) => {
    const name = frames[i].name || 'frame-' + String(i).padStart(3, '0')
    fs.writeFileSync(path.join(out, name + '.png'), Buffer.from(u.split(',')[1], 'base64'))
    if (dump) fs.writeFileSync(path.join(out, name + '.dump.json'), JSON.stringify(result.dumps[i]))
  })
  console.log(`web renderer: ${result.n} Gaussians, ${result.size}x${result.size}, mark ${result.watermark ? 'on' : 'none in this file'}, on ${result.gpu}`)
  console.log(`wrote ${result.pngs.length} PNG files to ${out}`)
  await browser.close()
} catch (e) { failed = e } finally {
  await bs.close().catch(() => {})
  try { process.kill(pid, 0); process.kill(pid, 'SIGKILL'); console.log(`chrome pid ${pid} had to be killed`) } catch (e) { console.log(`chrome pid ${pid} has exited`) }
  await new Promise((r) => server.close(r)); console.log('local server closed')
}
if (failed) { console.error(failed); process.exit(1) }
