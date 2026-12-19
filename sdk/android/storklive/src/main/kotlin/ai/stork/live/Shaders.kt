// The web client's shaders (src/gpu.js), unchanged: they are GLSL ES 3.00 already. Only PRESENT is new: on the web the browser scales
// the 512x512 canvas to the page; here a last pass scales the finished picture to the view.
package ai.stork.live

internal object Shaders {
    const val VS_FULL = """#version 300 es
void main() { vec2 p = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2)); gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0); }"""

    // Pass 1 mixes the stored offsets (24 fetches per output texel) into a small float texture.
    const val FS_OFF = """#version 300 es
precision highp float; precision highp int; precision highp sampler2DArray;
uniform sampler2DArray uB; uniform vec4 uCk[96]; out vec4 o;
void main() {
  ivec2 xy = ivec2(gl_FragCoord.xy); int g = xy.x & 3; vec4 s = vec4(0.0);
  for (int k = 0; k < 24; k++) s += uCk[k * 4 + g] * texelFetch(uB, ivec3(xy, k), 0);
  o = s;
}"""

    // Pass 2 draws the splats; its vertex shader places each Gaussian (mesh-bound or free), adds its offsets, and projects it.
    const val VS = """#version 300 es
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
  float mid = 0.5 * (A + Cc), lam = mid + sqrt(max(0.1, mid * mid - det)), radius = ceil(3.33 * sqrt(lam));
  vCenter = vec2(f * p.x * iz + uC, f * p.y * iz + uC);
  vColor = vec4(vec3(sig(col.x), sig(col.y), sig(col.z)), sig(op));
  vec2 px = vCenter + aCorner * radius;
  gl_Position = vec4(px.x / uSize * 2.0 - 1.0, 1.0 - px.y / uSize * 2.0, 0.0, 1.0);
}"""

    /**
     * VS with a tighter quad per Gaussian (an option of AvatarRenderer, on by default since 0.2.0). The web shader draws a square that holds the splat out
     * to 3.33 standard deviations of its longer axis. Here the quad is the upright box around the part of the splat the fragment shader keeps
     * at all (alpha >= 1/255, which depends on the splat's opacity), so fewer pixels are shaded and thrown away. The pixels that are kept are the same.
     */
    val VS_TIGHT: String by lazy {
        val a = "float mid = 0.5 * (A + Cc), lam = mid + sqrt(max(0.1, mid * mid - det)), radius = ceil(3.33 * sqrt(lam));"
        val b = "vec2 px = vCenter + aCorner * radius;"
        check(VS.contains(a) && VS.contains(b))
        VS.replace(a, "float k2 = min(3.33 * 3.33, 2.0 * log(255.0 * sig(op)) + 0.02);\n  if (k2 <= 0.0) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); return; }\n  vec2 ext = sqrt(k2 * vec2(A, Cc));")
            .replace(b, "vec2 px = vCenter + aCorner * ext;")
    }

    const val FS = """#version 300 es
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
}"""

    // Pass 3 turns the float picture into the finished 8-bit one; the free tier's mark is composited here.
    const val FS_COPY = """#version 300 es
precision highp float; uniform sampler2D uImg, uWm; uniform vec4 uWmRect; uniform float uWmOn; out vec4 o;
void main() {
  vec3 c = texelFetch(uImg, ivec2(gl_FragCoord.xy), 0).rgb;
  vec2 uv = (gl_FragCoord.xy - uWmRect.xy) / uWmRect.zw;                 // the free tier's mark is composited here, in the same pass that puts the picture on screen
  if (uWmOn > 0.5 && uv.x >= 0.0 && uv.x <= 1.0 && uv.y >= 0.0 && uv.y <= 1.0) { vec4 w = texture(uWm, vec2(uv.x, 1.0 - uv.y)); c = mix(c, w.rgb, w.a); }
  o = vec4(c, 1.0);
}"""

    // Pass 4 (not in the web client): the finished picture, scaled to a rectangle of the view.
    const val FS_PRESENT = """#version 300 es
precision highp float; uniform sampler2D uImg; uniform vec4 uRect; out vec4 o;
void main() { o = vec4(texture(uImg, (gl_FragCoord.xy - uRect.xy) / uRect.zw).rgb, 1.0); }"""
}
