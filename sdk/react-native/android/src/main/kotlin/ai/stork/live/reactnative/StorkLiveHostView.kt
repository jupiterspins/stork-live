// What React Native mounts: a box holding the SDK's StorkLiveView (a GLSurfaceView), plus the state the contract needs
// (which avatar is shown, whether she is speaking, the host activity's lifecycle).
package ai.stork.live.reactnative

import ai.stork.live.StorkLiveView
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.widget.FrameLayout
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.LifecycleEventListener
import com.facebook.react.bridge.WritableMap
import com.facebook.react.uimanager.ThemedReactContext
import com.facebook.react.uimanager.UIManagerHelper
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlin.math.max

class StorkLiveHostView(private val reactContext: ThemedReactContext) : FrameLayout(reactContext), LifecycleEventListener {
    private val face = StorkLiveView(reactContext)
    private val main = Handler(Looper.getMainLooper())
    private var files: ExecutorService? = null               // downloads and decodes speak({url}) files, one at a time
    private var avatar: String? = null
    private var loadStarted = 0L
    private var dropped = false

    // speaking (main thread only)
    private var speaking = false
    private var live = false                                  // the current speech is a pushAudio stream, which has no end of its own
    @Volatile private var request = 0                                   // goes up with every speakUrl / pushAudio / stop: a download that comes back late is dropped
    private var liveEndsAt = 0L                               // uptime at which the sound pushed so far has all been queued for playing
    private var liveDrawn = -1; private var liveLate = -1     // the lip counters when a stream's sound ran out (see liveRanOut)

    init {
        addView(face, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        face.onReady = {
            val a = avatar
            if (a != null && !dropped) emit(StorkLiveEvent.READY, Arguments.createMap().apply { putString("avatar", a); putDouble("loadMs", (SystemClock.elapsedRealtime() - loadStarted).toDouble()) })
        }
        face.onError = { e -> fail(e) }
        // the SDK calls this when a spoken file has been heard to its end, and after every stop() (its own on pause, too)
        face.onSpeechEnded = { if (speaking && !face.isSpeaking) ended() }
        // also when the SDK's own answer turns to "not speaking" after a file (Android 0.3.0 could post onSpeechEnded while it still said speaking)
        face.onSpeakingChanged = { now -> if (!now && speaking && !live && !face.isSpeaking) ended() }
        reactContext.addLifecycleEventListener(this)
    }

    // ---- props

    fun setAvatar(name: String?) {
        val a = name?.takeIf { it.isNotEmpty() } ?: "a"
        if (a == avatar) return
        avatar = a; wantsLoad = true
    }

    /** The app's free site key (https://www.stork.ai/dashboard/live); the SDK reads it when it loads an avatar. */
    fun setSiteKey(key: String?) { face.siteKey = key?.takeIf { it.isNotEmpty() } }

    private var wantsLoad = false
    fun applyProps() {
        val a = avatar ?: return
        if (!wantsLoad) return
        wantsLoad = false; loadStarted = SystemClock.elapsedRealtime()
        face.load(a)
    }

    // ---- commands (main thread)

    fun speakUrl(url: String) {
        val mine = ++request
        if (speaking) { face.stop(); ended() }
        val pool = files ?: Executors.newSingleThreadExecutor { r -> Thread(r, "stork-live-rn-audio").apply { isDaemon = true } }.also { files = it }
        pool.execute {
            try {
                val pcm = AudioFile.load(reactContext.applicationContext, url) { request != mine }
                main.post {
                    if (request != mine || dropped) return@post
                    try { face.speak(pcm.samples, pcm.sampleRate); started(isLive = false) } catch (e: Throwable) { fail(e) }
                }
            } catch (e: InterruptedException) { /* stopped or replaced while loading */
            } catch (e: Throwable) { main.post { if (request == mine) fail("speak: could not play $url: ${e.message ?: e.javaClass.simpleName}") } }
        }
    }

    fun pushAudio(base64Pcm16: String, sampleRate: Int) {
        if (sampleRate <= 0) throw IllegalArgumentException("pushAudio: sample rate $sampleRate")
        val bytes = Base64.decode(base64Pcm16, Base64.DEFAULT)
        val n = bytes.size / 2; if (n == 0) return
        val pcm = FloatArray(n)
        for (i in 0 until n) pcm[i] = ((bytes[2 * i].toInt() and 0xff) or (bytes[2 * i + 1].toInt() shl 8)).toShort() / 32768f
        if (speaking && !live) { face.stop(); ended() }          // live sound replaces a file being spoken
        if (!live) request++                                     // and a file still being fetched
        face.appendAudio(pcm, sampleRate)                        // throws while the avatar is not loaded; the manager reports it
        if (!speaking) started(isLive = true)
        val now = SystemClock.uptimeMillis()
        liveEndsAt = max(liveEndsAt, now) + n * 1000L / sampleRate
        liveDrawn = -1; liveLate = -1
        main.removeCallbacks(liveRanOut); main.removeCallbacks(liveOver)
        // the sound is heard `delay` (0.215 s) plus the phone's output latency after it was pushed
        main.postAtTime(liveRanOut, liveEndsAt + RAN_OUT_MS)
        main.postAtTime(liveOver, liveEndsAt + OVER_MS)
    }

    fun stopSpeaking() {
        request++
        if (speaking) { face.stop(); ended() }
    }

    // A pushAudio stream does not say when it is over, and the SDK only ends one on stop(). So: when nothing new has been pushed by the time
    // the last piece has been heard, note the lip counters (liveRanOut), and if it stays quiet for another 0.6 s, stop (liveOver).
    // The counters are noted first because the SDK counts every picture drawn after the sound ran out as a late lip frame.
    private val liveRanOut = Runnable { if (speaking && live) { val s = face.stats; liveDrawn = s.lipFramesDrawn; liveLate = s.lipFramesLate } }
    private val liveOver = Runnable { if (speaking && live) { face.stop(); ended() } }

    private fun started(isLive: Boolean) {
        speaking = true; live = isLive; liveEndsAt = 0; liveDrawn = -1; liveLate = -1
        emit(StorkLiveEvent.SPEAKING, Arguments.createMap().apply { putBoolean("speaking", true) })
    }

    /** Speech is over (the SDK has already closed it, so its counters are final): tell JavaScript once. */
    private fun ended() {
        if (!speaking) return
        val s = face.stats
        val drawn = if (live && liveDrawn >= 0) liveDrawn else s.lipFramesDrawn
        val late = if (live && liveLate >= 0) liveLate else s.lipFramesLate
        speaking = false; live = false
        main.removeCallbacks(liveRanOut); main.removeCallbacks(liveOver)
        emit(StorkLiveEvent.SPEAKING, Arguments.createMap().apply { putBoolean("speaking", false); putInt("lipFramesDrawn", drawn); putInt("lipFramesLate", late) })
    }

    // ---- events

    fun fail(e: Throwable) = fail(e.message ?: e.javaClass.simpleName)

    fun fail(message: String) {
        if (Looper.myLooper() != Looper.getMainLooper()) { main.post { fail(message) }; return }
        emit(StorkLiveEvent.ERROR, Arguments.createMap().apply { putString("message", message) })
    }

    private fun emit(name: String, data: WritableMap) {
        if (dropped || id == NO_ID) return
        UIManagerHelper.getEventDispatcherForReactTag(reactContext, id)?.dispatchEvent(StorkLiveEvent(UIManagerHelper.getSurfaceId(this), id, name, data))
    }

    // ---- lifecycle

    override fun onHostResume() { if (!dropped) face.onResume() }
    override fun onHostPause() { if (!dropped) face.onPause() }        // the SDK stops the voice here; onSpeechEnded then reports speaking=false
    override fun onHostDestroy() { }

    /** From the manager's onDropViewInstance: the view is gone for good. */
    fun drop() {
        if (dropped) return
        request++
        if (speaking) { face.stop(); ended() }
        dropped = true
        main.removeCallbacks(liveRanOut); main.removeCallbacks(liveOver)
        reactContext.removeLifecycleEventListener(this)
        files?.shutdownNow(); files = null
        face.onReady = null; face.onError = null; face.onSpeechEnded = null
        face.destroy()
    }

    private companion object {
        const val RAN_OUT_MS = 215L + 120L
        const val OVER_MS = RAN_OUT_MS + 600L
    }
}
