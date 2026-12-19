package ai.stork.live

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin

/** The merge of upstream 0.2.3 (smoothing, up to 60 fps, missed-step fallback) with 0.3.0 (heat cap, host audio, conversation gestures). */
class FramePacingTest {

    /** Steps 25 a second from `from` for `seconds`, each `gap` steps after the last; returns the clock. */
    private fun run(p: FramePacing, from: Double, seconds: Double, gap: Int = 1, counting: Boolean = true): Double {
        var t = from
        while (t < from + seconds) { t += gap / 25.0; p.stepped(gap, t, counting) }
        return t
    }

    @Test fun missesAreIgnoredForThreeSecondsAfterLoadOrResume() {
        val p = FramePacing()
        p.startGrace(100.0)
        for (k in 0 until 10) p.stepped(3, 100 + k * 0.25)                     // load-time hitches, all within 3 s
        assertEquals(0, p.missed); assertEquals(0, p.fallback)
        p.stepped(3, 103.1); p.stepped(3, 103.2)
        assertEquals(2, p.missed); assertEquals(30, p.fallback)
        p.startGrace(200.0)                                                   // resumed: a new grace period
        for (k in 0 until 10) p.stepped(2, 200 + k * 0.2)
        assertEquals(2, p.missed)
    }

    @Test fun onlyGapsOfTwoToFiveStepsAreMisses() {
        val p = FramePacing()
        listOf(1, 6, 10, 50, 1, 6).forEachIndexed { k, g -> p.stepped(g, 10 + k * 0.1) }
        assertEquals("a longer gap is a pause, not slowness", 0, p.missed)
        listOf(2, 3, 4, 5, 2, 5).forEachIndexed { k, g -> p.stepped(g, 11 + k * 0.1) }
        assertEquals(6, p.missed); assertEquals("six misses: one picture per step", 25, p.fallback)
        assertEquals(25, p.target(60, false, 20))
    }

    @Test fun oneMissIsForgottenEveryTenSecondsSoTheRateClimbsBack() {
        val p = FramePacing()
        for (k in 0 until 6) p.stepped(2, 10 + k * 0.1)
        assertEquals(25, p.fallback)
        var t = run(p, 10.5, 9.8)
        assertEquals("nothing forgotten before 10 s", 6, p.missed)
        t = run(p, t, 0.4); assertEquals(5, p.missed); assertEquals(30, p.fallback)
        t = run(p, t, 30.0); assertEquals(2, p.missed); assertEquals(30, p.fallback)
        t = run(p, t, 10.1); assertEquals(1, p.missed); assertEquals("back to the full rate", 0, p.fallback)
        assertEquals(60, p.target(60, false, 20))
        p.stepped(2, t + 0.04); run(p, t + 0.04, 9.5)                          // a new miss restarts the 10 s
        assertEquals(2, p.missed)
    }

    @Test fun heatCapAndFallbackCombineAsTheirMinimum() {
        val p = FramePacing()
        assertEquals(60, p.target(60, false, 20)); assertEquals(120, p.target(200, false, 20)); assertEquals(20, p.target(60, true, 20))
        run(p, 0.0, 5.0, gap = 2, counting = false)                           // capped below 25: skipped steps are expected, not misses
        assertEquals(0, p.missed)
        p.stepped(2, 6.0); p.stepped(2, 6.1)
        assertEquals(30, p.target(60, false, 20))
        assertEquals("min(cap, fallback)", 20, p.target(60, true, 20))
        assertEquals("min(cap, fallback)", 30, p.target(60, true, 45))
    }

    // ---- host audio gets the same smoothing, with no added delay

    private val assets = File("src/main/assets/storklive")
    private val motionPack by lazy { AvatarPack.fromFiles(File(assets, "motion").path) }
    private val idlePack by lazy { AvatarPack.fromFiles(File(assets, "idle").path) }

    @Test fun hostAudioMouthIsSmoothedAndBlendedWithoutDelay() {
        val now = longArrayOf(1_000_000_000L)
        val s = HostLipSession(LocalMotion(motionPack, idlePack.floats("rest")), clock = { now[0] }, startWorker = false)
        val rate = 48000; val n = rate * 2
        val pcm = FloatArray(n) { i -> val t = i.toDouble() / rate; (0.3 * (0.5 + 0.5 * sin(2 * PI * 3 * t)) * (sin(2 * PI * 140 * t) + 0.5 * sin(2 * PI * 280 * t))).toFloat() }
        val piece = rate / 100; var o = 0
        while (o < n) { s.push(pcm, o, piece, rate, 1); while (s.process()) { }; now[0] += 10_000_000L; o += piece }
        // the moment whose shown stream time is the middle of frame f's 40 ms: heard = latency + (f - 0.5) / 25 (heard time moves 1:1 with the clock)
        val ref = now[0] - 1_000_000_000L; val h = s.heardSeconds(ref)
        fun at(shown: Double): Long = ref + ((shown + s.latencySeconds - h) * 1e9).toLong()
        val f = 20; val mid = at((f - 0.5) / 25)
        val raw = s.mouth(mid, FloatArray(16))!!.copyOf()
        val prev = s.mouth(mid - 40_000_000L, FloatArray(16))!!.copyOf(); val next = s.mouth(mid + 40_000_000L, FloatArray(16))!!.copyOf()
        val s0 = s.smoothMouth(mid, 0.0, FloatArray(16))!!
        for (k in 0 until 16) assertEquals(raw[k], s0[k], 1e-4f)
        val sm = s.smoothMouth(mid, 0.2, FloatArray(16))!!
        for (k in 0 until 16) assertEquals(0.2f * prev[k] + 0.6f * raw[k] + 0.2f * next[k], sm[k], 1e-4f)
        // no added delay: whenever a step's own frame is due and made, the smoothed mouth is there too
        val into = FloatArray(16)
        for (j in 0 until 40) { val t = at(j * 0.013); if (s.mouth(t, into) != null) assertNotNull("at $j", s.smoothMouth(t, 0.2, FloatArray(16))) }
    }

    // ---- conversation gestures blend with the drawn frames

    @Test fun nodsAndLooksAsideSurviveTheBlendedDrawing() {
        fun go(state: ConversationState): Pair<DoubleArray, DoubleArray> {
            var seed = 0.321
            val d = IdleDriver(idlePack, idlePack, 16, { seed = (seed * 9301 + 0.49297) % 1.0; seed }).also { it.idle = StorkLiveIdle.STILL; it.state = state }
            val pitch = ArrayList<Double>(); val yaw = ArrayList<Double>(); var last = Double.NaN; var jump = 0.0
            for (i in 0 until 750) {
                d.step(i, false)
                for (fr in doubleArrayOf(0.0, 0.4, 0.8)) {
                    d.frame(i, fr, null, 16.0); pitch.add(d.pose[0].toDouble()); yaw.add(d.pose[1].toDouble())
                    if (!last.isNaN()) jump = maxOf(jump, abs(d.pose[1] - last)); last = d.pose[1].toDouble()
                }
            }
            assertTrue("no step in the head between drawn frames ($jump)", jump < 0.05)
            return pitch.toDoubleArray() to yaw.toDoubleArray()
        }
        fun spread(x: DoubleArray) = x.max() - x.min()
        val base = go(ConversationState.IDLE); val listen = go(ConversationState.LISTENING); val think = go(ConversationState.THINKING)
        assertTrue("listening: nods", spread(listen.first) > spread(base.first) * 3)
        assertTrue("thinking: a look aside", spread(think.second) > spread(base.second) * 3)
    }
}
