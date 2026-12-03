// Stork Live prototype, GPU path: the graphics chip rebuilds the Gaussians itself.
// Per frame the processor only does: 478 mesh vertices, ~900 triangle frames, 24 blend weights, one depth per Gaussian, a sort.
// Pass 1 mixes the stored offsets (24 fetches per output texel) into a small float texture.
// Pass 2 draws the splats; its vertex shader places each Gaussian (mesh-bound or free), adds its offsets, and projects it.

import { depthFace, depthFree, exactZ, sortBackToFront } from './order.js'
const silu = (x) => x / (1 + Math.exp(-x))

const VS_FULL = `#version 300 es
void main() { vec2 p = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2)); gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0); }`

const FS_OFF = `#version 300 es
precision highp float; precision highp int; precision highp sampler2DArray;
uniform sampler2DArray uB; uniform vec4 uCk[96]; out vec4 o;
void main() {
  ivec2 xy = ivec2(gl_FragCoord.xy); int g = xy.x & 3; vec4 s = vec4(0.0);
  for (int k = 0; k < 24; k++) s += uCk[k * 4 + g] * texelFetch(uB, ivec3(xy, k), 0);
  o = s;
}`

const VS = `#version 300 es
precision highp float; precision highp int; precision highp sampler2D;
uniform sampler2D uStat, uTri, uOff; uniform float uSize, uC, uD, uS; uniform mat3 uR; uniform vec3 uTw;
layout(location=0) in vec2 aCorner; layout(location=1) in uint aIndex;
out vec2 vCenter; out vec3 vConic; out vec4 vColor;
vec4 st(int i, int k) { int t = i * 5 + k; return texelFetch(uStat, ivec2(t & 2047, t >> 11), 0); }
vec4 tr(int i, int k) { int t = i * 8 + k; return texelFetch(uTri, ivec2(t & 1023, t >> 10), 0); }
vec4 of(int i, int k) { int t = i * 4 + k; return texelFetch(uOff, ivec2(t & 1023, t >> 10), 0); }
float sig(float x) { return 1.0 / (1.0 + exp(-x)); }
void main() {
  int i = int(aIndex);
  vec4 s0 = st(i, 0), s1 = st(i, 1), s2 = st(i, 2), s3 = st(i, 3), s4 = st(i, 4);
  vec3 p; vec4 q;
  if (s4.w < 0.5) {                                   // bound to a triangle of the face mesh
    int t = int(s0.w + 0.5);
    vec4 a = tr(t, 0), b = tr(t, 1), c = tr(t, 2), e1 = tr(t, 3), e2 = tr(t, 4), n = tr(t, 5);
    p = s0.x * a.xyz + s0.y * b.xyz + s0.z * c.xyz + e1.xyz * s1.x + e2.xyz * s1.y + n.xyz * s1.z;
    vec4 q1 = vec4(a.w, b.w, c.w, e1.w), q2 = s2;     // wxyz
    q = vec4(q1.x * q2.x - q1.y * q2.y - q1.z * q2.z - q1.w * q2.w, q1.x * q2.y + q1.y * q2.x + q1.z * q2.w - q1.w * q2.z,
             q1.x * q2.z - q1.y * q2.w + q1.z * q2.x + q1.w * q2.y, q1.x * q2.w + q1.y * q2.z - q1.z * q2.y + q1.w * q2.x);
  } else {                                            // free: follows the head by its weight
    vec3 r = s0.xyz, m = uS * (uR * vec3(r.xy, r.z - uD)) + uTw + vec3(0.0, 0.0, uD);
    p = mix(r, m, s0.w); q = s2;
  }
  vec3 ls = s3.xyz, col = s4.xyz; float op = s1.w;
  int ai = int(s3.w + 0.5) - 1;
  if (ai >= 0) {
    vec4 o0 = of(ai, 0), o1 = of(ai, 1), o2 = of(ai, 2), o3 = of(ai, 3);
    p += 6.0 * tanh(o0.xyz); ls += 0.35 * tanh(vec3(o0.w, o1.x, o1.y)); q += 0.2 * vec4(o1.z, o1.w, o2.x, o2.y);
    col += 2.0 * tanh(vec3(o2.z, o2.w, o3.x)); op += 2.0 * tanh(o3.y);
  }
  q = normalize(q); vec3 s = clamp(exp(ls), 0.3, 60.0);
  float w = q.x, x = q.y, y = q.z, z = q.w;
  mat3 R = mat3(1.0 - 2.0 * (y * y + z * z), 2.0 * (x * y + w * z), 2.0 * (x * z - w * y),
                2.0 * (x * y - w * z), 1.0 - 2.0 * (x * x + z * z), 2.0 * (y * z + w * x),
                2.0 * (x * z + w * y), 2.0 * (y * z - w * x), 1.0 - 2.0 * (x * x + y * y));
  mat3 M = R * mat3(s.x, 0.0, 0.0, 0.0, s.y, 0.0, 0.0, 0.0, s.z);
  mat3 S3 = M * transpose(M);
  float iz = 1.0 / p.z, f = uD;
  vec3 j0 = vec3(f * iz, 0.0, -f * p.x * iz * iz), j1 = vec3(0.0, f * iz, -f * p.y * iz * iz);
  vec3 t0 = S3 * j0, t1 = S3 * j1;
  float A = dot(j0, t0) + 0.3, B = dot(j0, t1), Cc = dot(j1, t1) + 0.3, det = A * Cc - B * B;
  if (det <= 0.0 || p.z < 10.0) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); return; }
  vConic = vec3(Cc, -B, A) / det;
  // the quad is the upright box around the part of the splat the fragment shader keeps (alpha >= 1/255), never more than 3.33 sigma:
  // far fewer pixels are shaded and thrown away than with a square on the longer axis, and the pixels kept are the same
  float k2 = min(3.33 * 3.33, 2.0 * log(255.0 * sig(op)) + 0.02);
  if (k2 <= 0.0) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); return; }
  vec2 ext = sqrt(k2 * vec2(A, Cc));
  vCenter = vec2(f * p.x * iz + uC, f * p.y * iz + uC);
  vColor = vec4(vec3(sig(col.x), sig(col.y), sig(col.z)), sig(op));
  vec2 px = vCenter + aCorner * ext;
  gl_Position = vec4(px.x / uSize * 2.0 - 1.0, 1.0 - px.y / uSize * 2.0, 0.0, 1.0);
}`
const FS = `#version 300 es
precision highp float;
uniform float uSize;
in vec2 vCenter; in vec3 vConic; in vec4 vColor; out vec4 o;
void main() {
  vec2 d = vec2(gl_FragCoord.x, uSize - gl_FragCoord.y) - vCenter;
  float sigma = 0.5 * (vConic.x * d.x * d.x + vConic.z * d.y * d.y) + vConic.y * d.x * d.y;
  if (sigma < 0.0) discard;
  float alpha = min(0.999, vColor.a * exp(-sigma));
  if (alpha < 1.0 / 255.0) discard;
  o = vec4(vColor.rgb * alpha, alpha);
}`
const FS_COPY = `#version 300 es
precision highp float; uniform sampler2D uImg, uWm; uniform vec4 uWmRect; uniform float uWmOn; out vec4 o;
void main() {
  vec3 c = texelFetch(uImg, ivec2(gl_FragCoord.xy), 0).rgb;
  vec2 uv = (gl_FragCoord.xy - uWmRect.xy) / uWmRect.zw;                 // the free tier's mark is composited here, in the same pass that puts the picture on screen
  if (uWmOn > 0.5 && uv.x >= 0.0 && uv.x <= 1.0 && uv.y >= 0.0 && uv.y <= 1.0) { vec4 w = texture(uWm, vec2(uv.x, 1.0 - uv.y)); c = mix(c, w.rgb, w.a); }
  o = vec4(c, 1.0);
}`

function prog(gl, vs, fs) {
  const p = gl.createProgram()
  for (const [t, src] of [[gl.VERTEX_SHADER, vs], [gl.FRAGMENT_SHADER, fs]]) {
    const s = gl.createShader(t); gl.shaderSource(s, src); gl.compileShader(s)
    if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(s))
    gl.attachShader(p, s)
  }
  gl.linkProgram(p); if (!gl.getProgramParameter(p, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(p))
  const u = {}; const n = gl.getProgramParameter(p, gl.ACTIVE_UNIFORMS)
  for (let i = 0; i < n; i++) { const nm = gl.getActiveUniform(p, i).name.replace('[0]', ''); u[nm] = gl.getUniformLocation(p, nm) }
  return { p, u }
}
function ftex(gl, w, h, internal, format, type, data) {
  const t = gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D, t); gl.texImage2D(gl.TEXTURE_2D, 0, internal, w, h, 0, format, type, data)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
  return t
}

export class GpuAvatar {
  constructor(canvas, A, opt = {}) {
    this.opt = opt
    const gl = this.gl = canvas.getContext('webgl2', { antialias: false, alpha: false, premultipliedAlpha: false, preserveDrawingBuffer: true, powerPreference: 'high-performance' })
    if (!gl) throw new Error('no WebGL2')
    if (!gl.getExtension('EXT_color_buffer_float') && !gl.getExtension('EXT_color_buffer_half_float')) throw new Error('no float render target')
    this.A = A
    const [SIZE, C, D, fps, zdim, NF, NR] = A.meta
    Object.assign(this, { SIZE, C, D, fps, zdim, NF, NR, N: NF + NR })
    const N = this.N, K = this.K = A.__shape.Bq[1], NA = this.NA = A.act.length
    if (K !== 24) throw new Error('shader is written for 24 blend sets')
    this.KM = A.__shape.rig_Bm[0]; this.KE = A.__shape.rig_Be[0]; this.NB = this.KM + this.KE; this.NV = A.__shape.rig_mean[0]; this.NT = A.__shape.tri[0]
    const e = gl.getExtension('WEBGL_debug_renderer_info'); this.gpu = e ? gl.getParameter(e.UNMASKED_RENDERER_WEBGL) : 'unknown'
    // ---- static per-Gaussian data: 5 texels each
    const actOf = new Int32Array(N).fill(-1); for (let a = 0; a < NA; a++) actOf[A.act[a]] = a
    this.sH = Math.ceil(N * 5 / 2048); const sd = new Float32Array(2048 * this.sH * 4)
    for (let i = 0; i < N; i++) {
      const b = i * 20, face = i < NF, j = i - NF
      if (face) { sd[b] = A.bary[i * 3]; sd[b + 1] = A.bary[i * 3 + 1]; sd[b + 2] = A.bary[i * 3 + 2]; sd[b + 3] = A.tid[i]
        sd[b + 4] = A.f_off[i * 3]; sd[b + 5] = A.f_off[i * 3 + 1]; sd[b + 6] = A.f_off[i * 3 + 2]; sd[b + 7] = A.f_op[i]
        for (let d = 0; d < 4; d++) sd[b + 8 + d] = A.f_q[i * 4 + d]
        for (let d = 0; d < 3; d++) { sd[b + 12 + d] = A.f_ls[i * 3 + d]; sd[b + 16 + d] = A.f_col[i * 3 + d] }
      } else { sd[b] = A.r_pos[j * 3]; sd[b + 1] = A.r_pos[j * 3 + 1]; sd[b + 2] = A.r_pos[j * 3 + 2]; sd[b + 3] = A.r_w[j]; sd[b + 7] = A.r_op[j]
        for (let d = 0; d < 4; d++) sd[b + 8 + d] = A.r_q[j * 4 + d]
        for (let d = 0; d < 3; d++) { sd[b + 12 + d] = A.r_ls[j * 3 + d]; sd[b + 16 + d] = A.r_col[j * 3 + d] }
      }
      sd[b + 15] = actOf[i] + 1; sd[b + 19] = face ? 0 : 1
    }
    this.tStat = ftex(gl, 2048, this.sH, gl.RGBA32F, gl.RGBA, gl.FLOAT, sd)
    // ---- the stored offsets: one layer per blend set, 4 texels (16 slots, 14 used) per moving Gaussian, signed bytes
    this.oH = Math.ceil(NA * 4 / 1024); const bq = new Int8Array(1024 * this.oH * 4 * K), Bq = A.Bq
    // size experiments (address-bar options): drop whole attributes, keep fewer bits, keep only the strongest blend sets
    const dropAttr = new Uint8Array(14); for (const d of (opt.drop || [])) dropAttr[d] = 1
    const shift = 8 - (opt.bits || 8), keepSet = new Uint8Array(K).fill(1)
    if (opt.sets && opt.sets < K) { const en = []; for (let k = 0; k < K; k++) { let e = 0; for (let n = 0; n < NA; n += 7) for (let c = 0; c < 14; c++) { const v = Bq[(n * K + k) * 14 + c] * A.Bscale[k * 14 + c]; e += v * v } en.push([e, k]) } en.sort((x, y) => y[0] - x[0]); keepSet.fill(0); for (let i = 0; i < opt.sets; i++) keepSet[en[i][1]] = 1 }
    const qz = (v, k, c) => (dropAttr[c] || !keepSet[k]) ? 0 : (shift ? Math.max(-127, Math.min(127, Math.round(v / (1 << shift)) * (1 << shift))) : v)
    for (let k = 0; k < K; k++) { const lo = k * 1024 * this.oH * 4; for (let n = 0; n < NA; n++) { const s = (n * K + k) * 14, d = lo + n * 16; for (let c = 0; c < 14; c++) bq[d + c] = qz(Bq[s + c], k, c) } }
    this.tB = gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D_ARRAY, this.tB)
    gl.texImage3D(gl.TEXTURE_2D_ARRAY, 0, gl.RGBA8_SNORM, 1024, this.oH, K, 0, gl.RGBA, gl.BYTE, bq)
    gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MIN_FILTER, gl.NEAREST); gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
    this.tOff = opt.f32 ? ftex(gl, 1024, this.oH, gl.RGBA32F, gl.RGBA, gl.FLOAT, null) : ftex(gl, 1024, this.oH, gl.RGBA16F, gl.RGBA, gl.HALF_FLOAT, null)
    this.fOff = gl.createFramebuffer(); gl.bindFramebuffer(gl.FRAMEBUFFER, this.fOff); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.tOff, 0)
    if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) throw new Error('offset target not usable')
    // ---- per-frame triangle data: 8 texels per triangle
    this.tH = Math.ceil(this.NT * 8 / 1024); this.triData = new Float32Array(1024 * this.tH * 4)
    this.tTri = ftex(gl, 1024, this.tH, gl.RGBA32F, gl.RGBA, gl.FLOAT, this.triData)
    // ---- picture target (16-bit float so thin layers do not band)
    this.tImg = ftex(gl, SIZE, SIZE, gl.RGBA16F, gl.RGBA, gl.HALF_FLOAT, null)
    this.fImg = gl.createFramebuffer(); gl.bindFramebuffer(gl.FRAMEBUFFER, this.fImg); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.tImg, 0)
    if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) throw new Error('picture target not usable')
    gl.bindFramebuffer(gl.FRAMEBUFFER, null)
    this.pOff = prog(gl, VS_FULL, FS_OFF); this.pDraw = prog(gl, VS, FS); this.pCopy = prog(gl, VS_FULL, FS_COPY)
    this.vao = gl.createVertexArray(); gl.bindVertexArray(this.vao)
    const quad = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, quad); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW)
    gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0)
    this.order = new Uint32Array(N); this.ibuf = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, this.ibuf); gl.bufferData(gl.ARRAY_BUFFER, this.order.byteLength, gl.DYNAMIC_DRAW)
    gl.enableVertexAttribArray(1); gl.vertexAttribIPointer(1, 1, gl.UNSIGNED_INT, 0, 0); gl.vertexAttribDivisor(1, 1)
    this.vaoNone = gl.createVertexArray()
    // scratch
    this.can = new Float32Array(this.NV * 3); this.V = new Float32Array(this.NV * 3); this.zs = new Float32Array(N)
    this.keys = new Uint16Array(N); this.counts = new Uint32Array(65536); this.cond = new Float32Array(this.NB + 7 + zdim); this.ck = new Float32Array(96 * 4)
    this.R = new Float32Array(9); this.t = [0, 0, 0]; this.fc = 0; this.c2 = new Float32Array(K); this.haveOrder = false; this.busy = false; this.lag = [0, 0, 0]   // [orders applied, frames of lag summed, worker ms summed]
    // depth offsets only (one byte per blend set per moving Gaussian), for the draw order
    const Bz = new Int8Array(NA * K); for (let n = 0; n < NA; n++) for (let k = 0; k < K; k++) Bz[n * K + k] = qz(A.Bq[(n * K + k) * 14 + 2], k, 2)
    const keep = ['rig_mean', 'rig_lower', 'rig_eyes', 'rig_Bm', 'rig_Be', 'rig_std', 'tri', 'W0', 'b0', 'W1', 'b1', 'W2', 'b2', 'Bscale']
    this.skirt = A.meta[7] || 0; this.skIdx = A.skirt_idx ? A.skirt_idx.slice() : new Int32Array(0); this.nSk = this.skirt > 0 ? this.skIdx.length : 0
    this.V = new Float32Array((this.NV + this.nSk) * 3)
    const ord = { tid: A.tid.slice(), bary: A.bary.slice(), f_off: A.f_off.slice(), r_pos: A.r_pos.slice(), r_w: A.r_w.slice(), act: A.act.slice(), Bz, NF, NR, NA, K, D }
    // from here on keep only small copies, so the 27 MB download buffer and the upload staging arrays can be freed
    const small = {}; for (const k of keep) small[k] = A[k].slice(); this.A = small
    if (!opt.worker) this.ord = ord
    if (opt.worker) {
      const wu = new URL('./orderWorker.js', import.meta.url)
      // a page may not start a worker from another site (a CDN, say), so in that case start one that imports it
      // Chrome refuses at once and Firefox only reports it later, after the arrays below have been handed over, so decide up front.
      const viaImport = () => new Worker(URL.createObjectURL(new Blob([`import ${JSON.stringify(wu.href)}`], { type: 'text/javascript' })), { type: 'module' })
      if (wu.origin !== self.location.origin) this.worker = viaImport()
      else try { this.worker = new Worker(wu, { type: 'module' }) } catch (e) { this.worker = viaImport() }
      this.worker.onerror = (e) => { const err = new Error('Stork Live could not start its worker' + (e && e.message ? ': ' + e.message : '')); if (this.onWorkerFailed) this.onWorkerFailed(err); else this.workerFailed = err }
      this.worker.postMessage({ init: ord }, [ord.tid.buffer, ord.bary.buffer, ord.f_off.buffer, ord.r_pos.buffer, ord.r_w.buffer, ord.act.buffer, ord.Bz.buffer])
      this.worker.onmessage = (e) => {
        const m = e.data; if (m.ready) { this.workerReady = true; if (this.onWorkerReady) this.onWorkerReady(); return }
        gl.bindBuffer(gl.ARRAY_BUFFER, this.ibuf); gl.bufferSubData(gl.ARRAY_BUFFER, 0, m.order)
        this.lag[0]++; this.lag[1] += this.fc - 1 - m.seq; this.lag[2] += m.ms; this.applied = m.seq; this.busy = false; this.haveOrder = true
        if (this.waiters) { const w = this.waiters; this.waiters = null; w.forEach((f) => f()) }
      }
    }
  }

  frame(bs, pose) {
    const t0 = performance.now(); const A = this.A, gl = this.gl, { C, D, NF, NR, NV, NT, KM, KE, K, N } = this
    const P = this.parts = this.parts || new Float64Array(8); let tp = t0; const lap = (i) => { const n = performance.now(); P[i] += n - tp; tp = n }; P[7]++
    // ---- head transform
    const rx = pose[0] / 5, ry = pose[1] / 5, rz = pose[2] / 5, th = Math.hypot(rx, ry, rz), R = this.R
    if (th < 1e-8) { R.fill(0); R[0] = R[4] = R[8] = 1 } else {
      const x = rx / th, y = ry / th, z = rz / th, c = Math.cos(th), s = Math.sin(th), t = 1 - c
      R[0] = c + x * x * t; R[1] = x * y * t - z * s; R[2] = x * z * t + y * s; R[3] = y * x * t + z * s; R[4] = c + y * y * t; R[5] = y * z * t - x * s; R[6] = z * x * t - y * s; R[7] = z * y * t + x * s; R[8] = c + z * z * t
    }
    const tx = pose[3] * 50, ty = pose[4] * 50, tz = pose[5] * 50, sc = 1 + pose[6] / 10
    // ---- face mesh from the controls, posed, in world units
    const can = this.can; can.set(A.rig_mean); const lower = A.rig_lower, eyes = A.rig_eyes, std = A.rig_std
    for (let k = 0; k < KM; k++) { const w = bs[k] * std[k], o = k * lower.length * 3; for (let i = 0; i < lower.length; i++) { const v = lower[i] * 3, b = o + i * 3; can[v] += w * A.rig_Bm[b]; can[v + 1] += w * A.rig_Bm[b + 1]; can[v + 2] += w * A.rig_Bm[b + 2] } }
    for (let k = 0; k < KE; k++) { const w = bs[KM + k] * std[KM + k], o = k * eyes.length * 3; for (let i = 0; i < eyes.length; i++) { const v = eyes[i] * 3, b = o + i * 3; can[v] += w * A.rig_Be[b]; can[v + 1] += w * A.rig_Be[b + 1]; can[v + 2] += w * A.rig_Be[b + 2] } }
    const V = this.V
    for (let i = 0; i < NV; i++) { const x = can[i * 3], y = can[i * 3 + 1], z = can[i * 3 + 2]
      V[i * 3] = sc * (R[0] * x + R[1] * y + R[2] * z) + tx - C; V[i * 3 + 1] = sc * (R[3] * x + R[4] * y + R[5] * z) + ty - C; V[i * 3 + 2] = sc * (R[6] * x + R[7] * y + R[8] * z) + tz + D }
    if (this.nSk) {   // skirt: extra vertices pushed outwards from the lower face outline, so the chin's rim moves with the jaw
      let cx = 0, cy = 0; for (let i = 0; i < 468; i++) { cx += V[i * 3]; cy += V[i * 3 + 1] } cx /= 468; cy /= 468
      const sk = this.skIdx, d = this.skirt
      for (let i = 0; i < this.nSk; i++) { const b = sk[i] * 3, o = (NV + i) * 3; let ux = V[b] - cx, uy = V[b + 1] - cy; const l = Math.max(Math.hypot(ux, uy), 1e-6); V[o] = V[b] + d * ux / l; V[o + 1] = V[b + 1] + d * uy / l; V[o + 2] = V[b + 2] }
    }
    // ---- triangles: corners, frame (e1, e2, n) and the frame's quaternion
    const tri = A.tri, td = this.triData
    for (let t = 0; t < NT; t++) {
      const a = tri[t * 3] * 3, b = tri[t * 3 + 1] * 3, c = tri[t * 3 + 2] * 3, o = t * 32
      let e1x = V[b] - V[a], e1y = V[b + 1] - V[a + 1], e1z = V[b + 2] - V[a + 2], l = Math.max(Math.hypot(e1x, e1y, e1z), 1e-12); e1x /= l; e1y /= l; e1z /= l
      const cx = V[c] - V[a], cy = V[c + 1] - V[a + 1], cz = V[c + 2] - V[a + 2]
      let nx = e1y * cz - e1z * cy, ny = e1z * cx - e1x * cz, nz = e1x * cy - e1y * cx; l = Math.max(Math.hypot(nx, ny, nz), 1e-12); nx /= l; ny /= l; nz /= l
      const e2x = ny * e1z - nz * e1y, e2y = nz * e1x - nx * e1z, e2z = nx * e1y - ny * e1x
      let w = Math.sqrt(Math.max(1 + e1x + e2y + nz, 1e-8)) / 2, x = Math.sqrt(Math.max(1 + e1x - e2y - nz, 1e-8)) / 2, y = Math.sqrt(Math.max(1 - e1x + e2y - nz, 1e-8)) / 2, z = Math.sqrt(Math.max(1 - e1x - e2y + nz, 1e-8)) / 2
      if (e2z - ny < 0) x = -x; if (nx - e1z < 0) y = -y; if (e1y - e2x < 0) z = -z; l = Math.hypot(w, x, y, z)
      td[o] = V[a]; td[o + 1] = V[a + 1]; td[o + 2] = V[a + 2]; td[o + 3] = w / l
      td[o + 4] = V[b]; td[o + 5] = V[b + 1]; td[o + 6] = V[b + 2]; td[o + 7] = x / l
      td[o + 8] = V[c]; td[o + 9] = V[c + 1]; td[o + 10] = V[c + 2]; td[o + 11] = y / l
      td[o + 12] = e1x; td[o + 13] = e1y; td[o + 14] = e1z; td[o + 15] = z / l
      td[o + 16] = e2x; td[o + 17] = e2y; td[o + 18] = e2z; td[o + 20] = nx; td[o + 21] = ny; td[o + 22] = nz
    }
    lap(0)
    // ---- blend weights from the small network
    const cond = this.cond; cond.fill(0); cond.set(bs.subarray(0, this.NB), 0); cond.set(pose.subarray(0, 7), this.NB)
    const dense = (W, b, x, act) => { const no = b.length, ni = x.length, y = new Float32Array(no); for (let o = 0; o < no; o++) { let s = b[o]; const r = o * ni; for (let i = 0; i < ni; i++) s += W[r + i] * x[i]; y[o] = act ? silu(s) : s } return y }
    const coef = dense(A.W2, A.b2, dense(A.W1, A.b1, dense(A.W0, A.b0, cond, true), true), false), ck = this.ck, Bs = A.Bscale
    for (let k = 0; k < K; k++) for (let d = 0; d < 14; d++) ck[k * 16 + d] = coef[k] * Bs[k * 14 + d]
    lap(1)
    // ---- one depth per Gaussian (before offsets) for the back-to-front order
    const twx = sc * (R[0] * C + R[1] * C) + tx - C, twy = sc * (R[3] * C + R[4] * C) + ty - C, twz = sc * (R[6] * C + R[7] * C) + tz
    const c2 = this.c2; for (let k = 0; k < K; k++) c2[k] = this.opt.exactz ? ck[k * 16 + 2] / 127 : 0
    const seq = this.fc++; let fresh = false
    if (this.worker) {
      // the draw order is worked out off the main thread; this frame is drawn with the newest order that has arrived
      if (this.workerReady && !this.busy) { this.busy = true; this.sent = seq; this.worker.postMessage({ td: td.slice(0, NT * 32), R: Array.from(R), sc, twz, c2: Array.from(c2), seq }) }
    } else if (seq % (this.opt.sortEvery || 1) === 0) {
      const zs = this.zs, O = this.ord
      depthFace(zs, O.tid, O.bary, O.f_off, td, NF); depthFree(zs, O.r_pos, O.r_w, R, sc, twz, D, NF, NR); exactZ(zs, O.Bz, O.act, c2, this.NA, K)
      sortBackToFront(zs, this.keys, this.counts, this.order, N); fresh = true
    }
    lap(4)
    const t1 = performance.now()
    // ---- uploads: triangle data and the draw order
    gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, this.tTri); gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, 1024, this.tH, gl.RGBA, gl.FLOAT, td)
    if (fresh) { gl.bindBuffer(gl.ARRAY_BUFFER, this.ibuf); gl.bufferSubData(gl.ARRAY_BUFFER, 0, this.order) }
    lap(5)
    // ---- pass 1: mix the offsets
    gl.disable(gl.BLEND); gl.bindFramebuffer(gl.FRAMEBUFFER, this.fOff); gl.viewport(0, 0, 1024, this.oH)
    gl.useProgram(this.pOff.p); gl.bindVertexArray(this.vaoNone); gl.activeTexture(gl.TEXTURE3); gl.bindTexture(gl.TEXTURE_2D_ARRAY, this.tB)
    gl.uniform1i(this.pOff.u.uB, 3); gl.uniform4fv(this.pOff.u.uCk, ck); gl.drawArrays(gl.TRIANGLES, 0, 3)
    // ---- pass 2: place, offset, project and blend every Gaussian
    gl.bindFramebuffer(gl.FRAMEBUFFER, this.fImg); gl.viewport(0, 0, this.SIZE, this.SIZE); gl.clearColor(0, 0, 0, 0); gl.clear(gl.COLOR_BUFFER_BIT)
    gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA); const d = this.pDraw; gl.useProgram(d.p); gl.bindVertexArray(this.vao)
    gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, this.tStat); gl.activeTexture(gl.TEXTURE2); gl.bindTexture(gl.TEXTURE_2D, this.tOff)
    gl.uniform1i(d.u.uStat, 0); gl.uniform1i(d.u.uTri, 1); gl.uniform1i(d.u.uOff, 2)
    gl.uniform1f(d.u.uSize, this.SIZE); gl.uniform1f(d.u.uC, C); gl.uniform1f(d.u.uD, D); gl.uniform1f(d.u.uS, sc)
    gl.uniformMatrix3fv(d.u.uR, true, R); gl.uniform3f(d.u.uTw, twx, twy, twz)
    gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, N)
    // ---- copy to the canvas
    if (this.wm) this._wmDraw((performance.now() - this.wm.t0) / 1000)
    gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.disable(gl.BLEND); gl.viewport(0, 0, this.SIZE, this.SIZE); gl.useProgram(this.pCopy.p); gl.bindVertexArray(this.vaoNone)
    gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, this.tImg); gl.uniform1i(this.pCopy.u.uImg, 0)
    gl.activeTexture(gl.TEXTURE4); gl.bindTexture(gl.TEXTURE_2D, this.tWm || this.tImg); gl.uniform1i(this.pCopy.u.uWm, 4); gl.uniform1f(this.pCopy.u.uWmOn, this.tWm && this.wmOn ? 1 : 0)
    if (this.wmRect) gl.uniform4fv(this.pCopy.u.uWmRect, this.wmRect)
    gl.drawArrays(gl.TRIANGLES, 0, 3)
    lap(6)
    return [t1 - t0, performance.now() - t1]
  }

  // resolves once the order for the most recently requested frame has been applied
  settle() { return new Promise((res) => { if (!this.worker || !this.busy) return res(); (this.waiters = this.waiters || []).push(res) }) }
  // resolves when the background worker is up (the first frame drawn after this requests the first order)
  workerUp() { return new Promise((res, rej) => { if (!this.worker || this.workerReady) return res(); if (this.workerFailed) return rej(this.workerFailed); this.onWorkerReady = res; this.onWorkerFailed = rej }) }

  // The mark a free avatar carries: a "Powered by stork.ai" lockup, bottom right, and Stork's bird, which flies in over the picture,
  // lands on the lockup's orange disc, and every so often takes off and comes back. Both images come from the avatar file.
  async setWatermark(pillUrl, birdUrl, meta) {
    const load = async (u) => { const im = new Image(); im.src = u; await im.decode(); return im }
    const S = this.SIZE, c = document.createElement('canvas'); c.width = c.height = S
    const [pw, ph, dx, dy, dr, bcx, bcy, br] = meta, px = S - pw - 12, py = S - ph - 12
    this.wm = { c, x: c.getContext('2d'), pill: await load(pillUrl), bird: await load(birdUrl), px, py, pw, ph, LX: px + dx, LY: py + dy, k: dr / br, bcx, bcy, t0: performance.now(), state: '' }
    const gl = this.gl; this.tWm = gl.createTexture(); gl.activeTexture(gl.TEXTURE4); gl.bindTexture(gl.TEXTURE_2D, this.tWm)
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    this.wmRect = new Float32Array([0, 0, S, S]); this.wmOn = true; this.wmLink = [px, py, pw, ph]; this._wmDraw(0)
  }
  // A band across the top of the picture with a line of text (session.js: a site without a key). Drawn on the same layer as the mark;
  // an avatar file without a mark gets that layer just for this.
  setNotice(text, link) {
    this.notice = { text, link }; this.noticeH = 40
    const S = this.SIZE, gl = this.gl
    if (!this.wm && !this.ov) {
      const c = document.createElement('canvas'); c.width = c.height = S; this.ov = { c, x: c.getContext('2d') }
      this.tWm = gl.createTexture(); gl.activeTexture(gl.TEXTURE4); gl.bindTexture(gl.TEXTURE_2D, this.tWm)
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
      this.wmRect = new Float32Array([0, 0, S, S]); this.wmOn = true
    }
    if (this.wm) { this.wm.state = ''; this._wmDraw((performance.now() - this.wm.t0) / 1000) }   // redraw the layer with the band on it
    else { this.ov.x.clearRect(0, 0, S, S); this._noticeDraw(this.ov.x); gl.activeTexture(gl.TEXTURE4); gl.bindTexture(gl.TEXTURE_2D, this.tWm); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, this.ov.c) }
  }
  _noticeDraw(x) {
    const S = this.SIZE, H = this.noticeH, n = this.notice
    x.save(); x.globalAlpha = 1; x.fillStyle = 'rgba(12,12,20,0.88)'; x.fillRect(0, 0, S, H)
    x.textBaseline = 'middle'; x.font = '600 17px system-ui, -apple-system, "Segoe UI", sans-serif'
    x.fillStyle = '#FAF8F4'; x.textAlign = 'left'; x.fillText(n.text, 14, H / 2 + 1, S - 150)
    x.fillStyle = '#F15A29'; x.textAlign = 'right'; x.fillText(n.link + ' \u2192', S - 14, H / 2 + 1)
    x.restore()
  }
  // t: seconds since the mark appeared. One round is 26 s: fly in and land (1.7 s), rest, take off at 22 s, away until the next round.
  _wmDraw(t) {
    const w = this.wm, S = this.SIZE, p = t % 26, x = w.x
    const state = p < 1.7 || (p >= 22 && p < 23.3) ? 'fly' : p < 22 ? (t < 2.4 ? 'fly' : 'rest') : 'away'
    if (state !== 'fly' && state === w.state) return
    w.state = state
    const io = (e) => e < 0.5 ? 2 * e * e : 1 - 2 * (1 - e) * (1 - e), cl = (v) => Math.max(0, Math.min(1, v))
    const bez = (a, b, c, d, e) => { const m = 1 - e; return [m * m * m * a[0] + 3 * m * m * e * b[0] + 3 * m * e * e * c[0] + e * e * e * d[0], m * m * m * a[1] + 3 * m * m * e * b[1] + 3 * m * e * e * c[1] + e * e * e * d[1]] }
    x.clearRect(0, 0, S, S); x.globalAlpha = cl(t / 0.5); x.drawImage(w.pill, w.px, w.py, w.pw, w.ph); x.globalAlpha = 1
    if (this.notice) this._noticeDraw(x)
    let pos = null, sc = 1, rot = 0, flap = 1, al = 1
    const L = [w.LX, w.LY]
    if (p < 1.7) {            // in from the upper left, across the picture, down onto the disc
      const e = io(p / 1.7) * 0.9 + (p / 1.7) * 0.1, P = [[-0.1 * S, 0.22 * S], [0.34 * S, 0.16 * S], [0.42 * S, 0.8 * S], L]
      pos = bez(...P, e); const n = bez(...P, Math.min(1, e + 0.02)); rot = Math.atan2(n[1] - pos[1], n[0] - pos[0]) * 0.4 * (1 - e); sc = 2.6 - 1.6 * e; flap = 1 + Math.sin(p * 22) * 0.07 * (1 - e * e); al = cl(p / 0.15)
    } else if (p < 22) pos = L
    else if (p < 23.3) {      // up and out to the right
      const e = io((p - 22) / 1.3), P = [L, [0.74 * S, 0.84 * S], [0.86 * S, 0.62 * S], [1.12 * S, 0.44 * S]]
      pos = bez(...P, e); rot = -0.3 * e; sc = 1 + 1.4 * e; flap = 1 + Math.sin(p * 22) * 0.07 * e; al = 1 - cl((p - 23.1) / 0.2)
    }
    if (pos) {
      const k = w.k * sc
      x.save(); x.globalAlpha = al; x.translate(pos[0], pos[1]); x.rotate(rot); x.scale(1, flap)
      if (sc > 1.02) { x.shadowColor = 'rgba(0,0,0,0.45)'; x.shadowBlur = 6; x.shadowOffsetY = 2 }
      x.drawImage(w.bird, -w.bcx * k, -w.bcy * k, w.bird.width * k, w.bird.height * k); x.restore()
    }
    const gl = this.gl; gl.activeTexture(gl.TEXTURE4); gl.bindTexture(gl.TEXTURE_2D, this.tWm); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, w.c)
  }

  read() {
    const gl = this.gl, S = this.SIZE, px = new Uint8Array(S * S * 4); gl.readPixels(0, 0, S, S, gl.RGBA, gl.UNSIGNED_BYTE, px)
    const out = new Uint8Array(S * S * 3)
    for (let y = 0; y < S; y++) for (let x = 0; x < S; x++) { const a = ((S - 1 - y) * S + x) * 4, b = (y * S + x) * 3; out[b] = px[a]; out[b + 1] = px[a + 1]; out[b + 2] = px[a + 2] }
    return out
  }
}
