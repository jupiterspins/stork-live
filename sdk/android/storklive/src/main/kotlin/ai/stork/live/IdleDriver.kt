// What keeps the avatar alive before, between and after speech: the resting mouth, blinks, and the head movement.
// A port of the per-frame part of `_tick` and of `_headPose` in src/stork-live.js. One call to `tick` is one video frame (25 a second).
package ai.stork.live

import kotlin.math.PI
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt

/** How the head moves while the avatar is silent. While sound is heard she moves like a speaker in every mode. */
public enum class StorkLiveIdle {
    /** A slow, small sway and breathing (the default). */
    NATURAL,
    /** The head holds still; she only breathes and blinks. */
    STILL,
    /** The speaking head movement all the time, as before 0.2.2. */
    TRACK,
}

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
    /** How the head moves while she is silent. */
    @Volatile var idle: StorkLiveIdle = StorkLiveIdle.NATURAL
    // The track in idle.bin is a presenter's real head movement while TALKING. Played while the avatar is silent it looks like a person
    // speaking with the mouth shut, so it is used only while sound is heard; between sentences the head settles on the track's average pose.
    private val headMean = DoubleArray(7); private val headSd = DoubleArray(7)
    private val swayK = IntArray(21); private val swayW = DoubleArray(21); private val swayPh = DoubleArray(21)
    private val p = DoubleArray(7)
    var talk = 0.0; private set

    /** What the conversation is doing (listening: steadier head, nods and lifted eyes now and then; thinking: a look aside). */
    @Volatile var state: ConversationState = ConversationState.IDLE
    /** The system's "Remove animations": the head holds still (breathing and blinks only), no gestures, no speaking head movement. */
    @Volatile var reduceMotion = false
    private var lastState = ConversationState.IDLE
    private var listenK = 0.0                                  // 0..1, eased: how much the listening steadiness applies
    // one gesture at a time while listening: 1 = nod, 2 = eyes lifted (a brow-raise stand-in: this rig has no brow controls)
    private var gKind = 0; private var gStart = 0; internal val gesture: Int get() = gKind; private var gLen = 0; private var nextGesture = Int.MAX_VALUE
    // a look aside while thinking
    private var aStart = Int.MIN_VALUE / 2; private var aLen = 0; private var aDir = 1.0; private var nextAside = Int.MAX_VALUE
    /** pose units of a nod (pitch) and of a look aside (yaw): scaled to this presenter's own talking movement, within fixed bounds */
    internal val nodAmp: Double; internal val asideAmp: Double

    init {
        ke = eyeOpen.size
        if (rest.size < km || eyeClosed.size < ke || nHead <= 0 || head.size < nHead * 7) throw AvatarPackException("idle assets do not fit this avatar")
        if (avatar.has("rt_W")) {
            rtW = avatar.floats("rt_W"); rtPm = avatar.floats("rt_pred_mean"); rtGain = avatar.floats("rt_gain"); rtMean = avatar.floats("rt_mean")
            if (rtW.size < km * km + km || rtPm.size < km || rtGain.size < km || rtMean.size < km) throw AvatarPackException("translation table is too small")
        } else { rtW = null; rtPm = null; rtGain = null; rtMean = null }
        lastMouth = rest.copyOf(km); bs = FloatArray(km + ke)
        headI = floor(random() * (nHead - 600)).toInt(); if (headI < 0 || headI >= nHead) headI = 0
        for (i in 0 until nHead) for (k in 0 until 7) headMean[k] += head[i * 7 + k].toDouble() / nHead
        for (i in 0 until nHead) for (k in 0 until 7) { val d = head[i * 7 + k] - headMean[k]; headSd[k] += d * d / nHead }
        for (k in 0 until 7) headSd[k] = sqrt(headSd[k])
        // slow sway: per channel, three sines with periods of 6 to 23 seconds and random phases
        for (k in 0 until 7) for (j in 0 until 3) { val n = k * 3 + j; swayK[n] = k; swayW[n] = 2 * PI / (6 + random() * 17) / FPS; swayPh[n] = random() * 6.3 }
        // pose[0..2] are an axis-angle rotation times 5 (AvatarRig): 0.1 is about 1.1 degrees
        nodAmp = (1.5 * headSd[0]).coerceIn(0.08, 0.3); asideAmp = (2.5 * headSd[1]).coerceIn(0.25, 0.6)
    }

    /** Starts and ends the listening gestures and the looks aside. Called once per frame from [tick]. */
    private fun gestures(i: Int) {
        val st = state
        if (st != lastState) {
            lastState = st
            nextGesture = if (st == ConversationState.LISTENING) i + 20 + floor(random() * 40).toInt() else Int.MAX_VALUE
            nextAside = if (st == ConversationState.THINKING) i + 3 else Int.MAX_VALUE
            // a look aside under way when thinking ends turns back within 10 frames; a gesture under way finishes (it is short)
            if (st != ConversationState.THINKING && i - aStart < aLen) aLen = min(aLen, i - aStart + 10)
        }
        listenK += ((if (st == ConversationState.LISTENING) 1.0 else 0.0) - listenK) * 0.06
        if (reduceMotion) { gKind = 0; nextGesture = Int.MAX_VALUE; nextAside = Int.MAX_VALUE; aStart = Int.MIN_VALUE / 2; return }
        if (gKind != 0 && i - gStart >= gLen) gKind = 0
        if (st == ConversationState.LISTENING && gKind == 0 && i >= nextGesture) {
            gKind = if (random() < 0.65) 1 else 2; gStart = i; gLen = if (gKind == 1) 16 + floor(random() * 6).toInt() else 20 + floor(random() * 8).toInt()
            nextGesture = i + 62 + floor(random() * 88).toInt()                       // 2.5 to 6 s apart
        }
        if (st == ConversationState.THINKING && i >= nextAside) {
            aStart = i; aLen = 30 + floor(random() * 16).toInt(); aDir = if (random() < 0.5) -1.0 else 1.0
            nextAside = i + 100 + floor(random() * 75).toInt()                         // again after 4 to 7 s if still thinking
        }
    }

    /** 0..1..0 over a gesture of `len` frames that started at `start` (sin squared). */
    private fun bump(i: Int, start: Int, len: Int): Double = bump(i.toDouble(), start, len)
    private fun bump(i: Double, start: Int, len: Int): Double { val u = (i - start) / len; return if (u < 0 || u >= 1) 0.0 else sin(PI * u).let { it * it } }

    /** 0..1 for a look aside: eases in over 8 frames, holds, eases out over the last 10. */
    private fun aside(i: Int): Double {
        val d = i - aStart; if (d < 0 || d >= aLen) return 0.0
        val e = min(1.0, min(d / 8.0, (aLen - d) / 10.0))
        return e * e * (3 - 2 * e)
    }

    /** The resting mouth (this avatar's controls). */
    fun restMouth(): FloatArray = rest.copyOf(km)

    private fun retarget(m: FloatArray): FloatArray {   // first presenter's 16 mouth controls -> this avatar's
        val w = rtW ?: return m.copyOf(km)
        val o = FloatArray(km)
        for (j in 0 until km) { var s = w[km * km + j].toDouble(); for (i in 0 until km) s += m[i].toDouble() * w[i * km + j]; o[j] = (rtMean!![j] + (s - rtPm!![j]) * rtGain!![j]).toFloat() }
        return o
    }

    /**
     * Frame number `i` since the avatar started. `mouth`: the speech frame due now (the first presenter's mouth controls), or null when there is none.
     * `heard`: sound is being heard now (held 0.6 s over short pauses by the caller). Fills [bs] and [pose].
     */
    fun tick(i: Int, mouth: FloatArray?, heard: Boolean = false) {
        // mouth: the speech frame due now if it has arrived, else ease back to rest
        if (mouth != null && mouth.size >= km) { lastMouth = retarget(mouth); blend = min(1.0, blend + 0.34) } else blend = max(0.0, blend - 0.2)
        for (j in 0 until km) bs[j] = (rest[j] + blend * (lastMouth[j].toDouble() - rest[j])).toFloat()
        gestures(i)
        // eyes: a blink is four frames (closing, closed, opening, nearly open), every 2.5 to 5 seconds; a little wider while the eyes are lifted
        val b = i - nextBlink; var w = if (b in 0..3) BLINK[b] else 0.0; if (b >= 4) nextBlink = i + 62 + floor(random() * 63).toInt()
        if (gKind == 2 && w == 0.0) w = -0.12 * bump(i, gStart, gLen)
        for (k in 0 until ke) bs[km + k] = (eyeOpen[k] + w * (eyeClosed[k].toDouble() - eyeOpen[k])).toFloat()
        // head: a looping track of real head movement while talking; a slow sway or stillness while silent
        headI = if (headI + 1 < nHead) headI + 1 else min(50, nHead - 1)
        headPose(i, heard)
    }

    // Drawing between the 25-a-second steps (as the web client 0.2.2): [step] runs once per 40 ms step (blinks, head pose, the
    // conversation gestures), [frame] once per drawn frame (up to 60 a second) and blends the last two head poses (nods and looks aside
    // included), the blink, the lifted eyes and the mouth by where the moment falls. The head is drawn 40 ms behind, which nobody sees,
    // and no longer moves in steps.
    private val poseA = FloatArray(7); private val poseB = FloatArray(7); private var stepped = false

    fun step(i: Int, heard: Boolean) {
        gestures(i)
        if (i - nextBlink >= 4) nextBlink = i + 62 + floor(random() * 63).toInt()
        headI = if (headI + 1 < nHead) headI + 1 else min(50, nHead - 1)
        headPose(i, heard)
        if (stepped) System.arraycopy(poseB, 0, poseA, 0, 7) else System.arraycopy(pose, 0, poseA, 0, 7)
        System.arraycopy(pose, 0, poseB, 0, 7); stepped = true
    }

    /** `fr`: how far this moment is past step `i` (0 to 1). `mouth`: the (smoothed) mouth now, or null. `dtMs`: since the last drawn frame. Fills [bs] and [pose]. */
    fun frame(i: Int, fr: Double, mouth: FloatArray?, dtMs: Double) {
        val k = dtMs / 40
        if (mouth != null && mouth.size >= km) { lastMouth = retarget(mouth); blend = min(1.0, blend + 0.34 * k) } else blend = max(0.0, blend - 0.2 * k)
        for (j in 0 until km) bs[j] = (rest[j] + blend * (lastMouth[j].toDouble() - rest[j])).toFloat()
        val b0 = i - nextBlink; val b1 = b0 + 1
        val w0 = if (b0 in 0..3) BLINK[b0] else 0.0; val w1 = if (b1 in 0..3) BLINK[b1] else 0.0; var w = w0 + fr * (w1 - w0)
        if (gKind == 2 && w == 0.0) w = -0.12 * bump(i + fr, gStart, gLen)        // the lifted eyes, blended too (never during a blink)
        for (q in 0 until ke) bs[km + q] = (eyeOpen[q] + w * (eyeClosed[q].toDouble() - eyeOpen[q])).toFloat()
        for (q in 0 until 7) pose[q] = (poseA[q] + fr * (poseB[q] - poseA[q])).toFloat()
    }

    private fun headPose(i: Int, heard0: Boolean) {
        val o = headI * 7; val calm = reduceMotion; val mode = if (calm) StorkLiveIdle.STILL else idle; val heard = heard0 && !calm
        if (mode == StorkLiveIdle.TRACK) { System.arraycopy(head, o, pose, 0, 7); addGestures(i); return }
        val target = if (heard) 1.0 else 0.0
        talk += (target - talk) * (if (heard) 0.07 else 0.035)                 // about 0.6 s into talking, 1.2 s back to listening
        val t = talk * talk * (3 - 2 * talk)                                   // eased
        // breathing: about 15 breaths a minute, a fraction of a degree of pitch and a little rise
        val br = sin(2 * PI * 0.25 * i / FPS)
        // sway at 18% of the talking movement; listening (looking at the camera) a third of that
        val still = mode == StorkLiveIdle.STILL; val amp = if (still) 0.0 else 0.18 * (1 - 0.65 * listenK)
        for (k in 0 until 7) p[k] = headMean[k]
        if (amp > 0) for (n in 0 until 21) p[swayK[n]] += amp * headSd[swayK[n]] * 0.8 * sin(swayW[n] * i + swayPh[n])
        p[0] += br * 0.012 * (if (still) 0.6 else 1.0); p[4] += br * 0.006 * (if (still) 0.6 else 1.0)
        for (k in 0 until 7) pose[k] = (p[k] + t * (head[o + k] - p[k])).toFloat()
        addGestures(i)
    }

    private fun addGestures(i: Int) {
        if (gKind == 1) pose[0] += (nodAmp * bump(i, gStart, gLen)).toFloat()
        val a = aside(i)
        if (a > 0) { pose[1] += (aDir * asideAmp * a).toFloat(); pose[0] -= (0.4 * nodAmp * a).toFloat() }
    }

    private val BLINK = doubleArrayOf(0.55, 1.0, 0.75, 0.25)
}
