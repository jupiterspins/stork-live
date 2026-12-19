package ai.stork.live

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.log10
import kotlin.math.sin
import kotlin.math.sqrt

/** Lips only (HostAudio.kt): the ring, the copy out of WebRTC's buffers, downmix + resampling, and the clock. */
class HostAudioTest {
    private val assets = File("src/main/assets/storklive")
    private val motionPack by lazy { AvatarPack.fromFiles(File(assets, "motion").path) }
    private val rest by lazy { AvatarPack.fromFiles(File(assets, "idle").path).floats("rest") }

    private fun drain(r: PcmRing): FloatArray { val o = FloatArray(r.available); r.read(o, 0, o.size); return o }

    @Test fun ringKeepsOrderAcrossTheWrap() {
        val r = PcmRing(8)
        for (i in 0 until 6) r.put(i.toFloat())
        val a = FloatArray(4); assertEquals(4, r.read(a, 0, 4)); assertArrayEquals(floatArrayOf(0f, 1f, 2f, 3f), a, 0f)
        for (i in 6 until 12) r.put(i.toFloat())                       // wraps past the end of the array
        assertEquals(8, r.available)
        assertArrayEquals(floatArrayOf(4f, 5f, 6f, 7f, 8f, 9f, 10f, 11f), drain(r), 0f)
        assertEquals(0, r.available); assertEquals(0, r.read(a, 0, 4))
    }

    @Test fun ringDropsTheOldestWhenTheReaderFallsBehind() {
        val r = PcmRing(4)
        for (i in 0 until 7) r.put(i.toFloat())
        assertEquals(3L, r.dropped); assertEquals(7L, r.writePos); assertEquals(3L, r.readPos)
        assertArrayEquals(floatArrayOf(3f, 4f, 5f, 6f), drain(r), 0f)
        r.put(9f); r.clear(); assertEquals(0, r.available)
    }

    private fun pcm16(order: ByteOrder, direct: Boolean, vararg s: Short): ByteBuffer {
        val b = (if (direct) ByteBuffer.allocateDirect(s.size * 2) else ByteBuffer.allocate(s.size * 2)).order(ByteOrder.LITTLE_ENDIAN)
        for (x in s) b.putShort(x)
        b.flip(); return b.order(order)                                    // the data is little-endian whatever order the buffer object claims
    }

    @Test fun byteBufferCopyIsLittleEndianDirectAndHeapAndLeavesTheBufferAlone() {
        for (direct in listOf(true, false)) for (order in listOf(ByteOrder.BIG_ENDIAN, ByteOrder.LITTLE_ENDIAN)) {
            val b = pcm16(order, direct, 16384, -16384, 32767, -32768, 1, -1)
            val r = PcmRing(16)
            val n = PcmIn.frames(b, 16, 1, -1); assertEquals(6, n)
            PcmIn.byteBuffer(b, 16, 1, n, r)
            assertArrayEquals("direct=$direct order=$order", floatArrayOf(0.5f, -0.5f, 32767f / 32768f, -1f, 1f / 32768f, -1f / 32768f), drain(r), 0f)
            assertEquals(0, b.position()); assertEquals(12, b.limit())       // not consumed
        }
    }

    @Test fun byteBufferStereoIsMixedDownAndFramesLimitsTheCopy() {
        val b = pcm16(ByteOrder.BIG_ENDIAN, true, 16384, 0, -32768, -32768, 8192, 8192)   // L R L R L R
        val r = PcmRing(16)
        PcmIn.byteBuffer(b, 16, 2, PcmIn.frames(b, 16, 2, 2), r)
        assertArrayEquals(floatArrayOf(0.25f, -1f), drain(r), 0f)
        // from the buffer's position, not from 0
        b.position(4); PcmIn.byteBuffer(b, 16, 2, PcmIn.frames(b, 16, 2, -1), r)
        assertArrayEquals(floatArrayOf(-1f, 0.25f), drain(r), 0f)
    }

    @Test fun floatAndShortArraysAndThirtyTwoBitBuffers() {
        val r = PcmRing(16)
        PcmIn.floats(floatArrayOf(0.5f, 0.1f, -0.2f, -0.4f), 0, 2, 2, r); assertArrayEquals(floatArrayOf(0.3f, -0.3f), drain(r), 1e-7f)
        PcmIn.shorts(shortArrayOf(9, 16384, 16384), 1, 1, 2, r); assertArrayEquals(floatArrayOf(0.5f), drain(r), 0f)
        val fb = ByteBuffer.allocateDirect(8).order(ByteOrder.LITTLE_ENDIAN).putFloat(0.75f).putFloat(-0.25f); fb.flip(); fb.order(ByteOrder.BIG_ENDIAN)
        PcmIn.byteBuffer(fb, 32, 1, PcmIn.frames(fb, 32, 1, -1), r); assertArrayEquals(floatArrayOf(0.75f, -0.25f), drain(r), 0f)
    }

    @Test fun downmixAndResample48kStereoToTheModelRate() {
        // 48 kHz stereo: a 440 Hz tone on the left, its inverse plus a 1 kHz tone on the right -> mono = half the 1 kHz tone
        val frames = 48000; val il = ShortArray(frames * 2)
        for (i in 0 until frames) { val a = 0.4 * sin(2 * PI * 440 * i / 48000.0); val b = 0.4 * sin(2 * PI * 1000 * i / 48000.0)
            il[2 * i] = (a * 32767).toInt().toShort(); il[2 * i + 1] = ((-a + b) * 32767).toInt().toShort() }
        val r = PcmRing(frames)
        PcmIn.shorts(il, 0, frames, 2, r)
        val mono = drain(r); assertEquals(frames, mono.size)
        val out = Resampler(48000, 16000).push(mono)
        assertTrue("about a third as many samples: ${out.size}", abs(out.size - 16000) < 40)
        // the 1 kHz tone survives at amplitude 0.2 and is the only thing there: compare with the ideal 16 kHz tone, the filter's few samples of delay allowed for
        val best = (-12..12).maxOf { d -> var pow = 0.0; var err = 0.0
            for (i in 1000 until 15000) { val w = 0.2 * sin(2 * PI * 1000 * (i - d) / 16000.0); pow += w * w; err += (out[i] - w) * (out[i] - w) }
            10 * log10(pow / err) }
        assertTrue("the 1 kHz tone at the model rate, SNR $best dB", best > 30)
    }

    private fun session(now: LongArray) = HostLipSession(LocalMotion(motionPack, rest), clock = { now[0] }, startWorker = false)

    private fun speech(seconds: Double, rate: Int): FloatArray {   // a voice-like test signal: a buzzing vowel that opens and closes 3 times a second
        val n = (seconds * rate).toInt()
        return FloatArray(n) { i -> val t = i.toDouble() / rate; (0.3 * (0.5 + 0.5 * sin(2 * PI * 3 * t)) * (sin(2 * PI * 140 * t) + 0.5 * sin(2 * PI * 280 * t) + 0.3 * sin(2 * PI * 700 * t))).toFloat() }
    }

    @Test fun lipsTrailThePushedSoundByTheLatencyAndCloseInSilence() {
        val now = longArrayOf(1_000_000_000L); val s = session(now)
        assertTrue("latency ${s.latencySeconds}", s.latencySeconds in 0.2..0.3)
        val rate = 48000; val pcm = speech(1.0, rate); val stereo = FloatArray(pcm.size * 2) { pcm[it / 2] }
        val into = FloatArray(16)
        assertNull(s.mouth(now[0], into))                                   // nothing pushed yet
        // push 10 ms at a time, as WebRTC does, with the clock moving in step; the worker runs after each push
        val piece = rate / 100; var o = 0; var firstMouthAt = -1.0
        while (o < pcm.size) {
            s.push(stereo, o * 2, piece * 2, rate, 2); while (s.process()) { }
            now[0] += 10_000_000L; o += piece
            if (firstMouthAt < 0 && s.mouth(now[0], into) != null) firstMouthAt = o.toDouble() / rate
        }
        assertTrue("the first mouth frame shows up about latency after the sound started ($firstMouthAt s)", firstMouthAt in 0.2..0.32)
        assertEquals(0L, s.droppedSamples)
        // now silence (the call goes on, nobody speaks): after the gate's fall the mouth is at rest
        val quiet = FloatArray(piece * 2)
        repeat(100) { s.push(quiet, 0, quiet.size, rate, 2); while (s.process()) { }; now[0] += 10_000_000L }
        val m = s.mouth(now[0], into); assertNotNull(m)
        var d = 0.0; for (j in 0 until 16) d = maxOf(d, abs(m!![j] - rest[j]).toDouble())
        assertTrue("mouth at rest in silence (largest difference $d)", d < 1e-4)
        assertFalse(s.soundHeard(now[0] + 1_000_000_000L))
    }

    @Test fun flushForgetsWhatWasPushed() {
        val now = longArrayOf(5_000_000_000L); val s = session(now)
        val pcm = speech(0.6, 16000)
        s.push(pcm, 0, pcm.size, 16000, 1); while (s.process()) { }
        now[0] += 500_000_000L
        assertNotNull(s.mouth(now[0], FloatArray(16)))
        s.flush()
        assertNull(s.mouth(now[0], FloatArray(16)))
        assertFalse(s.process())                                           // nothing left to work on
        assertEquals(Double.NEGATIVE_INFINITY, s.heardSeconds(now[0]), 0.0)
    }

    @Test fun pushingAllocatesNothing() {
        val now = longArrayOf(0L); val s = session(now)
        val b = ByteBuffer.allocateDirect(480 * 4).order(ByteOrder.LITTLE_ENDIAN)
        val mx = java.lang.management.ManagementFactory.getThreadMXBean() as com.sun.management.ThreadMXBean
        @Suppress("DEPRECATION") val tid = Thread.currentThread().id
        repeat(2000) { b.clear(); s.push(b, 16, 48000, 2, 480) }            // warm up (JIT)
        s.flush()
        val before = mx.getThreadAllocatedBytes(tid)
        repeat(1000) { b.clear(); s.push(b, 16, 48000, 2, 480); if (it % 150 == 0) s.flush() }
        val bytes = mx.getThreadAllocatedBytes(tid) - before
        assertTrue("allocated $bytes bytes over 1000 pushes", bytes < 4096)
    }
}
