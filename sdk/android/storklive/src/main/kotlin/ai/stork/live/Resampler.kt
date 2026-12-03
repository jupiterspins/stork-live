// Mono sample-rate conversion to the lip model's 16 kHz, streaming (pieces of any size), with a windowed-sinc filter.
// The web client lets the browser's AudioContext({ sampleRate: 16000 }) do this.
package ai.stork.live

import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.min
import kotlin.math.sin

internal class Resampler(val inRate: Int, val outRate: Int) {
    private val step = inRate.toDouble() / outRate          // input samples per output sample
    private val fc = min(1.0, outRate.toDouble() / inRate)  // cutoff relative to the input's Nyquist frequency
    private val half = ceil(8 / fc).toInt()                 // taps on each side of the centre
    private var buf = FloatArray(0); private var base = 0L   // input not yet finished with; base = stream index of buf[0]
    private var nOut = 0L

    init { require(inRate > 0 && outRate > 0) { "bad sample rate" } }

    fun reset() { buf = FloatArray(0); base = 0; nOut = 0 }

    /** The next piece of input; returns the output samples that became computable. The filter delays the sound by `8 / min(inRate, outRate)` seconds. */
    fun push(pcm: FloatArray, offset: Int = 0, length: Int = pcm.size - offset): FloatArray {
        if (inRate == outRate) return pcm.copyOfRange(offset, offset + length)
        val nb = FloatArray(buf.size + length); System.arraycopy(buf, 0, nb, 0, buf.size); System.arraycopy(pcm, offset, nb, buf.size, length); buf = nb
        val end = base + buf.size
        val out = FloatArray((buf.size / step).toInt() + 2); var n = 0
        while (true) {
            val c = nOut * step; val c0 = floor(c).toLong()
            if (c0 + half >= end) break                       // needs input up to c0 + half
            var s = 0.0
            for (j in (c0 - half + 1)..(c0 + half)) {
                if (j < base) continue                        // before the stream began: silence
                val u = j - c; val x = u * fc
                val sinc = if (x == 0.0) 1.0 else sin(PI * x) / (PI * x)
                val win = 0.5 + 0.5 * cos(PI * u / half)      // Hann over [-half, half]
                s += buf[(j - base).toInt()] * sinc * win * fc
            }
            if (n == out.size) break
            out[n++] = s.toFloat(); nOut++
        }
        val keep = (floor(nOut * step).toLong() - half + 1 - base).coerceIn(0L, buf.size.toLong()).toInt()
        if (keep > 0) { buf = buf.copyOfRange(keep, buf.size); base += keep }
        return if (n == out.size) out else out.copyOf(n)
    }
}
