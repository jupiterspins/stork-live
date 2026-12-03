// The shaders of src/gpu.js, translated from GLSL ES 3.00 to Metal Shading Language. Same maths, same constants, same order of operations.
// They are compiled from this string when the renderer starts, so the package builds with plain `swift build` (no .metal build step).
//
// What differs from the web version, and why it does not change the picture:
//  - the static per-Gaussian data (uStat) and the per-frame triangle data (uTri) are read from buffers of float4 instead of RGBA32F textures
//    (same 32-bit floats, indexed `i * 5 + k` and `t * 8 + k` without the 2D wrap);
//  - the draw order is read from a buffer by instance number instead of an instanced vertex attribute;
//  - Metal's framebuffer has its first row at the top, so the fragment shader uses `position.y` where GLSL has `uSize - gl_FragCoord.y`.

let storkLiveShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct FrameUniforms {
    float4 r0, r1, r2;      // columns of uR
    float4 tw;              // uTw
    float size, c, d, s;    // uSize, uC, uD, uS
};

struct FullOut { float4 position [[position]]; };

// VS_FULL: one triangle that covers the target
vertex FullOut vs_full(uint vid [[vertex_id]]) {
    FullOut o;
    float2 p = float2(float((vid << 1) & 2), float(vid & 2));
    o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    return o;
}

// FS_OFF, pass 1: mix the stored offsets (24 fetches per output texel)
fragment float4 fs_off(FullOut in [[stage_in]], texture2d_array<float> uB [[texture(0)]], const device float4 *uCk [[buffer(0)]]) {
    uint2 xy = uint2(in.position.xy);
    uint g = xy.x & 3;
    float4 s = float4(0.0);
    for (uint k = 0; k < 24; k++) s += uCk[k * 4 + g] * uB.read(xy, k, 0);
    return s;
}

struct SplatOut {
    float4 position [[position]];
    float2 vCenter;
    float3 vConic;
    float4 vColor;
};

static inline float sig(float x) { return 1.0 / (1.0 + exp(-x)); }

// VS, pass 2: place each Gaussian (mesh-bound or free), add its offsets, project it
vertex SplatOut vs_splat(uint vid [[vertex_id]], uint iid [[instance_id]],
                         const device uint *order [[buffer(0)]],
                         const device float4 *stat [[buffer(1)]],
                         const device float4 *tri [[buffer(2)]],
                         constant FrameUniforms &u [[buffer(3)]],
                         texture2d<float> uOff [[texture(0)]]) {
    SplatOut o;
    o.vCenter = float2(0.0); o.vConic = float3(0.0); o.vColor = float4(0.0);
    float2 aCorner = float2((vid & 1) != 0 ? 1.0 : -1.0, (vid & 2) != 0 ? 1.0 : -1.0);   // the strip -1,-1  1,-1  -1,1  1,1
    int i = int(order[iid]);
    float4 s0 = stat[i * 5], s1 = stat[i * 5 + 1], s2 = stat[i * 5 + 2], s3 = stat[i * 5 + 3], s4 = stat[i * 5 + 4];
    float3 p; float4 q;
    if (s4.w < 0.5) {                                   // bound to a triangle of the face mesh
        int t = int(s0.w + 0.5);
        float4 a = tri[t * 8], b = tri[t * 8 + 1], c = tri[t * 8 + 2], e1 = tri[t * 8 + 3], e2 = tri[t * 8 + 4], n = tri[t * 8 + 5];
        p = s0.x * a.xyz + s0.y * b.xyz + s0.z * c.xyz + e1.xyz * s1.x + e2.xyz * s1.y + n.xyz * s1.z;
        float4 q1 = float4(a.w, b.w, c.w, e1.w), q2 = s2;     // wxyz
        q = float4(q1.x * q2.x - q1.y * q2.y - q1.z * q2.z - q1.w * q2.w, q1.x * q2.y + q1.y * q2.x + q1.z * q2.w - q1.w * q2.z,
                   q1.x * q2.z - q1.y * q2.w + q1.z * q2.x + q1.w * q2.y, q1.x * q2.w + q1.y * q2.z - q1.z * q2.y + q1.w * q2.x);
    } else {                                            // free: follows the head by its weight
        float3x3 uR = float3x3(u.r0.xyz, u.r1.xyz, u.r2.xyz);
        float3 r = s0.xyz, m = u.s * (uR * float3(r.xy, r.z - u.d)) + u.tw.xyz + float3(0.0, 0.0, u.d);
        p = mix(r, m, s0.w); q = s2;
    }
    float3 ls = s3.xyz, col = s4.xyz; float op = s1.w;
    int ai = int(s3.w + 0.5) - 1;
    if (ai >= 0) {
        int t = ai * 4;
        float4 o0 = uOff.read(uint2(t & 1023, t >> 10), 0), o1 = uOff.read(uint2((t + 1) & 1023, (t + 1) >> 10), 0),
               o2 = uOff.read(uint2((t + 2) & 1023, (t + 2) >> 10), 0), o3 = uOff.read(uint2((t + 3) & 1023, (t + 3) >> 10), 0);
        p += 6.0 * tanh(o0.xyz); ls += 0.35 * tanh(float3(o0.w, o1.x, o1.y)); q += 0.2 * float4(o1.z, o1.w, o2.x, o2.y);
        col += 2.0 * tanh(float3(o2.z, o2.w, o3.x)); op += 2.0 * tanh(o3.y);
    }
    q = normalize(q); float3 s = clamp(exp(ls), 0.3, 60.0);
    float w = q.x, x = q.y, y = q.z, z = q.w;
    float3x3 R = float3x3(float3(1.0 - 2.0 * (y * y + z * z), 2.0 * (x * y + w * z), 2.0 * (x * z - w * y)),
                          float3(2.0 * (x * y - w * z), 1.0 - 2.0 * (x * x + z * z), 2.0 * (y * z + w * x)),
                          float3(2.0 * (x * z + w * y), 2.0 * (y * z - w * x), 1.0 - 2.0 * (x * x + y * y)));
    float3x3 M = R * float3x3(float3(s.x, 0.0, 0.0), float3(0.0, s.y, 0.0), float3(0.0, 0.0, s.z));
    float3x3 S3 = M * transpose(M);
    float iz = 1.0 / p.z, f = u.d;
    float3 j0 = float3(f * iz, 0.0, -f * p.x * iz * iz), j1 = float3(0.0, f * iz, -f * p.y * iz * iz);
    float3 t0 = S3 * j0, t1 = S3 * j1;
    float A = dot(j0, t0) + 0.3, B = dot(j0, t1), Cc = dot(j1, t1) + 0.3, det = A * Cc - B * B;
    if (det <= 0.0 || p.z < 10.0) { o.position = float4(2.0, 2.0, 2.0, 1.0); return o; }
    o.vConic = float3(Cc, -B, A) / det;
    // the quad is the upright box around the part of the splat the fragment shader keeps (alpha >= 1/255), never more than 3.33 sigma;
    // same pixels kept as a square on the longer axis, far fewer shaded and thrown away (the web shader does the same)
    float k2 = min(3.33 * 3.33, 2.0 * log(255.0 * sig(op)) + 0.02);
    if (k2 <= 0.0) { o.position = float4(2.0, 2.0, 2.0, 1.0); return o; }
    float2 ext = sqrt(k2 * float2(A, Cc));
    o.vCenter = float2(f * p.x * iz + u.c, f * p.y * iz + u.c);
    o.vColor = float4(float3(sig(col.x), sig(col.y), sig(col.z)), sig(op));
    float2 px = o.vCenter + aCorner * ext;
    o.position = float4(px.x / u.size * 2.0 - 1.0, 1.0 - px.y / u.size * 2.0, 0.0, 1.0);
    return o;
}

// FS: the Gaussian's falloff, premultiplied
fragment float4 fs_splat(SplatOut in [[stage_in]]) {
    float2 d = in.position.xy - in.vCenter;             // GLSL: vec2(gl_FragCoord.x, uSize - gl_FragCoord.y) - vCenter
    float sigma = 0.5 * (in.vConic.x * d.x * d.x + in.vConic.z * d.y * d.y) + in.vConic.y * d.x * d.y;
    if (sigma < 0.0) discard_fragment();
    float alpha = min(0.999, in.vColor.a * exp(-sigma));
    if (alpha < 1.0 / 255.0) discard_fragment();
    return float4(in.vColor.rgb * alpha, alpha);
}

// FS_COPY for an avatar file that carries no mark: put the picture on the 8-bit target
fragment float4 fs_copy(FullOut in [[stage_in]], texture2d<float> uImg [[texture(0)]]) {
    float3 c = uImg.read(uint2(in.position.xy), 0).rgb;
    return float4(c, 1.0);
}

// FS_COPY for a free avatar: the mark is composited here, in the same pass that makes the finished picture.
// The mark's texture is the size of the picture and holds colours already multiplied by alpha, so GLSL's mix(c, w.rgb, w.a) becomes this.
fragment float4 fs_copy_mark(FullOut in [[stage_in]], texture2d<float> uImg [[texture(0)]], texture2d<float> uWm [[texture(1)]]) {
    uint2 xy = uint2(in.position.xy);
    float3 c = uImg.read(xy, 0).rgb;
    float4 w = uWm.read(xy, 0);
    c = c * (1.0 - w.a) + w.rgb;
    return float4(c, 1.0);
}

// Putting the finished picture on a view of any size (the browser does this when it scales the canvas element)
struct PresentOut { float4 position [[position]]; float2 uv; };
vertex PresentOut vs_present(uint vid [[vertex_id]]) {
    PresentOut o;
    float2 p = float2(float((vid << 1) & 2), float(vid & 2));
    o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}
fragment float4 fs_present(PresentOut in [[stage_in]], texture2d<float> uImg [[texture(0)]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);
    return float4(uImg.sample(smp, in.uv).rgb, 1.0);
}
"""
