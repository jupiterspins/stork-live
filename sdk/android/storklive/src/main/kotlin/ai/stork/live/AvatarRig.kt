// What the processor does per frame, as in `GpuAvatar.frame` of src/gpu.js: 478 mesh vertices from the controls, ~900 triangle frames,
// 24 blend weights from a small network, and one depth per Gaussian with a counting sort (src/order.js) for the back-to-front order.
// Arithmetic is done in doubles and stored as 32-bit floats, exactly as the JavaScript does with its Float32Arrays, so the numbers
// handed to the graphics chip are the same ones the web client hands over.
package ai.stork.live

import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.sin
import kotlin.math.sqrt
import kotlin.math.tanh

internal fun silu(x: Double): Double = x / (1 + exp(-x))

/** The face mesh and blend weights for one frame. No graphics calls here: it runs (and is tested) on any JVM. */
internal class AvatarRig(A: AvatarPack) {
    val size: Int; val c: Float; val d: Float; val fps: Float; val zdim: Int
    val nf: Int; val nr: Int; val n: Int
    /** blend sets (24), moving Gaussians, mouth controls, eye controls, mesh vertices, triangles */
    val k: Int; val na: Int; val km: Int; val ke: Int; val nv: Int; val nt: Int

    private val rigMean = A.floats("rig_mean"); private val lower = A.ints("rig_lower"); private val eyes = A.ints("rig_eyes")
    private val rigBm = A.floats("rig_Bm"); private val rigBe = A.floats("rig_Be"); private val std = A.floats("rig_std")
    private val tri = A.ints("tri")
    private val w0 = A.floats("W0"); private val b0 = A.floats("b0"); private val w1 = A.floats("W1"); private val b1 = A.floats("b1"); private val w2 = A.floats("W2"); private val b2 = A.floats("b2")
    private val bscale = A.floats("Bscale")
    private val skirt: Float; private val skIdx: IntArray; private val nSk: Int

    /** rows of the triangle texture (1024 texels wide, 8 texels per triangle) */
    val triRows: Int
    /** per-frame triangle data: corners, frame (e1, e2, n) and the frame's quaternion; 32 floats per triangle */
    val triData: FloatArray
    /** blend weight x scale for each of 24 sets x 16 slots (14 used): the `uCk` uniform */
    val ck = FloatArray(96 * 4)
    /** head rotation, row-major */
    val r = FloatArray(9)
    var sc = 1.0; private set
    var twx = 0.0; private set
    var twy = 0.0; private set
    var twz = 0.0; private set
    /** per-set depth weights for the exact draw order */
    val c2: FloatArray

    private val can: FloatArray; private val v: FloatArray; private val cond: FloatArray
    private val h0: FloatArray; private val h1: FloatArray; private val coef: FloatArray

    init {
        val meta = A.floats("meta")
        if (meta.size < 7) throw AvatarPackException("meta has fewer than 7 numbers")
        size = meta[0].toInt(); c = meta[1]; d = meta[2]; fps = meta[3]; zdim = meta[4].toInt(); nf = meta[5].toInt(); nr = meta[6].toInt(); n = nf + nr
        k = A.shape("Bq")[1]; na = A.ints("act").size
        if (k != 24) throw AvatarPackException("shader is written for 24 blend sets")
        km = A.shape("rig_Bm")[0]; ke = A.shape("rig_Be")[0]; nv = A.shape("rig_mean")[0]; nt = A.shape("tri")[0]
        skirt = if (meta.size > 7) meta[7] else 0f
        skIdx = if (A.has("skirt_idx")) A.ints("skirt_idx") else IntArray(0); nSk = if (skirt > 0) skIdx.size else 0
        triRows = (nt * 8 + 1023) / 1024; triData = FloatArray(1024 * triRows * 4)
        can = FloatArray(nv * 3); v = FloatArray((nv + nSk) * 3); cond = FloatArray(km + ke + 7 + zdim); c2 = FloatArray(k)
        h0 = FloatArray(b0.size); h1 = FloatArray(b1.size); coef = FloatArray(b2.size)
        if (w0.size != b0.size * cond.size || w1.size != b1.size * b0.size || w2.size != b2.size * b1.size || coef.size < k) throw AvatarPackException("the blend network's sizes do not fit")
    }

    /** bs: mouth controls then eye controls (km + ke numbers); pose: 7 head-pose numbers. Fills triData, ck, r, sc, tw*, c2. */
    fun update(bs: FloatArray, pose: FloatArray, exactZ: Boolean = true) {
        require(bs.size >= km + ke && pose.size >= 7) { "need ${km + ke} controls and 7 pose numbers" }
        val C = c.toDouble(); val D = d.toDouble()
        // ---- head transform
        val rx = pose[0] / 5.0; val ry = pose[1] / 5.0; val rz = pose[2] / 5.0; val th = sqrt(rx * rx + ry * ry + rz * rz); val R = r
        if (th < 1e-8) { R.fill(0f); R[0] = 1f; R[4] = 1f; R[8] = 1f } else {
            val x = rx / th; val y = ry / th; val z = rz / th; val co = cos(th); val s = sin(th); val t = 1 - co
            R[0] = (co + x * x * t).toFloat(); R[1] = (x * y * t - z * s).toFloat(); R[2] = (x * z * t + y * s).toFloat()
            R[3] = (y * x * t + z * s).toFloat(); R[4] = (co + y * y * t).toFloat(); R[5] = (y * z * t - x * s).toFloat()
            R[6] = (z * x * t - y * s).toFloat(); R[7] = (z * y * t + x * s).toFloat(); R[8] = (co + z * z * t).toFloat()
        }
        val tx = pose[3] * 50.0; val ty = pose[4] * 50.0; val tz = pose[5] * 50.0; val s = 1 + pose[6] / 10.0; sc = s
        // ---- face mesh from the controls, posed, in world units
        System.arraycopy(rigMean, 0, can, 0, nv * 3)
        for (kk in 0 until km) { val w = bs[kk].toDouble() * std[kk]; val o = kk * lower.size * 3
            for (i in lower.indices) { val vi = lower[i] * 3; val b = o + i * 3; can[vi] = (can[vi] + w * rigBm[b]).toFloat(); can[vi + 1] = (can[vi + 1] + w * rigBm[b + 1]).toFloat(); can[vi + 2] = (can[vi + 2] + w * rigBm[b + 2]).toFloat() } }
        for (kk in 0 until ke) { val w = bs[km + kk].toDouble() * std[km + kk]; val o = kk * eyes.size * 3
            for (i in eyes.indices) { val vi = eyes[i] * 3; val b = o + i * 3; can[vi] = (can[vi] + w * rigBe[b]).toFloat(); can[vi + 1] = (can[vi + 1] + w * rigBe[b + 1]).toFloat(); can[vi + 2] = (can[vi + 2] + w * rigBe[b + 2]).toFloat() } }
        val V = v
        val r0 = R[0].toDouble(); val r1 = R[1].toDouble(); val r2 = R[2].toDouble(); val r3 = R[3].toDouble(); val r4 = R[4].toDouble(); val r5 = R[5].toDouble(); val r6 = R[6].toDouble(); val r7 = R[7].toDouble(); val r8 = R[8].toDouble()
        for (i in 0 until nv) { val x = can[i * 3].toDouble(); val y = can[i * 3 + 1].toDouble(); val z = can[i * 3 + 2].toDouble()
            V[i * 3] = (s * (r0 * x + r1 * y + r2 * z) + tx - C).toFloat(); V[i * 3 + 1] = (s * (r3 * x + r4 * y + r5 * z) + ty - C).toFloat(); V[i * 3 + 2] = (s * (r6 * x + r7 * y + r8 * z) + tz + D).toFloat() }
        if (nSk > 0) {   // skirt: extra vertices pushed outwards from the lower face outline, so the chin's rim moves with the jaw
            var cx = 0.0; var cy = 0.0; for (i in 0 until 468) { cx += V[i * 3]; cy += V[i * 3 + 1] }; cx /= 468; cy /= 468
            val dd = skirt.toDouble()
            for (i in 0 until nSk) { val b = skIdx[i] * 3; val o = (nv + i) * 3; val ux = V[b] - cx; val uy = V[b + 1] - cy; val l = max(hypot(ux, uy), 1e-6)
                V[o] = (V[b] + dd * ux / l).toFloat(); V[o + 1] = (V[b + 1] + dd * uy / l).toFloat(); V[o + 2] = V[b + 2] }
        }
        // ---- triangles: corners, frame (e1, e2, n) and the frame's quaternion
        val td = triData
        for (t in 0 until nt) {
            val a = tri[t * 3] * 3; val b = tri[t * 3 + 1] * 3; val cc = tri[t * 3 + 2] * 3; val o = t * 32
            var e1x = V[b].toDouble() - V[a]; var e1y = V[b + 1].toDouble() - V[a + 1]; var e1z = V[b + 2].toDouble() - V[a + 2]
            var l = max(sqrt(e1x * e1x + e1y * e1y + e1z * e1z), 1e-12); e1x /= l; e1y /= l; e1z /= l
            val cx = V[cc].toDouble() - V[a]; val cy = V[cc + 1].toDouble() - V[a + 1]; val cz = V[cc + 2].toDouble() - V[a + 2]
            var nx = e1y * cz - e1z * cy; var ny = e1z * cx - e1x * cz; var nz = e1x * cy - e1y * cx
            l = max(sqrt(nx * nx + ny * ny + nz * nz), 1e-12); nx /= l; ny /= l; nz /= l
            val e2x = ny * e1z - nz * e1y; val e2y = nz * e1x - nx * e1z; val e2z = nx * e1y - ny * e1x
            val w = sqrt(max(1 + e1x + e2y + nz, 1e-8)) / 2; var x = sqrt(max(1 + e1x - e2y - nz, 1e-8)) / 2
            var y = sqrt(max(1 - e1x + e2y - nz, 1e-8)) / 2; var z = sqrt(max(1 - e1x - e2y + nz, 1e-8)) / 2
            if (e2z - ny < 0) x = -x; if (nx - e1z < 0) y = -y; if (e1y - e2x < 0) z = -z; l = sqrt(w * w + x * x + y * y + z * z)
            td[o] = V[a]; td[o + 1] = V[a + 1]; td[o + 2] = V[a + 2]; td[o + 3] = (w / l).toFloat()
            td[o + 4] = V[b]; td[o + 5] = V[b + 1]; td[o + 6] = V[b + 2]; td[o + 7] = (x / l).toFloat()
            td[o + 8] = V[cc]; td[o + 9] = V[cc + 1]; td[o + 10] = V[cc + 2]; td[o + 11] = (y / l).toFloat()
            td[o + 12] = e1x.toFloat(); td[o + 13] = e1y.toFloat(); td[o + 14] = e1z.toFloat(); td[o + 15] = (z / l).toFloat()
            td[o + 16] = e2x.toFloat(); td[o + 17] = e2y.toFloat(); td[o + 18] = e2z.toFloat(); td[o + 20] = nx.toFloat(); td[o + 21] = ny.toFloat(); td[o + 22] = nz.toFloat()
        }
        // ---- blend weights from the small network
        val nb = km + ke
        cond.fill(0f); System.arraycopy(bs, 0, cond, 0, nb); System.arraycopy(pose, 0, cond, nb, 7)
        dense(w0, b0, cond, h0, true); dense(w1, b1, h0, h1, true); dense(w2, b2, h1, coef, false)
        for (kk in 0 until k) for (dd in 0 until 14) ck[kk * 16 + dd] = (coef[kk].toDouble() * bscale[kk * 14 + dd]).toFloat()
        // ---- what the free Gaussians and the draw order need
        twx = s * (r0 * C + r1 * C) + tx - C; twy = s * (r3 * C + r4 * C) + ty - C; twz = s * (r6 * C + r7 * C) + tz
        for (kk in 0 until k) c2[kk] = if (exactZ) (ck[kk * 16 + 2] / 127.0).toFloat() else 0f
    }

    private fun dense(W: FloatArray, b: FloatArray, x: FloatArray, y: FloatArray, act: Boolean) {
        val ni = x.size
        for (o in b.indices) { var s = b[o].toDouble(); val row = o * ni; for (i in 0 until ni) s += W[row + i].toDouble() * x[i]; y[o] = (if (act) silu(s) else s).toFloat() }
    }
}

/** The back-to-front draw order: one depth per Gaussian (before offsets, plus the exact depth offset of the moving ones) and a 16-bit counting sort. */
internal class DrawOrder(A: AvatarPack) {
    private val nf: Int; private val nr: Int; private val n: Int; private val d: Double
    private val tid = A.ints("tid"); private val bary = A.floats("bary"); private val fOff = A.floats("f_off")
    private val rPos = A.floats("r_pos"); private val rW = A.floats("r_w"); private val act = A.ints("act")
    private val k: Int; private val na = act.size
    /** each moving Gaussian's depth offsets only: one signed byte per blend set */
    private val bz: ByteArray
    private val zs: FloatArray; private val keys: ShortArray; private val counts = IntArray(65536)

    init {
        val meta = A.floats("meta"); d = meta[2].toDouble(); nf = meta[5].toInt(); nr = meta[6].toInt(); n = nf + nr
        val st = A.storedShape("Bq"); k = st[1]; val cols = st[2]; val attrs = A.attrs("Bq"); val raw = A.rawBytes("Bq")
        val col = if (attrs == null) 2 else attrs.indexOf(2)
        bz = ByteArray(na * k); if (col >= 0) for (i in 0 until na * k) bz[i] = raw[i * cols + col]
        if (tid.size < nf || bary.size < nf * 3 || fOff.size < nf * 3 || rPos.size < nr * 3 || rW.size < nr) throw AvatarPackException("per-Gaussian arrays are shorter than meta says")
        zs = FloatArray(n); keys = ShortArray(n)
    }

    val count: Int get() = n

    /** td: 32 floats per triangle (AvatarRig.triData); R: head rotation; fills [order] with Gaussian indices, farthest first. Not thread-safe: one call at a time. */
    fun compute(td: FloatArray, R: FloatArray, sc: Double, twz: Double, c2: FloatArray, order: IntArray) {
        val zs = zs
        // depthFace
        for (i in 0 until nf) { val o = tid[i] * 32; val i3 = i * 3
            zs[i] = (bary[i3].toDouble() * td[o + 2] + bary[i3 + 1].toDouble() * td[o + 6] + bary[i3 + 2].toDouble() * td[o + 10] + td[o + 14].toDouble() * fOff[i3] + td[o + 18].toDouble() * fOff[i3 + 1] + td[o + 22].toDouble() * fOff[i3 + 2]).toFloat() }
        // depthFree
        val r6 = R[6].toDouble(); val r7 = R[7].toDouble(); val r8 = R[8].toDouble()
        for (j in 0 until nr) { val j3 = j * 3; val z0 = rPos[j3 + 2].toDouble(); val w = rW[j].toDouble()
            zs[nf + j] = (w * (sc * (r6 * rPos[j3] + r7 * rPos[j3 + 1] + r8 * (z0 - d)) + twz + d) + (1 - w) * z0).toFloat() }
        // exactZ
        val k = k; val c2d = DoubleArray(k) { c2[it].toDouble() }
        for (nn in 0 until na) { var s = 0.0; val b = nn * k; for (kk in 0 until k) s += c2d[kk] * bz[b + kk]; val a = act[nn]; zs[a] = (zs[a] + 6 * tanh(s)).toFloat() }
        // sortBackToFront
        var zmin = Float.POSITIVE_INFINITY; var zmax = Float.NEGATIVE_INFINITY
        for (i in 0 until n) { val z = zs[i]; if (z < zmin) zmin = z; if (z > zmax) zmax = z }
        val kk = 65535 / max(zmax.toDouble() - zmin, 1e-6); val zm = zmin.toDouble(); counts.fill(0)
        for (i in 0 until n) { val key = 65535 - ((zs[i] - zm) * kk).toInt(); keys[i] = key.toShort(); counts[key and 0xffff]++ }
        var acc = 0; for (j in 0 until 65536) { val c = counts[j]; counts[j] = acc; acc += c }
        for (i in 0 until n) { val key = keys[i].toInt() and 0xffff; order[counts[key]++] = i }
    }
}
