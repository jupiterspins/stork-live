// "Lips only" (AudioMode.HOST): the app plays the sound and tells the view what was played. Nothing here touches Android, so it is
// unit-tested on a desktop JVM.
//
// The push (pushPlayedAudio) may come from any thread, typically WebRTC's audio thread through AudioTrackSink.onData, every 10 ms.
// It copies the samples out of the caller's buffer at once (WebRTC reuses it), mixing the channels down to mono in the same pass, into
// a ring allocated up front: no allocation on that path, and the lock is held only for the copy. A worker thread of its own takes the
// samples from the ring, converts them to the lip model's 16 kHz and runs the model. The drawing thread asks which mouth is due.
//
// Clock: a pushed piece is taken to start being heard when it is pushed (AudioTrackSink is called when the mixer pulls the sound for
// the loudspeaker). The lips show the frame for the sound heard `latency` seconds ago, which is the least the model needs (its
// look-ahead plus the analysis window) plus a margin for the worker; see [HostLipSession.latencySeconds].
package ai.stork.live

import java.nio.ByteBuffer
import java.util.concurrent.locks.LockSupport
import kotlin.math.floor
import kotlin.math.min
import kotlin.math.sqrt

/** A ring of mono float samples allocated once. Positions count every sample ever written / read. Not thread-safe: the owner locks. */
internal class PcmRing(val capacity: Int) {
    private val buf = FloatArray(capacity)
    private var wi = 0                                   // index of the next write
    /** samples ever written */
    var writePos: Long = 0; private set
    /** the next sample to read (absolute) */
    var readPos: Long = 0; private set
    /** samples overwritten before they were read (the reader fell behind by more than the ring holds) */
    var dropped: Long = 0; private set
    val available: Int get() = (writePos - readPos).toInt()

    init { require(capacity > 0) }

    fun put(x: Float) {
        if (writePos - readPos == capacity.toLong()) { readPos++; dropped++ }
        buf[wi] = x; wi++; if (wi == capacity) wi = 0; writePos++
    }

    /** Copies up to `max` samples into `dst` and consumes them. */
    fun read(dst: FloatArray, off: Int, max: Int): Int {
        val n = min(max, available); if (n <= 0) return 0
        var ri = (readPos % capacity).toInt()
        val first = min(n, capacity - ri)
        System.arraycopy(buf, ri, dst, off, first)
        if (n > first) System.arraycopy(buf, 0, dst, off + first, n - first)
        readPos += n
        return n
    }

    fun clear() { readPos = writePos }
}

/** Copy-and-downmix from the formats a host hands over, straight into a [PcmRing]. Interleaved input; mono out, -1..1. */
internal object PcmIn {
    /**
     * Frames in `data` from its position to its limit, or `frames` when it is not negative. The buffer's position, limit and byte order
     * are not changed or relied on: 16-bit and 32-bit samples are read as little-endian (what WebRTC hands over, whatever the
     * ByteBuffer's own order says).
     */
    fun frames(data: ByteBuffer, bitsPerSample: Int, channels: Int, frames: Int): Int {
        val bytesPerFrame = (bitsPerSample / 8) * channels
        require(bytesPerFrame > 0) { "bad format: $bitsPerSample bits, $channels channels" }
        val have = data.remaining() / bytesPerFrame
        return if (frames < 0) have else min(frames, have)
    }

    fun byteBuffer(data: ByteBuffer, bitsPerSample: Int, channels: Int, frames: Int, out: PcmRing) {
        val p = data.position(); val inv = 1f / channels
        when (bitsPerSample) {
            16 -> { var i = p
                for (f in 0 until frames) { var s = 0
                    for (c in 0 until channels) { s += ((data.get(i).toInt() and 0xff) or (data.get(i + 1).toInt() shl 8)); i += 2 }   // signed: the high byte keeps its sign
                    out.put(s * inv / 32768f) } }
            32 -> { var i = p
                for (f in 0 until frames) { var s = 0f
                    for (c in 0 until channels) { val b = (data.get(i).toInt() and 0xff) or ((data.get(i + 1).toInt() and 0xff) shl 8) or ((data.get(i + 2).toInt() and 0xff) shl 16) or (data.get(i + 3).toInt() shl 24); s += java.lang.Float.intBitsToFloat(b); i += 4 }
                    out.put(s * inv) } }
            8 -> { var i = p
                for (f in 0 until frames) { var s = 0
                    for (c in 0 until channels) { s += (data.get(i).toInt() and 0xff) - 128; i++ }
                    out.put(s * inv / 128f) } }
            else -> throw IllegalArgumentException("bitsPerSample must be 8, 16 (signed little-endian) or 32 (float), not $bitsPerSample")
        }
    }

    fun shorts(data: ShortArray, offset: Int, frames: Int, channels: Int, out: PcmRing) {
        val inv = 1f / (channels * 32768f); var i = offset
        for (f in 0 until frames) { var s = 0; for (c in 0 until channels) { s += data[i++] }; out.put(s * inv) }
    }

    fun floats(data: FloatArray, offset: Int, frames: Int, channels: Int, out: PcmRing) {
        val inv = 1f / channels; var i = offset
        for (f in 0 until frames) { var s = 0f; for (c in 0 until channels) { s += data[i++] }; out.put(s * inv) }
    }
}

/** One lips-only stream: pushed sound in, the mouth due at a given moment out. */
internal class HostLipSession(
    private val motion: LocalMotion,
    private val clock: () -> Long = { System.nanoTime() },
    /** false in tests: they call [process] themselves */
    private val startWorker: Boolean = true,
    ringSamples: Int = 48000 * 2,
) {
    companion object {
        const val RATE = LipModel.SAMPLE_RATE; const val FPS = 25.0
        private const val TABLE = 128                     // frames kept (5 s): far more than the latency
        /** worker wake-up period when nobody pushes; a push wakes it at once */
        private const val PERIOD_NS = 10_000_000L
        /** seconds allowed for the worker's wake-up, the push size (10 ms in WebRTC) and the model's work */
        const val MARGIN = 0.03
    }

    /**
     * How long after a sample is pushed its mouth frame is on screen. Frame f is due while stream time (f-1)/25 .. f/25 is heard
     * (the web client's rule; the smoothed mouth blends from frame f - 1 to f over that stretch and shows f unblended at f/25), and the
     * model can make frame f once it has sound up to f/25 + lookAhead/25 + 0.115 s (the 25 ms analysis window, two strided convolutions
     * of four): so lookAhead/25 + 0.155 s, plus [MARGIN]. 0.265 s for the bundled model: the mouth for stream time t is on screen,
     * unblended, 265 ms after t was pushed.
     */
    val latencySeconds: Double = motion.net.lookAhead / FPS + 0.155 + MARGIN

    private val lock = Any()
    private val ring = PcmRing(ringSamples)
    // pending sample-rate changes: (ring position, rate); guarded by lock
    private val segPos = LongArray(8); private val segRate = IntArray(8); private var segN = 0
    private var pushRate = 0
    private var gen = 0
    // the clock (guarded by lock): stream seconds pushed, and where the last push started being heard
    private var pushedSec = 0.0; private var anchorSec = 0.0; private var anchorNs = 0L; private var started = false
    // what the model has made, by frame number (guarded by lock)
    private val frameNo = IntArray(TABLE) { -1 }; private val frameVal = FloatArray(TABLE * LipModel.KM)
    private val levelNo = IntArray(TABLE) { -1 }; private val levelRms = FloatArray(TABLE)
    private var levelRead = 0; private var heardUntil = Double.NEGATIVE_INFINITY
    var drawn: Int = 0; private set
    var late: Int = 0; private set
    @Volatile var lastFrame: Int = -1; private set
    @Volatile var due: Boolean = false; private set
    private var modelNs = 0L; private var modelSamples = 0L

    // worker only
    private var wGen = -1; private var wRate = 0; private var consumed = 0L
    private var resampler: Resampler? = null
    private val scratch = FloatArray(4800)
    private var blockAcc = 0.0; private var blockFill = 0; private var blockIdx = 0
    private var zeros = FloatArray(0)

    @Volatile private var running = true
    /** While true (the view is paused) pushes are ignored and the model rests; turning it false starts afresh. */
    @Volatile var suspended: Boolean = false
        set(v) { val wasOn = field; field = v; if (wasOn && !v) flush() }
    private val worker: Thread? = if (startWorker) Thread({ loop() }, "stork-live-host-lips").apply { isDaemon = true; start() } else null

    val modelMsPerSecond: Double get() = synchronized(lock) { if (modelSamples > 0) modelNs / 1e6 / (modelSamples.toDouble() / RATE) else 0.0 }
    /** samples lost because the worker fell more than the ring's length behind (should stay 0) */
    val droppedSamples: Long get() = synchronized(lock) { ring.dropped }

    // ---- pushing (any thread, no allocation)

    private inline fun push(sampleRate: Int, frames: Int, copy: () -> Unit) {
        require(sampleRate > 0) { "bad sample rate $sampleRate" }
        if (frames <= 0 || !running || suspended) return
        val now = clock()
        synchronized(lock) {
            if (sampleRate != pushRate) {
                if (segN == segPos.size) { System.arraycopy(segPos, 1, segPos, 0, segN - 1); System.arraycopy(segRate, 1, segRate, 0, segN - 1); segN-- }
                segPos[segN] = ring.writePos; segRate[segN] = sampleRate; segN++; pushRate = sampleRate
            }
            copy()
            // this piece starts being heard now; never before the previous one has been heard to its end
            val heardNow = if (started) min(pushedSec, anchorSec + (now - anchorNs) / 1e9) else 0.0
            anchorSec = heardNow.coerceAtLeast(pushedSec - 0.5)   // a host that pushes far ahead of playing: keep at most 0.5 s ahead
            anchorNs = now; started = true
            pushedSec += frames.toDouble() / sampleRate
        }
        worker?.let { LockSupport.unpark(it) }
    }

    fun push(data: ByteBuffer, bitsPerSample: Int, sampleRate: Int, channels: Int, frames: Int) {
        val n = PcmIn.frames(data, bitsPerSample, channels, frames)
        push(sampleRate, n) { PcmIn.byteBuffer(data, bitsPerSample, channels, n, ring) }
    }

    fun push(data: ShortArray, offset: Int, length: Int, sampleRate: Int, channels: Int) {
        require(channels > 0 && offset >= 0 && length >= 0 && offset + length <= data.size)
        push(sampleRate, length / channels) { PcmIn.shorts(data, offset, length / channels, channels, ring) }
    }

    fun push(data: FloatArray, offset: Int, length: Int, sampleRate: Int, channels: Int) {
        require(channels > 0 && offset >= 0 && length >= 0 && offset + length <= data.size)
        push(sampleRate, length / channels) { PcmIn.floats(data, offset, length / channels, channels, ring) }
    }

    /** Barge-in: forget everything pushed and not yet shown; the mouth eases back to rest. */
    fun flush() {
        synchronized(lock) {
            ring.clear(); segN = 0; pushRate = 0; gen++
            pushedSec = 0.0; anchorSec = 0.0; started = false
            frameNo.fill(-1); levelNo.fill(-1); levelRead = 0; heardUntil = Double.NEGATIVE_INFINITY; lastFrame = -1
        }
        worker?.let { LockSupport.unpark(it) }
    }

    fun close() { running = false; worker?.let { LockSupport.unpark(it) } }

    // ---- the worker

    private fun loop() {
        while (running) {
            try { while (running && process()) { } } catch (e: Throwable) { /* never take the app down from here */ }
            if (running) LockSupport.parkNanos(this, PERIOD_NS)
        }
    }

    /** Takes one piece out of the ring and runs the model on it. Returns false when there was nothing to do. Worker thread (or a test). */
    fun process(): Boolean {
        var n: Int; var gap: Long; var rate: Int; val g: Int
        synchronized(lock) {
            g = gen
            if (g != wGen) { wGen = g; wRate = 0; resampler = null; consumed = ring.readPos; blockAcc = 0.0; blockFill = 0; blockIdx = 0; synchronized(motion) { motion.open() } }
            rate = wRate
            while (segN > 0 && segPos[0] <= ring.readPos) { rate = segRate[0]; System.arraycopy(segPos, 1, segPos, 0, segN - 1); System.arraycopy(segRate, 1, segRate, 0, segN - 1); segN-- }
            gap = ring.readPos - consumed                                            // overwritten before we got to them
            val limit = if (segN > 0) (segPos[0] - ring.readPos).toInt() else ring.available
            n = ring.read(scratch, 0, min(limit, scratch.size))
            consumed = ring.readPos
        }
        if (rate != wRate) { wRate = rate; resampler = if (rate == RATE || rate == 0) null else Resampler(rate, RATE) }
        if (n == 0 && gap == 0L) return false
        if (gap > 0) {                                                               // keep the model's time in step with the clock: silence for what was lost
            var left = min(gap, rate.toLong() * 2).toInt(); if (zeros.isEmpty()) zeros = FloatArray(2048)
            while (left > 0) { val k = min(left, zeros.size); feed(zeros, k, g); left -= k }
        }
        if (n > 0) feed(scratch, n, g)
        return true
    }

    private fun feed(pcm: FloatArray, n: Int, g: Int) {
        val r = resampler
        val p16 = if (r == null) pcm.copyOf(n) else r.push(pcm, 0, n)
        var o = 0
        while (o < p16.size) {
            val k = min(1024, p16.size - o)
            // loudness per 40 ms (640 samples), for the head movement
            for (i in o until o + k) { blockAcc += p16[i].toDouble() * p16[i]; blockFill++
                if (blockFill == 640) { val rms = sqrt(blockAcc / 640).toFloat(); val b = blockIdx++; blockAcc = 0.0; blockFill = 0
                    synchronized(lock) { if (g == gen) { levelNo[b % TABLE] = b; levelRms[b % TABLE] = rms } } } }
            val t0 = System.nanoTime()
            val out = synchronized(motion) { motion.push(p16, o, k) }
            val dt = System.nanoTime() - t0
            synchronized(lock) {
                modelNs += dt; modelSamples += k
                if (g == gen && out != null) for (i in 0 until out.count) { val f = out.firstFrame + i
                    if (f < 0) continue
                    val s = f % TABLE; frameNo[s] = f; System.arraycopy(out.controls, i * LipModel.KM, frameVal, s * LipModel.KM, LipModel.KM) }
            }
            o += k
        }
    }

    // ---- the drawing thread

    /** Seconds of the pushed stream heard at `nowNs`; negative infinity before the first push. */
    fun heardSeconds(nowNs: Long): Double = synchronized(lock) { if (!started) Double.NEGATIVE_INFINITY else min(pushedSec, anchorSec + (nowNs - anchorNs) / 1e9) }

    /** The stream time whose mouth is on screen at `nowNs`. */
    private fun shownSeconds(nowNs: Long): Double = heardSeconds(nowNs) - latencySeconds

    /**
     * The mouth due at `nowNs`, or null (none made yet, or silence before the first push): copied into `into`, which is returned.
     * `steps`: video frames this call stands for (more than 1 when steps passed without a picture); each is counted drawn or late by its own frame.
     */
    fun mouth(nowNs: Long, into: FloatArray, steps: Int = 1): FloatArray? {
        val t = shownSeconds(nowNs)
        if (t == Double.NEGATIVE_INFINITY) { due = false; return null }
        val f = floor(t * FPS).toInt() + 1
        due = f >= 0
        if (f < 0) return null
        synchronized(lock) {
            val first = maxOf(0, f - steps.coerceIn(1, 25) + 1)
            for (k in first until f) { if (frameNo[k % TABLE] == k) drawn++ else if ((k - 1) / FPS < pushedSec - latencySeconds) late++ }
            val s = f % TABLE
            if (frameNo[s] != f) { if (t < pushedSec - latencySeconds) late++; return null }   // late only while there is sound to show
            System.arraycopy(frameVal, s * LipModel.KM, into, 0, LipModel.KM); drawn++; lastFrame = f
            return into
        }
    }

    private val smA = FloatArray(LipModel.KM); private val smB = FloatArray(LipModel.KM)   // drawing thread

    /**
     * The mouth at `nowNs` for a frame drawn between video frames (up to 60 a second), smoothed and blended as
     * [SpeechSession.smoothMouth]: each lip frame mixed with its neighbours ([w, 1 - 2w, w]), the two either side of the moment blended by
     * where it falls. Copied into `into`, which is returned; no allocation. Counts nothing: [mouth] is called once per video frame for that.
     * Frame f is shown unblended [latencySeconds] after stream time f / 25 was pushed. The clock never runs backwards within a stream
     * (a push re-anchors it at the moment it has reached, or later), so neither does the mouth.
     */
    fun smoothMouth(nowNs: Long, w: Double, into: FloatArray): FloatArray? {
        val t = shownSeconds(nowNs)
        if (t == Double.NEGATIVE_INFINITY) return null
        val x = t * FPS; if (x.isNaN() || x < 0) return null
        val a = floor(x).toInt(); val u = (x - a).toFloat(); val wf = w.coerceIn(0.0, 0.25).toFloat()
        synchronized(lock) {
            val okA = smoothed(a, wf, smA); val okB = smoothed(a + 1, wf, smB)
            when {
                okA && okB -> for (k in 0 until LipModel.KM) into[k] = smA[k] + u * (smB[k] - smA[k])
                okA -> System.arraycopy(smA, 0, into, 0, LipModel.KM)
                okB -> System.arraycopy(smB, 0, into, 0, LipModel.KM)
                else -> return null
            }
            return into
        }
    }

    private fun made(f: Int): Boolean = f >= 0 && frameNo[f % TABLE] == f                  // lock held
    private fun smoothed(f: Int, wf: Float, out: FloatArray): Boolean {                      // lock held
        if (!made(f)) return false
        val c = (f % TABLE) * LipModel.KM
        val p = if (made(f - 1)) ((f - 1) % TABLE) * LipModel.KM else c; val n = if (made(f + 1)) ((f + 1) % TABLE) * LipModel.KM else c
        for (k in 0 until LipModel.KM) out[k] = wf * frameVal[p + k] + (1 - 2 * wf) * frameVal[c + k] + wf * frameVal[n + k]
        return true
    }

    /** Whether loud sound is in the shown stretch (held [SpeechSession.SPEECH_HOLD] s over pauses): what moves the head like a speaker's. */
    fun soundHeard(nowNs: Long): Boolean {
        val t = shownSeconds(nowNs)
        if (t == Double.NEGATIVE_INFINITY) return false
        synchronized(lock) {
            val upTo = floor(t * FPS).toInt()
            if (upTo - levelRead > TABLE) levelRead = upTo - TABLE
            while (levelRead <= upTo) {
                val s = ((levelRead % TABLE) + TABLE) % TABLE
                if (levelRead >= 0 && levelNo[s] == levelRead && levelRms[s] > SpeechSession.SPEECH_LEVEL) heardUntil = (levelRead + 1) / FPS + SpeechSession.SPEECH_HOLD
                if (levelRead >= 0 && levelNo[s] != levelRead) break                    // not made yet: look again next frame
                levelRead++
            }
            return t < heardUntil
        }
    }
}
