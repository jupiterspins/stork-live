// Mono sample-rate conversion to the lip model's 16 kHz, streaming (pieces of any size), with a windowed-sinc filter.
// The web client lets the browser's AudioContext({ sampleRate: 16000 }) do this.
package ai.stork.live

import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.min
import kotlin.math.sin

internal class Resampler(val inRate: Int, val outRate: Int) {
    private val step = inRate.toDouble() / outRate          // input samples per output sample
    private val fc = min(1.0, outRate.toDouble() / inRate)  // cutoff relative to the input's Nyquist frequency
    private val half = ceil(8 / fc).toInt()                 // taps on each side of the centre
    // An output sample falls at one of only `phases` places between two input samples (2 for 24 kHz, 160 for 44.1 kHz), so the filter is
    // worked out once per place, not for every sample as up to 0.3.1.
    private val phases = outRate / gcd(inRate, outRate)
    private val taps: Array<DoubleArray>? = if (phases <= MAX_PHASES) Array(phases) { p -> weights((p.toLong() * inRate % outRate).toDouble() / outRate) } else null
    private var buf = FloatArray(0); private var base = 0L   // input not yet finished with; base = stream index of buf[0]
    private var nOut = 0L

    init { require(inRate > 0 && outRate > 0) { "bad sample rate" } }

    /** The filter for an output sample `frac` of an input sample after input sample c0: weights for c0 - half + 1 .. c0 + half. */
    private fun weights(frac: Double) = DoubleArray(2 * half) { i ->
        val u = i - half + 1 - frac; val x = u * fc
        val sinc = if (x == 0.0) 1.0 else sin(PI * x) / (PI * x)
        sinc * (0.5 + 0.5 * cos(PI * u / half)) * fc          // Hann over [-half, half]
    }

    private companion object {
        const val MAX_PHASES = 1024                           // an odd rate beyond this computes the filter per sample, as before
        fun gcd(a: Int, b: Int): Int = if (b == 0) a else gcd(b, a % b)
    }

    fun reset() { buf = FloatArray(0); base = 0; nOut = 0 }

    /** The next piece of input; returns the output samples that became computable. The filter delays the sound by `8 / min(inRate, outRate)` seconds. */
    fun push(pcm: FloatArray, offset: Int = 0, length: Int = pcm.size - offset): FloatArray {
        if (inRate == outRate) return pcm.copyOfRange(offset, offset + length)
        val nb = FloatArray(buf.size + length); System.arraycopy(buf, 0, nb, 0, buf.size); System.arraycopy(pcm, offset, nb, buf.size, length); buf = nb
        val end = base + buf.size
        val out = FloatArray((buf.size / step).toInt() + 2); var n = 0
        while (true) {
            val at = nOut * inRate; val c0 = at / outRate      // exact: the centre is c0 + (at % outRate) / outRate
            if (c0 + half >= end) break                       // needs input up to c0 + half
            val w = taps?.get((nOut % phases).toInt()) ?: weights((at % outRate).toDouble() / outRate)
            val first = c0 - half + 1; var s = 0.0
            for (i in (if (first < base) (base - first).toInt() else 0) until w.size) s += buf[(first + i - base).toInt()] * w[i]   // before the stream began: silence
            if (n == out.size) break
            out[n++] = s.toFloat(); nOut++
        }
        val keep = (nOut * inRate / outRate - half + 1 - base).coerceIn(0L, buf.size.toLong()).toInt()
        if (keep > 0) { buf = buf.copyOfRange(keep, buf.size); base += keep }
        return if (n == out.size) out else out.copyOf(n)
    }
}
