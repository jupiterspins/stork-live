// The loudspeaker side of AudioMode.MANAGED, behind two small interfaces so that the speech logic (Speech.kt, Voice.kt) has no
// Android dependency and is unit-tested with fakes: PcmOut is an AudioTrack, FocusControl is AudioManager's audio focus.
package ai.stork.live

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTimestamp
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import kotlin.math.max

/** A mono float output stream at a fixed rate (an AudioTrack). */
internal interface PcmOut {
    val sampleRate: Int
    fun play()
    /** Blocking write; frames written, or <= 0 when the stream is gone. */
    fun write(pcm: FloatArray, offset: Int, length: Int): Int
    /** Lets what has been written play out, then stops. */
    fun stop()
    fun pause()
    fun flush()
    fun release()
    fun setVolume(v: Float)
    /** Fills `out[0]` with a played frame position and `out[1]` with the System.nanoTime it was played at. */
    fun timestamp(out: LongArray): Boolean
}

internal fun interface PcmOutFactory { fun create(sampleRate: Int): PcmOut }

internal enum class FocusChange { GAIN, DUCK, PAUSE, LOSS }

internal interface FocusControl {
    /** Asks for focus; `onChange` is called (any thread) when it changes. Returns false when refused. */
    fun request(onChange: (FocusChange) -> Unit): Boolean
    fun abandon()
}

internal class AndroidPcmOut(override val sampleRate: Int, attributes: AudioAttributes, device: AudioDeviceInfo?) : PcmOut {
    private val track: AudioTrack
    private val ts = AudioTimestamp()

    init {
        val format = AudioFormat.Builder().setSampleRate(sampleRate).setEncoding(AudioFormat.ENCODING_PCM_FLOAT).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build()
        val minBytes = AudioTrack.getMinBufferSize(sampleRate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_FLOAT)
        track = AudioTrack.Builder().setAudioAttributes(attributes).setAudioFormat(format).setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(max(minBytes, sampleRate * 4 / 5)).build()                    // at least 0.2 s
        if (device != null) track.preferredDevice = device
    }

    override fun play() = track.play()
    override fun write(pcm: FloatArray, offset: Int, length: Int): Int = track.write(pcm, offset, length, AudioTrack.WRITE_BLOCKING)
    override fun stop() { try { track.stop() } catch (e: IllegalStateException) { } }
    override fun pause() { try { track.pause() } catch (e: IllegalStateException) { } }
    override fun flush() { try { track.flush() } catch (e: IllegalStateException) { } }
    override fun release() = track.release()
    override fun setVolume(v: Float) { track.setVolume(v.coerceIn(0f, 1f)) }
    override fun timestamp(out: LongArray): Boolean = try {
        if (track.getTimestamp(ts) && ts.framePosition > 0) { out[0] = ts.framePosition; out[1] = ts.nanoTime; true } else false
    } catch (e: IllegalStateException) { false }
}

internal class AndroidFocus(context: Context, private val attributes: () -> AudioAttributes) : FocusControl {
    private val am = context.applicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private var req: AudioFocusRequest? = null

    override fun request(onChange: (FocusChange) -> Unit): Boolean {
        abandon()
        val r = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(attributes())
            .setWillPauseWhenDucked(false)
            .setOnAudioFocusChangeListener({ c ->
                onChange(when (c) {
                    AudioManager.AUDIOFOCUS_GAIN -> FocusChange.GAIN
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> FocusChange.DUCK
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> FocusChange.PAUSE
                    else -> FocusChange.LOSS
                })
            }, Handler(Looper.getMainLooper()))
            .build()
        req = r
        return am.requestAudioFocus(r) != AudioManager.AUDIOFOCUS_REQUEST_FAILED
    }

    override fun abandon() { req?.let { am.abandonAudioFocusRequest(it) }; req = null }
}
