// How many pictures a second the view asks for: the upstream 0.2.3 fallback for a phone that misses 40 ms steps (30 a second after two
// misses, one picture per step after six), combined with the 0.3.0 cap for heat and battery saver as min(cap, fallback).
//
// A miss is a gap of 2 to 5 steps between two drawn steps (a longer gap is a pause, not slowness). Misses are ignored for [GRACE_S] seconds
// after an avatar loads, after the view resumes (lifecycle, back from the background) and after the phone cools down (start-up hitches
// are not slowness), and while the rate is capped below 25 on purpose (skipping steps is expected then). Every [DECAY_S] seconds without
// a miss one miss is forgotten, so a phone that had a bad moment climbs back to the full rate.
package ai.stork.live

internal class FramePacing {
    companion object { const val GRACE_S = 3.0; const val DECAY_S = 10.0 }

    @Volatile var missed: Int = 0; private set
    @Volatile private var graceUntil = Double.NEGATIVE_INFINITY
    private var lastChange = 0.0

    /** Misses are not counted until `now + GRACE_S` (seconds on any steady clock). Any thread. */
    fun startGrace(now: Double) { graceUntil = now + GRACE_S; synchronized(this) { lastChange = now } }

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
