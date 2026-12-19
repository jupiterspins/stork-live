// Mouth motion computed on the device, with no server. A port of src/local-motion.js.
// A small network (two strided convolutions + two GRU layers) turns 16 kHz speech into the 16 mouth controls, 25 times a second.
// Plain arithmetic on arrays: no ML runtime. Sums are kept in doubles and stored as 32-bit floats, as the JavaScript does.
package ai.stork.live

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt
import kotlin.math.tanh

/** Mouth controls for a run of consecutive video frames: frame `firstFrame + i` is `controls[i * 16 until i * 16 + 16]`. */
public class LipFrames(public val firstFrame: Int, public val controls: FloatArray) {
    public val count: Int get() = controls.size / LipModel.KM
}

/** The network itself. [push] returns every video frame that became computable. Feed it 16 kHz mono floats in pieces of any size. */
public class LipModel(weights: AvatarPack) {
    public companion object {
        public const val SAMPLE_RATE: Int = 16000
        public const val KM: Int = 16
        private const val NFFT = 512; private const val WIN = 400; private const val HOP = 160; private const val NMEL = 80
        private const val C1 = 128; private const val C2 = 192
    }

    /** frames of look-ahead: network row f is video frame f - lookAhead */
    public val lookAhead: Int
    private val h: Int
    private val mmu = weights.floats("mmu"); private val msd = weights.floats("msd")
    private val ymu = weights.floats("ymu"); private val ysd = weights.floats("ysd"); private val gain = weights.floats("gain")
    private val c1w = weights.floats("c1w"); private val c1b = weights.floats("c1b"); private val c2w = weights.floats("c2w"); private val c2b = weights.floats("c2b")
    private val g0wi = weights.floats("g0wi"); private val g0wh = weights.floats("g0wh"); private val g0bi = weights.floats("g0bi"); private val g0bh = weights.floats("g0bh")
    private val g1wi = weights.floats("g1wi"); private val g1wh = weights.floats("g1wh"); private val g1bi = weights.floats("g1bi"); private val g1bh = weights.floats("g1bh")
    private val ow = weights.floats("ow"); private val ob = weights.floats("ob")
    private val hann = FloatArray(WIN) { (0.5 - 0.5 * cos(2 * PI * it / WIN)).toFloat() }
    // sparse mel filters: for each band, the first bin and its weights
    private val fbStart = IntArray(NMEL); private val fbW: Array<FloatArray>
    private val re = FloatArray(NFFT); private val im = FloatArray(NFFT)
    private val gi: FloatArray; private val gh: FloatArray

    // streaming state
    private var buf = FloatArray(0); private var base = 0                  // samples not yet fully consumed; base = stream index of buf[0]
    private val mel = ArrayDeque<FloatArray>(); private var melBase = 0; private var nMel = 0   // normalised mel frames still needed by conv1
    private val c1 = ArrayDeque<FloatArray>(); private var c1Base = 0; private var nC1 = 0; private var nOut = 0
    private var h1: FloatArray; private var h2: FloatArray

    init {
        val meta = weights.floats("meta"); lookAhead = meta[0].toInt(); h = meta[1].toInt()
        val fb = weights.floats("fb")
        if (fb.size != NMEL * 257 || c1w.size != C1 * NMEL * 4 || c2w.size != C2 * C1 * 4 || g0wi.size != 3 * h * C2 || g0wh.size != 3 * h * h || g1wi.size != 3 * h * h || ow.size != KM * h) throw AvatarPackException("the lip model's weights do not have the expected sizes")
        fbW = Array(NMEL) { m ->
            var a = -1; var b = -1
            for (k in 0 until 257) if (fb[m * 257 + k] > 0) { if (a < 0) a = k; b = k }
            fbStart[m] = max(a, 0)
            if (a < 0) FloatArray(0) else fb.copyOfRange(m * 257 + a, m * 257 + b + 1)
        }
        gi = FloatArray(3 * h); gh = FloatArray(3 * h); h1 = FloatArray(h); h2 = FloatArray(h)
    }

    public fun reset() {
        buf = FloatArray(0); base = 0
        mel.clear(); melBase = 0; nMel = 0
        c1.clear(); c1Base = 0; nC1 = 0; nOut = 0
        h1 = FloatArray(h); h2 = FloatArray(h)
    }

    private fun fft() {   // in-place radix-2 FFT, length 512
        val n = NFFT; val re = re; val im = im
        var j = 0
        for (i in 1 until n) { var bit = n shr 1; while (j and bit != 0) { j = j xor bit; bit = bit shr 1 }; j = j xor bit
            if (i < j) { val t = re[i]; re[i] = re[j]; re[j] = t; val u = im[i]; im[i] = im[j]; im[j] = u } }
        var len = 2
        while (len <= n) {
            val ang = -2 * PI / len; val wr = cos(ang); val wi = sin(ang); val half = len / 2
            var i = 0
            while (i < n) {
                var cr = 1.0; var ci = 0.0
                for (k in 0 until half) {
                    val a = i + k; val b = a + half; val xr = re[b] * cr - im[b] * ci; val xi = re[b] * ci + im[b] * cr
                    re[b] = (re[a] - xr).toFloat(); im[b] = (im[a] - xi).toFloat(); re[a] = (re[a] + xr).toFloat(); im[a] = (im[a] + xi).toFloat()
                    val t = cr * wr - ci * wi; ci = cr * wi + ci * wr; cr = t
                }
                i += len
            }
            len = len shl 1
        }
    }

    private fun melFrame(off: Int): FloatArray {   // one normalised log-mel frame from buf[off .. off+400)
        re.fill(0f); im.fill(0f); for (i in 0 until WIN) re[i] = (buf[off + i].toDouble() * hann[i]).toFloat()
        fft(); val out = FloatArray(NMEL)
        for (m in 0 until NMEL) { val w = fbW[m]; val s0 = fbStart[m]; var s = 0.0
            for (k in w.indices) { val b = s0 + k; val r = re[b].toDouble(); val i = im[b].toDouble(); s += w[k] * (r * r + i * i) }
            out[m] = ((ln(max(s, 1e-5)) - mmu[m]) / msd[m]).toFloat() }
        return out
    }

    // kernel 4 over 4 queued frames -> one output frame, SiLU
    private fun conv(f0: FloatArray, f1: FloatArray, f2: FloatArray, f3: FloatArray, W: FloatArray, b: FloatArray, cin: Int, cout: Int): FloatArray {
        val out = FloatArray(cout)
        for (o in 0 until cout) { var s = b[o].toDouble(); val wo = o * cin * 4
            for (c in 0 until cin) { val wc = wo + c * 4; s += W[wc].toDouble() * f0[c] + W[wc + 1].toDouble() * f1[c] + W[wc + 2].toDouble() * f2[c] + W[wc + 3].toDouble() * f3[c] }
            out[o] = silu(s).toFloat() }
        return out
    }

    private fun sigmoid(x: Double): Double = 1 / (1 + exp(-x))

    // PyTorch gate order: reset, update, new
    private fun gru(x: FloatArray, hh: FloatArray, Wi: FloatArray, Wh: FloatArray, bi: FloatArray, bh: FloatArray, nin: Int) {
        val H = h; val gi = gi; val gh = gh
        for (r in 0 until 3 * H) {
            var a = bi[r].toDouble(); val wi = r * nin; for (c in 0 until nin) a += Wi[wi + c].toDouble() * x[c]; gi[r] = a.toFloat()
            var d = bh[r].toDouble(); val wh = r * H; for (c in 0 until H) d += Wh[wh + c].toDouble() * hh[c]; gh[r] = d.toFloat()
        }
        for (j in 0 until H) {
            val r = sigmoid(gi[j].toDouble() + gh[j]); val z = sigmoid(gi[H + j].toDouble() + gh[H + j]); val n = tanh(gi[2 * H + j] + r * gh[2 * H + j])
            hh[j] = ((1 - z) * n + z * hh[j]).toFloat()
        }
    }

    /** The next piece of 16 kHz speech. Returns the frames that became computable (possibly none), in order. */
    public fun push(pcm: FloatArray, offset: Int = 0, length: Int = pcm.size - offset): List<Pair<Int, FloatArray>> {
        val nb = FloatArray(buf.size + length); System.arraycopy(buf, 0, nb, 0, buf.size); System.arraycopy(pcm, offset, nb, buf.size, length); buf = nb
        val res = ArrayList<Pair<Int, FloatArray>>()
        while (nMel * HOP + WIN <= base + buf.size) { mel.addLast(melFrame(nMel * HOP - base)); nMel++ }   // mel frame t = samples [160 t, 160 t + 400)
        while (nC1 * 2 + 4 <= nMel) { val i = nC1 * 2 - melBase; c1.addLast(conv(mel[i], mel[i + 1], mel[i + 2], mel[i + 3], c1w, c1b, NMEL, C1)); nC1++ }   // conv1 j = mel 2j .. 2j+3
        var d = nC1 * 2 - melBase; if (d > 0) { repeat(d) { mel.removeFirst() }; melBase += d }
        while (nOut * 2 + 4 <= nC1) {                                                                       // conv2 f = conv1 2f .. 2f+3
            val i = nOut * 2 - c1Base; val x = conv(c1[i], c1[i + 1], c1[i + 2], c1[i + 3], c2w, c2b, C1, C2)
            gru(x, h1, g0wi, g0wh, g0bi, g0bh, C2); gru(h1, h2, g1wi, g1wh, g1bi, g1bh, h)
            val y = FloatArray(KM); for (o in 0 until KM) { var s = ob[o].toDouble(); val wo = o * h; for (c in 0 until h) s += ow[wo + c].toDouble() * h2[c]; y[o] = (ymu[o] + gain[o].toDouble() * s * ysd[o]).toFloat() }
            val frame = nOut - lookAhead; if (frame >= 0) res.add(frame to y); nOut++                       // network row f is video frame f - lookAhead
        }
        d = nOut * 2 - c1Base; if (d > 0) { repeat(d) { c1.removeFirst() }; c1Base += d }
        val keep = max(0, min(buf.size, nMel * HOP - base)); if (keep > 0) { buf = buf.copyOfRange(keep, buf.size); base += keep }
        return res
    }
}

/** The lip model as the client uses it: with the silence gate (speech within 2 frames back / 3 ahead opens it at once), so the mouth rests when nobody speaks. */
public class LocalMotion(weights: AvatarPack, rest: FloatArray?) {
    internal val net = LipModel(weights)
    private val rest: FloatArray? = rest?.clone()
    /** Seconds the sound must be held back so that the lips are ready when it is heard: the look-ahead plus working time. */
    public val delay: Double = (net.lookAhead * 40 + 75 + 60) / 1000.0
    /** Loudness (RMS of a 40 ms frame, full scale 1) above which the silence gate opens the mouth. The web client's 0.012. */
    @Volatile public var gateThreshold: Double = 0.012
    /** How far the mouth moves away from rest: 1 = as the model says, below 1 smaller, above 1 larger. Applies with the gate (a rest pose). */
    @Volatile public var gain: Double = 1.0
    private var rms = DoubleArray(256); private var nRms = 0
    private var acc = FloatArray(0); private var gate = 0.0

    /** Start of a new stream. */
    public fun open() { net.reset(); nRms = 0; acc = FloatArray(0); gate = 0.0 }

    public fun push(pcm: FloatArray, offset: Int = 0, length: Int = pcm.size - offset): LipFrames? {
        // loudness per 40 ms frame, for the silence gate
        val a = FloatArray(acc.size + length); System.arraycopy(acc, 0, a, 0, acc.size); System.arraycopy(pcm, offset, a, acc.size, length)
        var o = 0
        while (o + 640 <= a.size) { var s = 0.0; for (i in 0 until 640) s += a[o + i].toDouble() * a[o + i]
            if (nRms == rms.size) rms = rms.copyOf(nRms * 2); rms[nRms++] = sqrt(s / 640); o += 640 }
        acc = a.copyOfRange(o, a.size)
        val out = net.push(pcm, offset, length); if (out.isEmpty()) return null
        val v = FloatArray(out.size * LipModel.KM)
        for ((i, fy) in out.withIndex()) {
            val (f, y) = fy
            if (rest != null) {
                var loud = 0.0; for (k in max(0, f - 2) until min(nRms, f + 4)) loud = max(loud, rms[k])
                val tgt = if (loud > gateThreshold) 1.0 else 0.0; gate = if (tgt > gate) tgt else max(0.0, gate - 0.17)
                val k = gate * gain
                for (j in 0 until LipModel.KM) y[j] = (rest[j] + k * (y[j].toDouble() - rest[j])).toFloat()
            }
            System.arraycopy(y, 0, v, i * LipModel.KM, LipModel.KM)
        }
        return LipFrames(out[0].first, v)
    }
}
