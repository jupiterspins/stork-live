// Speaking: sound goes to the lip model at once and to the loudspeaker a moment later, so the lips and the voice line up.
// A port of `speak` in src/stork-live.js, with AudioTrack where the web client uses Web Audio.
//
// Since 0.3.0 the sound is played at the rate it comes in (the first piece's rate; a later piece at another rate is converted to it),
// and only the lip model's copy is converted to 16 kHz. The output stream is a PcmOut (an AudioTrack, see AudioOut.kt) made by a
// factory, and audio focus is a FocusControl, so this file has no Android dependency and is unit-tested with fakes.
//
// The rule is the web client's: the model needs `delay` seconds of head start (its look-ahead plus its working time), so the sound is
// held back by `delay`, and video frame f is due when the listener hears stream time (f - 1) / 25. Here the hold-back is `delay` seconds
// of silence written to the AudioTrack ahead of the first sample, and "what the listener hears now" is read from the AudioTrack's own
// clock (AudioTrack.getTimestamp), which includes the output latency of the phone, of a Bluetooth headset, and any stall of the stream.
package ai.stork.live

import java.util.concurrent.ExecutorService
import java.util.concurrent.LinkedBlockingQueue
import kotlin.math.floor
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt

internal class SpeechSession(
    private val motion: LocalMotion, private val lips: ExecutorService, volume: Float, delaySeconds: Double?,
    private val outFactory: PcmOutFactory,
    private val focus: FocusControl? = null,
    /** called (any thread) when another app took the audio focus for good: the caller stops this session */
    private val onFocusLost: () -> Unit = {},
) {
    companion object {
        const val RATE = LipModel.SAMPLE_RATE; const val FPS = 25.0; private val END = FloatArray(0)
        /** Loudness above which a piece of sound counts as speech, and how long that holds over a pause. */
        const val SPEECH_LEVEL = 0.012; const val SPEECH_HOLD = 0.6
        /** volume while another app talks over us (focus lost, may duck) */
        const val DUCKED = 0.25f
    }

    /** Seconds the sound is held back. */
    val delay: Double = delaySeconds ?: motion.delay
    private var out: PcmOut? = null                               // made with the first piece, at its rate
    @Volatile private var outRate = 0
    private var lead = 0                                          // frames (at outRate) of silence ahead of sample 0
    private val queue = LinkedBlockingQueue<FloatArray>()
    private var writer: Thread? = null
    private val lock = Any()
    private val frames = HashMap<Int, FloatArray>()
    private var resampler: Resampler? = null                      // to 16 kHz, for the lip model
    private var playResampler: Resampler? = null                  // a piece at another rate than the first: to the output's rate
    @Volatile private var active = true
    @Volatile private var started = false
    @Volatile private var allWritten = false                      // a finite stream has been handed over in full
    @Volatile private var written = 0L                            // frames handed to the output, the silence included
    private var sent = 0L                                         // 16 kHz samples given to the model
    private var heard = 0L                                        // 16 kHz samples of the stream queued for playing
    private var total = -1L                                       // length of a finite stream (a file), once known, in 16 kHz samples
    private var modelMs = 0.0; private var modelSamples = 0L
    private var playStartNs = 0L
    private val ts = LongArray(2); private var anchorFrames = 0L; private var anchorNs = 0L; private var haveAnchor = false; private var anchorAtNs = 0L
    @Volatile private var paused = false; private var pausedPos = 0.0
    @Volatile private var volume = volume.coerceIn(0f, 1f); @Volatile private var ducked = false
    var drawn = 0; private set
    var late = 0; private set
    /** the number of the speech frame handed out last (-1: none yet) */
    @Volatile var lastFrame = -1; private set
    // loudness of what is queued, by 16 kHz stream position (head movement follows real speech, not an open stream); guarded by `lock`
    private var levelAt = LongArray(256); private var levelRms = DoubleArray(256); private var levelN = 0; private var levelRead = 0
    private var heardUntil = Double.NEGATIVE_INFINITY
    /** true when the last call of [mouth] fell inside the speech (its first sample is about to be heard, or has been): what the usage count goes by */
    @Volatile var due = false; private set

    init {
        lips.execute { synchronized(motion) { motion.open() } }
    }

    /** The output's sample rate (the first piece's), 0 before the first piece. */
    val sampleRate: Int get() = outRate

    private fun put(o: PcmOut, p: FloatArray) {
        var i = 0
        // in small pieces: a blocking write returns only when all of it is in, and `written` (which the clock is held to) must keep up with the sound
        while (i < p.size && active) { val w = o.write(p, i, min(512, p.size - i)); if (w <= 0) break; i += w; written += w }
    }

    private fun startOutput(rate: Int) {
        val o = outFactory.create(rate); out = o; outRate = rate
        lead = (delay * rate).roundToInt()
        o.setVolume(volume)
        focus?.let { f -> try { f.request { c -> onFocus(c) } } catch (e: Throwable) { } }
        writer = Thread({
            try {
                put(o, FloatArray(lead))
                while (active) {
                    val p = queue.take()
                    if (p === END) { allWritten = true; o.stop(); break }      // stop() lets the track play out what it holds (a last, partly filled buffer is not played otherwise)
                    put(o, p)
                }
            } catch (e: InterruptedException) { /* stopped */ } catch (e: IllegalStateException) { /* the track was released under us */ }
        }, "stork-live-audio").apply { isDaemon = true }
    }

    private fun onFocus(c: FocusChange) {
        if (!active) return
        when (c) {
            FocusChange.GAIN -> { ducked = false; out?.setVolume(volume); if (paused) resume() }
            FocusChange.DUCK -> { ducked = true; out?.setVolume(volume * DUCKED) }
            FocusChange.PAUSE -> pause()
            FocusChange.LOSS -> onFocusLost()
        }
    }

    /** Loudness, 0 to 1, at once. */
    fun setVolume(v: Float) { volume = v.coerceIn(0f, 1f); out?.setVolume(if (ducked) volume * DUCKED else volume) }

    /** Holds the sound and the lips where they are (another app took the focus for a moment). */
    fun pause() {
        val o = out ?: return
        if (paused || !active) return
        pausedPos = position(System.nanoTime()); paused = true; o.pause()
    }

    fun resume() {
        val o = out ?: return
        if (!paused || !active) return
        val now = System.nanoTime()
        haveAnchor = false; playStartNs = now - ((pausedPos + 0.06 * outRate) / outRate * 1e9).toLong()   // the estimate before the clock answers again continues from the pause
        paused = false; o.play()
    }

    val isActive: Boolean get() = active
    /** Milliseconds of model work per second of speech so far. */
    val modelMsPerSecond: Double get() = synchronized(lock) { if (modelSamples > 0) modelMs / (modelSamples.toDouble() / RATE) else 0.0 }
    val secondsQueued: Double get() = synchronized(lock) { heard.toDouble() / RATE }

    /** The next piece of the stream, mono, any sample rate. The lip model gets it now; it is heard `delay` later. */
    fun append(pcm: FloatArray, sampleRate: Int) {
        require(sampleRate > 0) { "bad sample rate $sampleRate" }
        // a long clip goes in quarter seconds, so it is heard after the first one is ready and not after all of it is
        val n = maxOf(1, sampleRate / 4); var o = 0
        while (o < pcm.size && active) { val e = min(o + n, pcm.size); appendPiece(if (o == 0 && e == pcm.size) pcm else pcm.copyOfRange(o, e), sampleRate); o = e }
    }

    private fun appendPiece(pcm: FloatArray, sampleRate: Int) {
        if (out == null) startOutput(sampleRate)
        // the loudspeaker: at the output's rate, untouched when the piece has that rate
        val play: FloatArray = if (sampleRate == outRate) pcm.clone() else {
            val r = playResampler?.takeIf { it.inRate == sampleRate } ?: Resampler(sampleRate, outRate).also { playResampler = it }
            r.push(pcm)
        }
        // the lip model: 16 kHz
        val p16: FloatArray = if (sampleRate == RATE) pcm.clone() else {
            val r = resampler?.takeIf { it.inRate == sampleRate } ?: Resampler(sampleRate, RATE).also { resampler = it }
            r.push(pcm)
        }
        if (p16.isNotEmpty()) synchronized(lock) {
            var o = 0
            while (o < p16.size) {
                val n = min(1024, p16.size - o); var ss = 0.0
                for (k in o until o + n) ss += p16[k].toDouble() * p16[k]
                if (levelN == levelAt.size) { levelAt = levelAt.copyOf(levelN * 2); levelRms = levelRms.copyOf(levelN * 2) }
                levelAt[levelN] = heard + o; levelRms[levelN] = sqrt(ss / n); levelN++; o += n
            }
            heard += p16.size
        }
        if (!started) { started = true; playStartNs = System.nanoTime(); out!!.play(); writer!!.start() }
        if (play.isNotEmpty()) queue.put(play)
        if (p16.isNotEmpty()) feed(p16)
    }

    /** No more sound will come (a file). The model is fed the stretch of silence the web client's audio graph would add, so it can finish the last frames. */
    fun finish() {
        synchronized(lock) { total = heard }
        queue.put(END)
        feed(FloatArray(((delay + 0.6) * RATE).toInt()))
    }

    private fun feed(p16: FloatArray) {
        synchronized(lock) { sent += p16.size }
        lips.execute {
            var o = 0
            while (o < p16.size && active) {                      // in the pieces the web client's audio callback delivers, so frames appear as they are ready
                val n = min(1024, p16.size - o); val t0 = System.nanoTime()
                val out = synchronized(motion) { motion.push(p16, o, n) }; o += n
                val ms = (System.nanoTime() - t0) / 1e6
                synchronized(lock) {
                    modelMs += ms; modelSamples += n
                    if (out != null) for (i in 0 until out.count) frames[out.firstFrame + i] = out.controls.copyOfRange(i * LipModel.KM, (i + 1) * LipModel.KM)
                }
            }
        }
    }

    /** Frames of the output (silence included) played at `nowNs`. */
    private fun position(nowNs: Long): Double {
        if (paused) return pausedPos
        val o = out ?: return 0.0; val rate = outRate
        if (!haveAnchor || (nowNs - anchorAtNs > 100_000_000L && !allWritten)) {      // ask the audio clock ten times a second, while sound is still being handed over
            if (o.timestamp(ts)) { anchorFrames = ts[0]; anchorNs = ts[1]; haveAnchor = true; anchorAtNs = nowNs }
        }
        // until the audio clock answers (the first tenths of a second): played frames estimated from the start time, 60 ms allowed for the output path
        val pos = if (haveAnchor) anchorFrames + (nowNs - anchorNs) * 1e-9 * rate else (nowNs - playStartNs) * 1e-9 * rate - 0.06 * rate
        // the clock cannot be ahead of what was handed over (a live stream that stalls); after the end of a file it runs on from the last reading
        return if (allWritten) pos else min(pos, written.toDouble())
    }

    /** Seconds of the stream the listener has heard at `nowNs` (System.nanoTime); negative before sample 0. */
    fun heardSeconds(nowNs: Long): Double {
        if (!started) return Double.NEGATIVE_INFINITY
        return (position(nowNs) - lead) / outRate
    }

    /**
     * Whether sound is being heard at `nowNs`: some block louder than [SPEECH_LEVEL] was heard less than [SPEECH_HOLD] seconds ago
     * (the web client's numbers). Drawing thread.
     */
    fun soundHeard(nowNs: Long): Boolean {
        if (!active || !started) return false
        val pos = heardSeconds(nowNs)
        synchronized(lock) {
            while (levelRead < levelN && levelAt[levelRead].toDouble() / RATE <= pos) {
                if (levelRms[levelRead] > SPEECH_LEVEL) heardUntil = pos + SPEECH_HOLD
                levelRead++
            }
            if (levelRead > 4096) {
                System.arraycopy(levelAt, levelRead, levelAt, 0, levelN - levelRead); System.arraycopy(levelRms, levelRead, levelRms, 0, levelN - levelRead)
                levelN -= levelRead; levelRead = 0
            }
        }
        return pos < heardUntil
    }

    /** True once a finite stream has been heard to its end plus 0.4 s (when the web client stops by itself). */
    fun ended(nowNs: Long): Boolean { val t = synchronized(lock) { total }; return t >= 0 && heardSeconds(nowNs) >= t.toDouble() / RATE + 0.4 }

    // the stream time the lips have shown, per session: it only moves forward (drawing thread)
    private var shownUpTo = Double.NEGATIVE_INFINITY

    /**
     * Seconds of the stream whose mouth is shown at `nowNs`: [heardSeconds], never less than at an earlier call. The audio clock is
     * re-read ten times a second and a new reading can be a little behind the estimate it replaces; held here, the mouth (sampled up to
     * 60 times a second) never twitches back.
     */
    private fun shownSeconds(nowNs: Long): Double {
        val h = heardSeconds(nowNs)
        if (h > shownUpTo) shownUpTo = h
        return shownUpTo
    }

    /**
     * The speech frame due at `nowNs`, if it has arrived. Counts frames drawn and late as the web client does. `steps`: video frames this
     * call stands for (more than 1 when steps passed without a picture); each one is counted drawn or late by its own frame.
     */
    fun mouth(nowNs: Long, steps: Int = 1): FloatArray? {
        if (!active || !started) { due = false; return null }
        val f = floor(shownSeconds(nowNs) * FPS).toInt() + 1
        due = f >= 0
        if (f < 0) return null
        synchronized(lock) {
            for (k in maxOf(0, f - steps.coerceIn(1, 25) + 1)..f) { if (frames[k] != null) drawn++ else if (sent > 0) late++ }
            val m = frames[f]
            if (m != null) lastFrame = f
            frames.keys.removeAll { it < f - 2 }
            return m
        }
    }

    /**
     * The mouth at `nowNs` for a frame drawn between video frames: the speech frames either side, each smoothed with its neighbours
     * ([w, 1 - 2w, w]; the model's output flickers from one 40 ms frame to the next), blended by where the moment falls. Counts
     * nothing: [mouth] is called once per video frame for that.
     *
     * Timing: frame f is shown unblended when stream time f / 25 is heard, where the frame held for a whole step (what [mouth] hands out,
     * frame floor(s) + 1 over s .. s + 1) is centred on average: the lips are exactly as late as before 0.2.3, which sampled s + 0.5 and
     * was 20 ms early. It reads frames floor(s) and floor(s) + 1, the one [mouth] needs anyway: no added delay. Never runs backwards.
     */
    fun smoothMouth(nowNs: Long, w: Double): FloatArray? {
        if (!active || !started) return null
        val x = shownSeconds(nowNs) * FPS; if (x.isNaN() || x < 0) return null
        val a = floor(x).toInt(); val u = (x - a).toFloat(); val wf = w.coerceIn(0.0, 0.25).toFloat()
        synchronized(lock) {
            fun s(f: Int): FloatArray? {
                val c = frames[f] ?: return null
                if (wf == 0f) return c
                val p = frames[f - 1] ?: c; val n = frames[f + 1] ?: c
                return FloatArray(c.size) { wf * p[it] + (1 - 2 * wf) * c[it] + wf * n[it] }
            }
            val A = s(a); val B = s(a + 1)
            if (A != null && B != null) return FloatArray(A.size) { A[it] + u * (B[it] - A[it]) }
            return A ?: B
        }
    }

    fun stop() {
        if (!active) return
        active = false
        writer?.interrupt()
        out?.let { o -> o.pause(); o.flush(); o.release() }
        try { focus?.abandon() } catch (e: Throwable) { }
    }
}
