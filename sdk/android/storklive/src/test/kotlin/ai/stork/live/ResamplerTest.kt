package ai.stork.live

import org.junit.Assert.assertEquals
import org.junit.Test
import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.min
import kotlin.math.sin

/** The resampler with its filter worked out ahead gives what the plain formula gives, in pieces of any size. */
class ResamplerTest {
    private fun plain(x: FloatArray, inRate: Int, outRate: Int): List<Float> {
        val step = inRate.toDouble() / outRate; val fc = min(1.0, outRate.toDouble() / inRate); val half = ceil(8 / fc).toInt(); val out = ArrayList<Float>()
        while (true) {
            val c = out.size * step; val c0 = floor(c + 1e-9).toInt(); if (c0 + half >= x.size) return out
            var s = 0.0
            for (j in maxOf(0, c0 - half + 1)..(c0 + half)) { val u = j - c; val a = PI * u * fc; s += x[j] * (if (a == 0.0) 1.0 else sin(a) / a) * (0.5 + 0.5 * cos(PI * u / half)) * fc }
            out.add(s.toFloat())
        }
    }

    @Test fun matchesThePlainFormula() {
        for ((i, o) in listOf(24000 to 16000, 48000 to 16000, 44100 to 16000, 22050 to 16000, 8000 to 16000, 16000 to 24000, 23999 to 16000)) {
            val x = FloatArray(i / 2) { (0.4 * sin(2 * PI * 310 * it / i) + 0.2 * sin(2 * PI * 2900 * it / i)).toFloat() }
            val want = plain(x, i, o); val r = Resampler(i, o); val got = ArrayList<Float>(); var at = 0; var k = 0
            while (at < x.size) { val n = min(intArrayOf(1, 7, 480, 1023, 6000)[k++ % 5], x.size - at); got.addAll(r.push(x, at, n).toList()); at += n }
            assertEquals("$i to $o: samples", want.size, got.size)
            for (n in want.indices) assertEquals("$i to $o, sample $n", want[n], got[n], 1e-5f)
        }
    }
}
