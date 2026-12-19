// Speaking: sound goes to the lip model at once and to the loudspeaker a moment later, so the lips and the voice line up.
// A port of `speak` in src/stork-live.js, with AudioTrack where the web client uses Web Audio.
//
// The rule is the web client's: the model needs `delay` seconds of head start (its look-ahead plus its working time), so the sound is
// held back by `delay`, and video frame f is due when the listener hears stream time (f - 1) / 25. Here the hold-back is `delay` seconds
// of silence written to the AudioTrack ahead of the first sample, and "what the listener hears now" is read from the AudioTrack's own
// clock (AudioTrack.getTimestamp), which includes the output latency of the phone, of a Bluetooth headset, and any stall of the stream.
package ai.stork.live

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTimestamp
import android.media.AudioTrack
import java.util.concurrent.ExecutorService
import java.util.concurrent.LinkedBlockingQueue
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt

internal class SpeechSession(private val motion: LocalMotion, private val lips: ExecutorService, volume: Float, delaySeconds: Double?) {
    companion object {
        const val RATE = LipModel.SAMPLE_RATE; const val FPS = 25.0; private val END = FloatArray(0)
        /** Loudness above which a piece of sound counts as speech, and how long that holds over a pause. */
        const val SPEECH_LEVEL = 0.012; const val SPEECH_HOLD = 0.6
    }

    /** Seconds the sound is held back. */
    val delay: Double = delaySeconds ?: motion.delay
    private val lead = (delay * RATE).roundToInt()               // frames of silence ahead of sample 0
    private val track: AudioTrack
    private val queue = LinkedBlockingQueue<FloatArray>()
    private val writer: Thread
    private val lock = Any()
    private val frames = HashMap<Int, FloatArray>()
    private var resampler: Resampler? = null
    @Volatile private var active = true
    @Volatile private var started = false
    @Volatile private var allWritten = false                      // a finite stream has been handed over in full
    @Volatile private var written = 0L                            // frames handed to the AudioTrack, the silence included
    private var sent = 0L                                         // 16 kHz samples given to the model
    private var heard = 0L                                        // 16 kHz samples of the stream queued for playing
    private var total = -1L                                       // length of a finite stream (a file), once known
    private var modelMs = 0.0; private var modelSamples = 0L
    private var playStartNs = 0L
    private val ts = AudioTimestamp(); private var anchorFrames = 0L; private var anchorNs = 0L; private var haveAnchor = false; private var anchorAtNs = 0L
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
        val format = AudioFormat.Builder().setSampleRate(RATE).setEncoding(AudioFormat.ENCODING_PCM_FLOAT).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build()
        val minBytes = AudioTrack.getMinBufferSize(RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_FLOAT)
        track = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            .setAudioFormat(format).setTransferMode(AudioTrack.MODE_STREAM).setBufferSizeInBytes(max(minBytes, RATE * 4 / 5)).build()   // at least 0.2 s
        track.setVolume(volume.coerceIn(0f, 1f))
        lips.execute { motion.open() }
        writer = Thread({
            try {
                val silence = FloatArray(lead); put(silence)
                while (active) {
                    val p = queue.take()
                    if (p === END) { allWritten = true; track.stop(); break }      // stop() lets the AudioTrack play out what it holds (a last, partly filled buffer is not played otherwise)
                    put(p)
                }
            } catch (e: InterruptedException) { /* stopped */ } catch (e: IllegalStateException) { /* the track was released under us */ }
        }, "stork-live-audio").apply { isDaemon = true }
    }

    private fun put(p: FloatArray) {
        var o = 0
        // in small pieces: a blocking write returns only when all of it is in, and `written` (which the clock is held to) must keep up with the sound
        while (o < p.size && active) { val w = track.write(p, o, min(512, p.size - o), AudioTrack.WRITE_BLOCKING); if (w <= 0) break; o += w; written += w }
    }

    val isActive: Boolean get() = active
    /** Milliseconds of model work per second of speech so far. */
    val modelMsPerSecond: Double get() = synchronized(lock) { if (modelSamples > 0) modelMs / (modelSamples.toDouble() / RATE) else 0.0 }
    val secondsQueued: Double get() = synchronized(lock) { heard.toDouble() / RATE }

    /** The next piece of the stream, mono, any sample rate. The lip model gets it now; it is heard `delay` later. */
    fun append(pcm: FloatArray, sampleRate: Int) {
        if (!active || pcm.isEmpty()) return
        val p16: FloatArray
        if (sampleRate == RATE) p16 = pcm.clone() else {
            val r = resampler?.takeIf { it.inRate == sampleRate } ?: Resampler(sampleRate, RATE).also { resampler = it }
            p16 = r.push(pcm); if (p16.isEmpty()) return
        }
        synchronized(lock) {
            var o = 0
            while (o < p16.size) {
                val n = min(1024, p16.size - o); var ss = 0.0
                for (k in o until o + n) ss += p16[k].toDouble() * p16[k]
                if (levelN == levelAt.size) { levelAt = levelAt.copyOf(levelN * 2); levelRms = levelRms.copyOf(levelN * 2) }
                levelAt[levelN] = heard + o; levelRms[levelN] = sqrt(ss / n); levelN++; o += n
            }
            heard += p16.size
        }
        if (!started) { started = true; playStartNs = System.nanoTime(); track.play(); writer.start() }
        queue.put(p16)
        feed(p16)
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
                val out = motion.push(p16, o, n); o += n
                val ms = (System.nanoTime() - t0) / 1e6
                synchronized(lock) {
                    modelMs += ms; modelSamples += n
                    if (out != null) for (i in 0 until out.count) frames[out.firstFrame + i] = out.controls.copyOfRange(i * LipModel.KM, (i + 1) * LipModel.KM)
                }
            }
        }
    }

    /** Seconds of the stream the listener has heard at `nowNs` (System.nanoTime); negative before sample 0. */
    fun heardSeconds(nowNs: Long): Double {
        if (!started) return Double.NEGATIVE_INFINITY
        if (!haveAnchor || (nowNs - anchorAtNs > 100_000_000L && !allWritten)) {      // ask the audio clock ten times a second, while sound is still being handed over
            try { if (track.getTimestamp(ts) && ts.framePosition > 0) { anchorFrames = ts.framePosition; anchorNs = ts.nanoTime; haveAnchor = true; anchorAtNs = nowNs } } catch (e: IllegalStateException) { }
        }
        // until the audio clock answers (the first tenths of a second): played frames estimated from the start time, 60 ms allowed for the output path
        val pos = if (haveAnchor) anchorFrames + (nowNs - anchorNs) * 1e-9 * RATE else (nowNs - playStartNs) * 1e-9 * RATE - 0.06 * RATE
        // the clock cannot be ahead of what was handed over (a live stream that stalls); after the end of a file it runs on from the last reading
        return ((if (allWritten) pos else min(pos, written.toDouble())) - lead) / RATE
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

    /** The speech frame due at `nowNs`, if it has arrived. Counts frames drawn and late as the web client does. */
    fun mouth(nowNs: Long): FloatArray? {
        if (!active || !started) { due = false; return null }
        val f = floor(heardSeconds(nowNs) * FPS).toInt() + 1
        due = f >= 0
        if (f < 0) return null
        synchronized(lock) {
            val m = frames[f]
            if (m != null) { drawn++; lastFrame = f } else if (sent > 0) late++
            frames.keys.removeAll { it < f - 2 }
            return m
        }
    }

    /**
     * The mouth at `nowNs` for a frame drawn between video frames: the speech frames either side, each smoothed with its neighbours
     * ([w, 1 - 2w, w]; the model's output flickers from one 40 ms frame to the next), blended by where the moment falls. Counts
     * nothing: [mouth] is called once per video frame for that.
     */
    fun smoothMouth(nowNs: Long, w: Double): FloatArray? {
        if (!active || !started) return null
        val x = heardSeconds(nowNs) * FPS + 0.5; if (x.isNaN() || x < 0) return null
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
        writer.interrupt()
        try { track.pause(); track.flush() } catch (e: IllegalStateException) { }
        track.release()
    }
}
