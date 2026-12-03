package ai.stork.live

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin

/**
 * The Kotlin lip model against the web client's (src/local-motion.js). The reference track was made with
 *   node sdk/swift/Tools/lip-reference.mjs --chunk 1024 --out sdk/android/storklive/src/test/resources/lip-reference-sample-1024.json
 * which runs the JavaScript model, untouched, over examples/sample.wav in pieces of 1,024 samples.
 */
class LipModelTest {
    private val repo = File(System.getProperty("storklive.repo") ?: "../../..")
    private val weights by lazy { AvatarPack.fromFiles(File(repo, "assets/motion").path) }
    private val rest by lazy { AvatarPack.fromFiles(File(repo, "assets/idle").path).floats("rest") }
    private val wav by lazy { readWav(File(repo, "examples/sample.wav").readBytes()) }
    @Suppress("UNCHECKED_CAST")
    private val reference by lazy { Json.parse(javaClass.getResourceAsStream("/lip-reference-sample-1024.json")!!.readBytes().toString(Charsets.UTF_8)) as Map<String, Any?> }

    private fun run(chunk: Int, gated: Boolean): List<Pair<Int, FloatArray>> {
        val pcm = wav.first; val out = ArrayList<Pair<Int, FloatArray>>()
        if (gated) {
            val lm = LocalMotion(weights, rest); lm.open()
            var o = 0; while (o < pcm.size) { val n = min(chunk, pcm.size - o); lm.push(pcm, o, n)?.let { f -> for (i in 0 until f.count) out.add(f.firstFrame + i to f.controls.copyOfRange(i * 16, i * 16 + 16)) }; o += n }
        } else {
            val net = LipModel(weights)
            var o = 0; while (o < pcm.size) { val n = min(chunk, pcm.size - o); out.addAll(net.push(pcm, o, n)); o += n }
        }
        return out
    }

    private fun compare(kind: String, mine: List<Pair<Int, FloatArray>>): Double {
        val ref = reference[kind] as List<*>
        assertEquals("$kind: frame count", ref.size, mine.size)
        var mx = 0.0; var sum = 0.0; var range = 0.0
        for (i in ref.indices) {
            val r = ref[i] as Map<*, *>; assertEquals((r["f"] as Double).toInt(), mine[i].first)
            val y = r["y"] as List<*>
            for (j in 0 until 16) { val d = abs((y[j] as Double) - mine[i].second[j]); mx = max(mx, d); sum += d; range = max(range, abs(y[j] as Double)) }
        }
        println("lip model vs JavaScript, $kind: ${ref.size} frames x 16 controls; largest absolute difference ${"%.3e".format(mx)}; mean ${"%.3e".format(sum / (ref.size * 16))}; largest control value ${"%.2f".format(range)}")
        return mx
    }

    @Test fun matchesTheJavaScriptModelOnTheSampleSentence() {
        assertEquals(16000, wav.second); assertEquals(2, LipModel(weights).lookAhead)
        assertEquals((reference["samples"] as Double).toInt(), wav.first.size)
        val t0 = System.nanoTime(); val raw = run(1024, false); val ms = (System.nanoTime() - t0) / 1e6
        println("Kotlin model on this JVM: ${"%.1f".format(ms / (wav.first.size / 16000.0))} ms per second of speech (first run, not warmed up)")
        assertTrue("raw track differs by more than 1e-3", compare("raw", raw) <= 1e-3)
        assertTrue("gated track differs by more than 1e-3", compare("gated", run(1024, true)) <= 1e-3)
    }

    @Test fun pieceSizeDoesNotChangeTheResult() {
        val a = run(1024, true)
        for (chunk in intArrayOf(160, 777, 4096, wav.first.size)) {
            val b = run(chunk, true); assertEquals(a.size, b.size)
            for (i in a.indices) { assertEquals(a[i].first, b[i].first); for (j in 0 until 16) assertEquals("chunk $chunk frame $i control $j", a[i].second[j], b[i].second[j], 0f) }
        }
    }

    @Test fun delayFollowsTheWebRule() {
        assertEquals(0.215, LocalMotion(weights, rest).delay, 1e-12)   // (lookAhead * 40 + 75 + 60) / 1000
    }

    @Test fun resamplerKeepsATone() {
        // 440 Hz at 48 kHz and at 24 kHz -> 16 kHz, in uneven pieces; compare with the tone it should be (the filter delays by 8 output-rate periods at most)
        for (rate in intArrayOf(48000, 24000, 44100, 8000)) {
            val x = FloatArray(rate) { (0.5 * sin(2 * PI * 440 * it / rate)).toFloat() }
            val r = Resampler(rate, 16000); val out = ArrayList<Float>(); var o = 0; var piece = 37
            while (o < x.size) { val n = min(piece, x.size - o); r.push(x, o, n).forEach { out.add(it) }; o += n; piece = piece * 3 % 1000 + 1 }
            assertTrue("rate $rate: ${out.size} samples", abs(out.size - 16000) < 40)
            var worst = 0.0
            for (i in 200 until out.size - 200) worst = max(worst, abs(out[i] - 0.5 * sin(2 * PI * 440 * i / 16000.0)))
            assertTrue("rate $rate: off by $worst", worst < 0.01)
        }
        val same = Resampler(16000, 16000).push(floatArrayOf(1f, 2f, 3f)); assertEquals(3, same.size)
    }
}
