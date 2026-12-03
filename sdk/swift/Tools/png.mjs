// A small PNG reader and writer (8-bit grey, RGB or RGBA, not interlaced), so the parity tools need nothing but Node.
import zlib from 'node:zlib'

const crcTable = new Uint32Array(256).map((_, n) => { let c = n; for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; return c >>> 0 })
const crc = (buf) => { let c = 0xffffffff; for (let i = 0; i < buf.length; i++) c = crcTable[(c ^ buf[i]) & 255] ^ (c >>> 8); return (c ^ 0xffffffff) >>> 0 }

/** -> { width, height, rgb: Uint8Array(width * height * 3) }, top row first. Alpha, if any, is dropped. */
export function decodePNG(file) {
  if (file.readUInt32BE(0) !== 0x89504e47) throw new Error('not a PNG file')
  let p = 8, width = 0, height = 0, depth = 0, type = 0, interlace = 0; const idat = []
  while (p < file.length) {
    const len = file.readUInt32BE(p), name = file.toString('latin1', p + 4, p + 8), data = file.subarray(p + 8, p + 8 + len); p += 12 + len
    if (name === 'IHDR') { width = data.readUInt32BE(0); height = data.readUInt32BE(4); depth = data[8]; type = data[9]; interlace = data[12] }
    else if (name === 'IDAT') idat.push(data)
    else if (name === 'IEND') break
  }
  const ch = { 0: 1, 2: 3, 4: 2, 6: 4 }[type]
  if (depth !== 8 || !ch || interlace) throw new Error(`PNG kind not handled (bit depth ${depth}, colour type ${type}, interlace ${interlace})`)
  const raw = zlib.inflateSync(Buffer.concat(idat)), stride = width * ch, px = new Uint8Array(height * stride)
  for (let y = 0; y < height; y++) {
    const f = raw[y * (stride + 1)], src = y * (stride + 1) + 1, dst = y * stride
    for (let x = 0; x < stride; x++) {
      const a = x >= ch ? px[dst + x - ch] : 0, b = y ? px[dst + x - stride] : 0, c = x >= ch && y ? px[dst + x - stride - ch] : 0
      let pr = 0
      if (f === 1) pr = a; else if (f === 2) pr = b; else if (f === 3) pr = (a + b) >> 1
      else if (f === 4) { const q = a + b - c, pa = Math.abs(q - a), pb = Math.abs(q - b), pc = Math.abs(q - c); pr = pa <= pb && pa <= pc ? a : pb <= pc ? b : c }
      else if (f !== 0) throw new Error('bad PNG filter ' + f)
      px[dst + x] = (raw[src + x] + pr) & 255
    }
  }
  const rgb = new Uint8Array(width * height * 3)
  for (let i = 0; i < width * height; i++) {
    if (ch >= 3) { rgb[i * 3] = px[i * ch]; rgb[i * 3 + 1] = px[i * ch + 1]; rgb[i * 3 + 2] = px[i * ch + 2] } else rgb[i * 3] = rgb[i * 3 + 1] = rgb[i * 3 + 2] = px[i * ch]
  }
  return { width, height, rgb }
}

/** rgb: width * height * 3 bytes, top row first -> a PNG file as a Buffer. */
export function encodePNG(width, height, rgb) {
  const raw = Buffer.alloc(height * (width * 3 + 1))
  for (let y = 0; y < height; y++) Buffer.from(rgb.buffer, rgb.byteOffset + y * width * 3, width * 3).copy(raw, y * (width * 3 + 1) + 1)
  const chunk = (name, data) => { const b = Buffer.alloc(12 + data.length); b.writeUInt32BE(data.length, 0); b.write(name, 4, 'latin1'); data.copy(b, 8); b.writeUInt32BE(crc(b.subarray(4, 8 + data.length)), 8 + data.length); return b }
  const head = Buffer.alloc(13); head.writeUInt32BE(width, 0); head.writeUInt32BE(height, 4); head[8] = 8; head[9] = 2
  return Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), chunk('IHDR', head), chunk('IDAT', zlib.deflateSync(raw)), chunk('IEND', Buffer.alloc(0))])
}
