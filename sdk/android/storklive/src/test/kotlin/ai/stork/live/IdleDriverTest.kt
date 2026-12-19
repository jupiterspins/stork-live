package ai.stork.live

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.sqrt

/** The head between and during speech, as `_headPose` in src/stork-live.js (web 0.2.1). */
class IdleDriverTest {
    // the bundled idle assets stand in for the avatar too: a first-presenter face takes its rest and eye shapes from them
    private val idle = AvatarPack.fromFiles(File("src/main/assets/storklive/idle").path)
    private val head = idle.floats("head")

    private fun rnd(): () -> Double { var s = 0.123; return { s = (s * 9301 + 0.49297) % 1.0; s } }
    private fun run(mode: StorkLiveIdle, frames: Int = 500, heard: (Int) -> Boolean): Pair<List<FloatArray>, List<FloatArray>> {
        val d = IdleDriver(idle, idle, 16, rnd()).also { it.idle = mode }
        val r = IdleDriver(idle, idle, 16, rnd()).also { it.idle = StorkLiveIdle.TRACK }   // same random stream: the same track rows
        val poses = ArrayList<FloatArray>(); val track = ArrayList<FloatArray>()
        for (i in 0 until frames) { d.tick(i, null, heard(i)); poses.add(d.pose.clone()); r.tick(i, null); track.add(r.pose.clone()) }
        return poses to track
    }
    private fun deg(x: Float) = x / 5.0 * 180 / PI
    private fun step(a: FloatArray, b: FloatArray) = sqrt((0 until 3).sumOf { k -> (deg(b[k]) - deg(a[k])).let { it * it } })
    private fun speed(p: List<FloatArray>, from: Int, to: Int) = (from + 1 until to).sumOf { step(p[it - 1], p[it]) } / (to - from - 1) * IdleDriver.FPS

    @Test fun trackModeIsTheOldHeadTrack() {
        val d = IdleDriver(idle, idle, 16, { 0.5 }).also { it.idle = StorkLiveIdle.TRACK }   // head starts at floor(0.5 * (2500 - 600)) = 950
        d.tick(0, null, heard = false); assertArrayEquals(head.copyOfRange(951 * 7, 952 * 7), d.pose, 0f)
        d.tick(1, null, heard = true); assertArrayEquals(head.copyOfRange(952 * 7, 953 * 7), d.pose, 0f)
    }

    @Test fun drawnFramesBlendBetweenSteps() {
        val d = IdleDriver(idle, idle, 16, { 0.5 }).also { it.idle = StorkLiveIdle.TRACK }
        d.step(0, false); d.step(1, false)                                                   // head rows 951, 952
        d.frame(1, 0.5, null, 20.0)
        for (q in 0 until 7) assertEquals(head[951 * 7 + q] + 0.5f * (head[952 * 7 + q] - head[951 * 7 + q]), d.pose[q], 1e-6f)
        // the mouth moves by 0.34 per 40 ms, so half that in 20 ms
        val rest = idle.floats("rest"); val m = rest.copyOf(16); m[0] = rest[0] - 3
        d.frame(1, 0.5, m, 20.0)
        assertEquals((rest[0] + 0.17 * (m[0] - rest[0])).toFloat(), d.bs[0], 1e-5f)
    }

    @Test fun silentHeadHardlyMoves() {
        val t = speed(run(StorkLiveIdle.TRACK) { false }.first, 0, 500)
        val n = speed(run(StorkLiveIdle.NATURAL) { false }.first, 0, 500)
        val s = speed(run(StorkLiveIdle.STILL) { false }.first, 0, 500)
        println("silent head speed, deg/s: track $t natural $n still $s")
        assertTrue(t > 3); assertTrue(n < 1); assertTrue(s < n); assertTrue(s < 0.3)
    }

    @Test fun heardSoundFollowsTheTrackAndSettlesAfter() {
        val (p, tr) = run(StorkLiveIdle.NATURAL) { it in 100 until 300 }
        for (i in 150 until 300) for (k in 0 until 7) assertEquals(tr[i][k], p[i][k], 0.02f * max(1f, abs(tr[i][k])))
        assertTrue(speed(p, 400, 500) < 1)
        val trackMax = (1 until 500).maxOf { i -> (0 until 3).maxOf { k -> abs(deg(tr[i][k]) - deg(tr[i - 1][k])) } }
        for (i in 90 until 400) assertTrue("jump at frame $i", (0 until 3).maxOf { k -> abs(deg(p[i][k]) - deg(p[i - 1][k])) } <= trackMax + 0.5)
    }
}
