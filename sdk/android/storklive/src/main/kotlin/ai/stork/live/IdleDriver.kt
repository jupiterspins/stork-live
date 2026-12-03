// What keeps the avatar alive before, between and after speech: the resting mouth, blinks, and a looping track of real head movement.
// A port of the per-frame part of `_tick` in src/stork-live.js. One call to `tick` is one video frame (25 a second).
package ai.stork.live

import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

internal class IdleDriver(avatar: AvatarPack, idle: AvatarPack, mouthControls: Int = 16, private val random: () -> Double = { Math.random() }) {
    companion object { const val FPS = 25.0 }

    val km = mouthControls
    val ke: Int
    private val rest: FloatArray = if (avatar.has("rt_rest")) avatar.floats("rt_rest") else idle.floats("rest")
    private val eyeOpen: FloatArray = if (avatar.has("rt_eye_open")) avatar.floats("rt_eye_open") else idle.floats("eye_open")
    private val eyeClosed: FloatArray = if (avatar.has("rt_eye_closed")) avatar.floats("rt_eye_closed") else idle.floats("eye_closed")
    private val head: FloatArray = idle.floats("head")
    private val nHead: Int = idle.shape("head")[0]
    // An avatar other than the first presenter carries a translation table: motion is always made for the first presenter's controls.
    private val rtW: FloatArray?; private val rtPm: FloatArray?; private val rtGain: FloatArray?; private val rtMean: FloatArray?
    private var blend = 0.0
    private var lastMouth: FloatArray
    private var nextBlink = 40
    private var headI: Int

    /** the controls of the frame last made: mouth then eyes */
    val bs: FloatArray
    /** the 7 head-pose numbers of the frame last made */
    val pose = FloatArray(7)

    init {
        ke = eyeOpen.size
        if (rest.size < km || eyeClosed.size < ke || nHead <= 0 || head.size < nHead * 7) throw AvatarPackException("idle assets do not fit this avatar")
        if (avatar.has("rt_W")) {
            rtW = avatar.floats("rt_W"); rtPm = avatar.floats("rt_pred_mean"); rtGain = avatar.floats("rt_gain"); rtMean = avatar.floats("rt_mean")
            if (rtW.size < km * km + km || rtPm.size < km || rtGain.size < km || rtMean.size < km) throw AvatarPackException("translation table is too small")
        } else { rtW = null; rtPm = null; rtGain = null; rtMean = null }
        lastMouth = rest.copyOf(km); bs = FloatArray(km + ke)
        headI = floor(random() * (nHead - 600)).toInt(); if (headI < 0 || headI >= nHead) headI = 0
    }

    /** The resting mouth (this avatar's controls). */
    fun restMouth(): FloatArray = rest.copyOf(km)

    private fun retarget(m: FloatArray): FloatArray {   // first presenter's 16 mouth controls -> this avatar's
        val w = rtW ?: return m.copyOf(km)
        val o = FloatArray(km)
        for (j in 0 until km) { var s = w[km * km + j].toDouble(); for (i in 0 until km) s += m[i].toDouble() * w[i * km + j]; o[j] = (rtMean!![j] + (s - rtPm!![j]) * rtGain!![j]).toFloat() }
        return o
    }

    /** Frame number `i` since the avatar started. `mouth`: the speech frame due now (the first presenter's mouth controls), or null when there is none. Fills [bs] and [pose]. */
    fun tick(i: Int, mouth: FloatArray?) {
        // mouth: the speech frame due now if it has arrived, else ease back to rest
        if (mouth != null && mouth.size >= km) { lastMouth = retarget(mouth); blend = min(1.0, blend + 0.34) } else blend = max(0.0, blend - 0.2)
        for (j in 0 until km) bs[j] = (rest[j] + blend * (lastMouth[j].toDouble() - rest[j])).toFloat()
        // eyes: a blink is four frames (closing, closed, opening, nearly open), every 2.5 to 5 seconds
        val b = i - nextBlink; val w = if (b in 0..3) BLINK[b] else 0.0; if (b >= 4) nextBlink = i + 62 + floor(random() * 63).toInt()
        for (k in 0 until ke) bs[km + k] = (eyeOpen[k] + w * (eyeClosed[k].toDouble() - eyeOpen[k])).toFloat()
        // head: a looping track of real head movement
        headI = if (headI + 1 < nHead) headI + 1 else min(50, nHead - 1)
        System.arraycopy(head, headI * 7, pose, 0, 7)
    }

    private val BLINK = doubleArrayOf(0.55, 1.0, 0.75, 0.25)
}
