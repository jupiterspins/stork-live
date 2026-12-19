// How many pictures a second the view asks for: the upstream 0.2.3 fallback for a phone that misses 40 ms steps (30 a second after two
// misses, one picture per step after six), combined with the 0.3.0 cap for heat and battery saver as min(cap, fallback).
//
// A miss is a gap of 2 to 5 steps between two drawn steps (a longer gap is a pause, not slowness). Misses are ignored for [GRACE_S] seconds
// after an avatar loads, after the view resumes (lifecycle, back from the background) and after the phone cools down (start-up hitches
// are not slowness), and while the rate is capped below 25 on purpose (skipping steps is expected then). Every [DECAY_S] seconds without
// a miss one miss is forgotten, so a phone that had a bad moment climbs back to the full rate.
package ai.stork.live

import kotlin.math.floor

internal class FramePacing {
    companion object { const val GRACE_S = 3.0; const val DECAY_S = 10.0 }

    @Volatile var missed: Int = 0; private set
    @Volatile private var graceUntil = Double.NEGATIVE_INFINITY
    private var lastChange = 0.0

    /** Misses are not counted until `now + GRACE_S` (seconds on any steady clock). Any thread. */
    fun startGrace(now: Double) { graceUntil = now + GRACE_S; synchronized(this) { lastChange = now } }

    /** A fresh start (a new avatar, the view resumed): misses are forgotten and not counted until `now + GRACE_S`. Any thread. */
    fun reset(now: Double) { synchronized(this) { missed = 0 }; startGrace(now) }

    /** A new step was drawn `gap` steps after the previous one. `counting`: false while the rate is capped below 25 on purpose. True when the fallback changed. */
    fun stepped(gap: Int, now: Double, counting: Boolean = true): Boolean = synchronized(this) {
        val before = fallback
        if (counting && now >= graceUntil && gap in 2..5) { missed++; lastChange = now }
        else if (missed > 0 && now - lastChange >= DECAY_S) { missed--; lastChange = now }
        fallback != before
    }

    /** The cap the misses impose: 0 (none), 30, or 25 (one picture per step). */
    val fallback: Int get() { val m = missed; return if (m >= 6) 25 else if (m >= 2) 30 else 0 }

    /** The rate to ask for: `maxFps` (25..120), at most the fallback, and at most `degradedFps` while degraded. */
    fun target(maxFps: Int, degraded: Boolean, degradedFps: Int): Int {
        var fps = maxFps.coerceIn(25, 120)
        val f = fallback; if (f > 0) fps = minOf(fps, f)
        if (degraded) fps = minOf(fps, degradedFps.coerceAtLeast(1))
        return fps
    }
}

/**
 * The drawing thread's clock: the avatar's motion steps 25 times a second ([FPS]); pictures are drawn when [DrawGate] asks for them.
 * A picture that comes after more than one step (a rate below 25, a hitch) stands for every step it passed, up to [MAX_STEPS]: those
 * steps are counted (spoken time, lip counters) and stepped through (blinks, head, gestures) as if they had been drawn.
 */
internal class StepClock {
    companion object { const val FPS = 25.0; const val MAX_STEPS = 25 }

    /** The time line's origin (System.nanoTime), 0 before the first avatar. */
    @Volatile var t0: Long = 0L; private set
    /** The step at the last [tick] and how far into it (0 until 1). */
    var i: Int = 0; private set
    var fr: Double = 0.0; private set
    /** The last tick began step [i]. */
    var newStep: Boolean = false; private set
    /** Steps since the step before (0 inside the same step, 1 normally, more after a gap; -1 for the first tick after a start or resume). */
    var gap: Int = -1; private set
    /** Steps the last tick stands for: 0 inside the same step, else 1 plus the steps passed without a picture (at most [MAX_STEPS]). */
    var steps: Int = 0; private set
    private var shown = -1
    @Volatile private var resyncAsked = false

    /** A time line from `t0Ns` (drawing thread). */
    fun restart(t0Ns: Long) { t0 = t0Ns; shown = -1; resyncAsked = false }
    /** Drawing again after a pause (any thread): the next tick starts afresh, so the pause is neither a gap nor counted. */
    fun resync() { resyncAsked = true }

    /** A picture at `nowNs` (drawing thread). */
    fun tick(nowNs: Long) {
        if (resyncAsked) { resyncAsked = false; shown = -1 }
        val x = (nowNs - t0) / 1e9 * FPS; val k = floor(x).toInt()
        i = k; fr = x - k; newStep = k != shown
        gap = if (shown >= 0) k - shown else -1
        steps = if (!newStep) 0 else if (gap < 1) 1 else minOf(MAX_STEPS, gap)
        if (newStep) shown = k
    }
}

/**
 * The main thread's half: at each display tick (Choreographer), whether to ask for a picture. `fps` 25 means one picture per step (the
 * first tick of each); any other rate keeps at least 1/fps between pictures, 2 ms early counting as in time (the web client's rule).
 */
internal class DrawGate {
    private var lastRequest = Long.MIN_VALUE / 2; private var requested = Int.MIN_VALUE

    fun want(frameTimeNs: Long, t0: Long, fps: Int): Boolean {
        if (fps == 25) {
            val i = floor((frameTimeNs - t0) / 1e9 * StepClock.FPS).toInt()
            if (i == requested) return false
            requested = i; lastRequest = frameTimeNs; return true
        }
        val gap = 1e9 / fps.coerceAtLeast(1)
        if (frameTimeNs - lastRequest < gap - 2_000_000) return false
        lastRequest = frameTimeNs; return true
    }

    /** When the next picture is due at `fps` (for a delayed callback at a low rate). */
    fun nextDue(fps: Int): Long = lastRequest + (1e9 / fps.coerceAtLeast(1)).toLong()
}
