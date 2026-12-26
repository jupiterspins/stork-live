package ai.stork.live

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import kotlin.math.PI
import kotlin.math.sin

/** Who plays the sound (Voice.kt, Speech.kt), with a fake AudioTrack and fake audio focus. */
class VoiceTest {
    private val assets = File("src/main/assets/storklive")
    private val motion by lazy { LocalMotion(AvatarPack.fromFiles(File(assets, "motion").path), AvatarPack.fromFiles(File(assets, "idle").path).floats("rest")) }

    private class FakeOut(override val sampleRate: Int) : PcmOut {
        val samples = ArrayList<Float>(); var playing = false; var released = false; var vol = 1f
        override fun play() { playing = true }
        override fun write(pcm: FloatArray, offset: Int, length: Int): Int { synchronized(samples) { for (i in offset until offset + length) samples.add(pcm[i]) }; return length }
        override fun stop() { playing = false }
        override fun pause() { playing = false }
        override fun flush() {}
        override fun release() { released = true }
        override fun setVolume(v: Float) { vol = v }
        override fun timestamp(out: LongArray): Boolean = false
        fun count() = synchronized(samples) { samples.size }
    }

    private class FakeFocus : FocusControl {
        var requests = 0; var abandons = 0; var listener: ((FocusChange) -> Unit)? = null
        override fun request(onChange: (FocusChange) -> Unit): Boolean { requests++; listener = onChange; return true }
        override fun abandon() { abandons++ }
    }

    private fun tone(n: Int, rate: Int) = FloatArray(n) { (0.3 * sin(2 * PI * 220 * it / rate)).toFloat() }

    @Test fun hostModeCreatesNoAudioTrackAndAsksForNoFocus() {
        val made = ArrayList<FakeOut>(); val focus = FakeFocus()
        val v = Voice(Executors.newSingleThreadExecutor(), { r -> FakeOut(r).also { made.add(it) } }, focus, onEnded = {},
            hostFactory = { m -> HostLipSession(m, startWorker = false) })
        v.motion = motion; v.mode = AudioMode.HOST
        val b = ByteBuffer.allocateDirect(480 * 4).order(ByteOrder.LITTLE_ENDIAN)
        repeat(50) { b.clear(); v.push(b, 16, 48000, 2, 480) }
        v.push(tone(4800, 48000), 0, 4800, 48000, 1)
        v.push(ShortArray(960), 0, 960, 48000, 2)
        while (v.host!!.process()) { }
        assertEquals(0, made.size); assertEquals(0, focus.requests)
        assertTrue("lips trail by ${v.lipLatencyMs} ms", v.lipLatencyMs in 200..300)
        try { v.speak(tone(100, 16000), 16000); fail("speak must refuse in HOST mode") } catch (e: IllegalStateException) { }
        try { v.append(tone(100, 16000), 16000); fail("appendAudio must refuse in HOST mode") } catch (e: IllegalStateException) { }
        assertEquals(0, made.size)
        v.release()
    }

    @Test fun pushIsRefusedInManagedMode() {
        val v = Voice(Executors.newSingleThreadExecutor(), { r -> FakeOut(r) }, null, onEnded = {})
        v.motion = motion
        try { v.push(FloatArray(10), 0, 10, 48000, 1); fail() } catch (e: IllegalStateException) { }
    }

    @Test fun managedSpeechPlaysAtTheSourceRateUntouched() {
        val made = ArrayList<FakeOut>(); val focus = FakeFocus(); val ended = ArrayList<SpeechSession>()
        val v = Voice(Executors.newSingleThreadExecutor(), { r -> FakeOut(r).also { made.add(it) } }, focus, onEnded = { ended.add(it) })
        v.motion = motion
        val pcm = tone(24000, 24000)
        v.append(pcm, 24000)
        assertEquals(1, made.size)
        val out = made[0]
        assertEquals("the AudioTrack runs at the sound's own rate, not 16 kHz", 24000, out.sampleRate)
        val lead = Math.round(v.speech!!.delay * 24000).toInt()
        val deadline = System.currentTimeMillis() + 5000
        while (out.count() < lead + pcm.size && System.currentTimeMillis() < deadline) Thread.sleep(5)
        val played = synchronized(out.samples) { out.samples.toFloatArray() }
        assertEquals(lead + pcm.size, played.size)
        for (i in 0 until lead) assertEquals(0f, played[i], 0f)              // the hold-back is silence
        assertArrayEquals("the samples go out exactly as given", pcm, played.copyOfRange(lead, played.size), 0f)
        assertEquals(1, focus.requests)
        // a piece at another rate is converted to the stream's rate
        v.append(tone(1600, 16000), 16000)
        assertEquals(1, made.size)
        // ducking and a lasting loss of focus
        focus.listener!!(FocusChange.DUCK); assertEquals(SpeechSession.DUCKED, out.vol, 1e-6f)
        focus.listener!!(FocusChange.GAIN); assertEquals(1f, out.vol, 1e-6f)
        focus.listener!!(FocusChange.LOSS)
        assertNull(v.speech); assertEquals(1, ended.size); assertTrue(out.released); assertEquals(1, focus.abandons)
    }

    /** Up to 0.3.1 the whole clip was converted for the lip model before the first sound, so the wait grew with its length. */
    @Test fun aLongClipStartsBeforeAllOfItIsPrepared() {
        var queuedAtPlay = -1.0; lateinit var v: Voice; lateinit var fake: FakeOut
        v = Voice(Executors.newSingleThreadExecutor(), { r -> fake = FakeOut(r); object : PcmOut by fake { override fun play() { queuedAtPlay = v.speech!!.secondsQueued; fake.play() } } }, null, onEnded = {})
        v.motion = motion
        val pcm = tone(24000 * 22, 24000)
        v.speak(pcm, 24000)
        assertTrue("$queuedAtPlay s were prepared before the sound started", queuedAtPlay in 0.0..0.3)
        val lead = Math.round(v.speech!!.delay * 24000).toInt(); val deadline = System.currentTimeMillis() + 10000
        while (fake.count() < lead + pcm.size && System.currentTimeMillis() < deadline) Thread.sleep(5)
        assertArrayEquals("nothing lost or repeated between the pieces", pcm, synchronized(fake.samples) { fake.samples.toFloatArray() }.copyOfRange(lead, lead + pcm.size), 0f)
        v.stop()
    }

    @Test fun noFocusWhenTurnedOff() {
        val focus = FakeFocus()
        val v = Voice(Executors.newSingleThreadExecutor(), { r -> FakeOut(r) }, focus, onEnded = {})
        v.motion = motion; v.useFocus = false
        v.append(tone(1000, 48000), 48000); v.stop()
        assertEquals(0, focus.requests)
    }
}
