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
        // frame f is due (held for a step) while shown stream time is (f - 1)/25 .. f/25, so on average it is centred on f/25: the smoothed
        // mouth with w = 0 is exactly frame f at shown time f/25, `latencySeconds` (265 ms) after stream time f/25 was pushed (as before
        // 0.2.3, which showed it at the middle of its due time, 20 ms earlier). Heard time moves 1:1 with the clock here.
        assertEquals(0.265, s.latencySeconds, 1e-9)
        val ref = now[0] - 1_000_000_000L; val h = s.heardSeconds(ref)
        fun at(shown: Double): Long = ref + ((shown + s.latencySeconds - h) * 1e9).toLong()
        val f = 20; val mid = at((f - 0.5) / 25); val exact = at(f / 25.0)
        val raw = s.mouth(mid, FloatArray(16))!!.copyOf()
        val prev = s.mouth(mid - 40_000_000L, FloatArray(16))!!.copyOf(); val next = s.mouth(mid + 40_000_000L, FloatArray(16))!!.copyOf()
        val s0 = s.smoothMouth(exact, 0.0, FloatArray(16))!!
        for (k in 0 until 16) assertEquals(raw[k], s0[k], 1e-4f)
        val half = s.smoothMouth(mid, 0.0, FloatArray(16))!!                  // half a step earlier: half way from frame f - 1
        for (k in 0 until 16) assertEquals(0.5f * prev[k] + 0.5f * raw[k], half[k], 1e-4f)
        val sm = s.smoothMouth(exact, 0.2, FloatArray(16))!!
        for (k in 0 until 16) assertEquals(0.2f * prev[k] + 0.6f * raw[k] + 0.2f * next[k], sm[k], 1e-4f)
        // no added delay: whenever a step's own frame is due and made, the smoothed mouth is there too
        val into = FloatArray(16)
        for (j in 0 until 40) { val t = at(j * 0.013); if (s.mouth(t, into) != null) assertNotNull("at $j", s.smoothMouth(t, 0.2, FloatArray(16))) }
    }

    // ---- every 25 fps step is counted, whatever the drawing rate (review of 0.2.3)

    private class Sim(val steps: Int, val draws: Int, val visited: Int)

    /** Display ticks at `hz` for `seconds`; the gate asks for pictures at `fps`, each drawn 2 ms after its tick and ticking the step clock. */
    private fun simulate(hz: Double, fps: Int, seconds: Double = 20.0, phaseNs: Long = 13_700_000L): Sim {
        val clock = StepClock(); val gate = DrawGate(); val t0 = 5_000_000_000L; clock.restart(t0)
        var steps = 0; var draws = 0; var visited = 0; var k = 0L
        while (true) {
            val vsync = t0 + phaseNs + (k * 1e9 / hz).toLong(); k++
            if (vsync - t0 > seconds * 1e9) break
            if (!gate.want(vsync, t0, fps)) continue
            clock.tick(vsync + 2_000_000L); draws++; steps += clock.steps; if (clock.newStep) visited++
        }
        return Sim(steps, draws, visited)
    }

    @Test fun everyStepIsCountedAtEveryDrawingRateOn60And120HzScreens() {
        for (hz in doubleArrayOf(60.0, 120.0)) for (fps in intArrayOf(60, 30, 25, 20, 15)) {
            val r = simulate(hz, fps)
            assertEquals("steps counted per second at $fps on $hz Hz", 25.0, r.steps / 20.0, 0.051)
            assertEquals("pictures per second at $fps on $hz Hz", fps.toDouble(), r.draws / 20.0, 0.11)
            if (fps >= 25) assertEquals("every step has a picture at $fps on $hz Hz", r.steps, r.visited)
        }
    }

    @Test fun hostLipCountersDoNotLoseStepsAtTwentyPicturesASecond() {
        val now = longArrayOf(1_000_000_000L)
        val s = HostLipSession(LocalMotion(motionPack, idlePack.floats("rest")), clock = { now[0] }, startWorker = false)
        val rate = 48000; val n = rate * 3
        val pcm = FloatArray(n) { i -> val t = i.toDouble() / rate; (0.3 * (0.5 + 0.5 * sin(2 * PI * 3 * t)) * (sin(2 * PI * 140 * t) + 0.5 * sin(2 * PI * 280 * t))).toFloat() }
        val piece = rate / 100; var o = 0
        while (o < n) { s.push(pcm, o, piece, rate, 1); while (s.process()) { }; now[0] += 10_000_000L; o += piece }
        val ref = now[0] - 2_000_000_000L; val from = ref + ((s.latencySeconds - s.heardSeconds(ref) + 0.3) * 1e9).toLong(); val to = from + 1_600_000_000L
        val into = FloatArray(16)
        var d0 = s.drawn; var t = from
        while (t < to) { s.mouth(t, into); t += 40_000_000L }
        val reference = s.drawn - d0
        assertTrue("frames shown: $reference", reference > 30)
        // the same stretch at 20 pictures a second on a 60 Hz screen: the step clock counts the steps passed between pictures
        val clock = StepClock(); val gate = DrawGate(); clock.restart(from - 20_000_000L); d0 = s.drawn
        var v = from
        while (v < to) { if (gate.want(v, clock.t0, 20)) { clock.tick(v); if (clock.newStep) s.mouth(v, into, clock.steps) }; v += 16_666_667L }
        assertEquals(reference.toDouble(), (s.drawn - d0).toDouble(), 2.0)
    }

    // ---- counters start afresh on a load and on resume (review of 0.2.3)

    @Test fun missesAndTheStepClockStartAfreshOnLoadAndResume() {
        val p = FramePacing()
        for (k in 0 until 7) p.stepped(3, 10 + k * 0.1)
        assertEquals(25, p.fallback)
        p.reset(20.0)
        assertEquals(0, p.missed); assertEquals(0, p.fallback)
        p.stepped(3, 20.2); assertEquals("the grace period applies after a reset", 0, p.missed)
        // onPause / onResume 80-200 ms apart: the pause is neither a gap (a miss) nor counted steps
        val c = StepClock(); c.restart(1_000_000_000L)
        c.tick(1_010_000_000L); c.tick(1_050_000_000L); assertEquals(1, c.gap)
        c.resync()
        c.tick(1_210_000_000L)
        assertEquals(-1, c.gap); assertEquals(1, c.steps); assertTrue(c.newStep)
        c.tick(1_250_000_000L); assertEquals(1, c.gap)
    }

    // ---- managed speech: the mouth never runs backwards when the audio clock is re-read (review of 0.2.3)

    private class ClockedOut(override val sampleRate: Int) : PcmOut {
        @Volatile var frames = -1L; @Volatile var ns = 0L; @Volatile var written = 0L
        override fun play() {}
        override fun write(pcm: FloatArray, offset: Int, length: Int): Int { written += length; return length }
        override fun stop() {}
        override fun pause() {}
        override fun flush() {}
        override fun release() {}
        override fun setVolume(v: Float) {}
        override fun timestamp(out: LongArray): Boolean { if (frames < 0) return false; out[0] = frames; out[1] = ns; return true }
    }

    @Test fun managedMouthNeverRunsBackwardsWhenTheAudioClockStepsBack() {
        val lips = java.util.concurrent.Executors.newSingleThreadExecutor()
        var out: ClockedOut? = null
        val rate = 16000
        val sp = SpeechSession(LocalMotion(motionPack, idlePack.floats("rest")), lips, 0f, 0.2, { r -> ClockedOut(r).also { out = it } })
        val pcm = FloatArray(rate) { i -> val t = i.toDouble() / rate; (0.3 * (0.5 + 0.5 * sin(2 * PI * 3 * t)) * (sin(2 * PI * 140 * t) + 0.5 * sin(2 * PI * 280 * t))).toFloat() }
        sp.append(pcm, rate)                                                   // no finish(): the clock is re-read only while sound is still being handed over
        lips.submit {}.get()
        val o = out!!; val lead = (0.2 * rate).toLong()
        val deadline = System.nanoTime() + 5_000_000_000L
        while (o.written < lead + rate && System.nanoTime() < deadline) Thread.sleep(5)
        val t = System.nanoTime() + 1_000_000_000L
        o.frames = lead + rate / 2; o.ns = t                                   // 0.5 s heard at t
        val a = sp.smoothMouth(t, 0.0)!!.copyOf()
        val h1 = sp.heardSeconds(t + 90_000_000L); assertEquals(0.59, h1, 1e-6)
        val b = sp.smoothMouth(t + 90_000_000L, 0.0)!!.copyOf()
        // the clock is read again (more than 100 ms after the last reading) and says 0.55 s at t + 110 ms: 40 ms behind what was shown
        o.frames = lead + (0.55 * rate).toLong(); o.ns = t + 110_000_000L
        assertTrue(sp.heardSeconds(t + 110_000_000L) < h1)
        val c = sp.smoothMouth(t + 110_000_000L, 0.0)!!
        for (k in 0 until 16) assertEquals("held, not moved back", b[k], c[k], 0f)
        assertTrue("it did move before", (0 until 16).any { a[it] != b[it] })
        sp.stop(); lips.shutdownNow()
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
