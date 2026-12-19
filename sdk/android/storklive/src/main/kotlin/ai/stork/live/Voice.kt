// Who plays the sound and where the mouth comes from: one managed speech session (the view plays it) or one lips-only session
// (the app plays it and pushes what it played). The view delegates to this; no Android dependency, so it is unit-tested.
package ai.stork.live

import java.nio.ByteBuffer
import java.util.concurrent.ExecutorService

internal class Voice(
    private val lips: ExecutorService,
    private val outFactory: PcmOutFactory,
    private val focus: FocusControl?,
    /** a managed session ended or was stopped (any thread) */
    private val onEnded: (SpeechSession) -> Unit,
    private val hostFactory: (LocalMotion) -> HostLipSession = { HostLipSession(it) },
) {
    @Volatile var motion: LocalMotion? = null
    @Volatile var mode: AudioMode = AudioMode.MANAGED
        set(v) { if (v == field) return; field = v; stop(); closeHost() }
    @Volatile var volume: Float = 1f
        set(v) { field = v; speech?.setVolume(v) }
    @Volatile var delay: Double? = null
    /** request audio focus for managed speech */
    @Volatile var useFocus: Boolean = true

    @Volatile var speech: SpeechSession? = null; private set
    @Volatile var host: HostLipSession? = null; private set
    private val hostLock = Any()

    private fun requireManaged(what: String) {
        check(mode == AudioMode.MANAGED) { "$what plays the sound itself; with audioMode = HOST your app plays it: use pushPlayedAudio" }
    }

    fun speak(pcm: FloatArray, sampleRate: Int) {
        requireManaged("speak")
        stop()
        val s = newSession() ?: throw IllegalStateException("the avatar is not loaded yet")
        s.append(pcm, sampleRate); s.finish()
    }

    fun append(pcm: FloatArray, sampleRate: Int) {
        requireManaged("appendAudio")
        val s = speech?.takeIf { it.isActive } ?: newSession() ?: throw IllegalStateException("the avatar is not loaded yet")
        s.append(pcm, sampleRate)
    }

    fun stop() { val s = speech ?: return; speech = null; s.stop(); onEnded(s) }

    /** Stops the managed session `s` if it is still the current one. */
    fun end(s: SpeechSession) { if (speech === s) stop() }

    private fun newSession(): SpeechSession? {
        val m = motion ?: return null
        lateinit var s: SpeechSession
        s = SpeechSession(m, lips, volume, delay, outFactory, if (useFocus) focus else null, onFocusLost = { end(s) })
        speech = s
        return s
    }

    // ---- lips only

    /** The lips-only session, made on first use (null before the avatar's lip model is loaded). */
    private fun hostSession(): HostLipSession? {
        host?.let { return it }
        val m = motion ?: return null
        synchronized(hostLock) { return host ?: hostFactory(m).also { host = it } }
    }

    private fun requireHost() { check(mode == AudioMode.HOST) { "pushPlayedAudio needs audioMode = AudioMode.HOST" } }

    fun push(data: ByteBuffer, bitsPerSample: Int, sampleRate: Int, channels: Int, frames: Int) { requireHost(); hostSession()?.push(data, bitsPerSample, sampleRate, channels, frames) }
    fun push(data: ShortArray, offset: Int, length: Int, sampleRate: Int, channels: Int) { requireHost(); hostSession()?.push(data, offset, length, sampleRate, channels) }
    fun push(data: FloatArray, offset: Int, length: Int, sampleRate: Int, channels: Int) { requireHost(); hostSession()?.push(data, offset, length, sampleRate, channels) }

    fun flush() { host?.flush(); stop() }

    private fun closeHost() { synchronized(hostLock) { host?.close(); host = null } }

    /** How far the mouth trails the sound handed over, in milliseconds: the model's latency in HOST mode; 0 in MANAGED mode (the sound is held back instead). */
    val lipLatencyMs: Int get() = if (mode == AudioMode.HOST) Math.round((host?.latencySeconds ?: motion?.let { it.net.lookAhead / HostLipSession.FPS + 0.155 + HostLipSession.MARGIN } ?: 0.265) * 1000).toInt() else 0

    fun release() { stop(); closeHost() }
}
