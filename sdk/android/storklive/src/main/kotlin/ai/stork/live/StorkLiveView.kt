// Stork Live: a talking avatar drawn natively.
//
//   val face = StorkLiveView(context); layout.addView(face)
//   face.siteKey = "pk_stork_…"                     // free: https://www.stork.ai/dashboard/live (not needed in a debug build)
//   face.load("a")                                   // "a" to "h" are free library faces; or "https://…/name", or a file path, without extension
//   face.speak(pcm, 24000)                           // her lips follow the sound; the sound is played in step with them
//
// Or "lips only", when your app plays the sound (a WebRTC call):
//   face.audioMode = AudioMode.HOST
//   face.pushPlayedAudio(buffer, 16, 48000, 2)       // from any thread, e.g. AudioTrackSink.onData
//
// Blinks, head movement and the resting face are produced here (a port of `_tick` in src/stork-live.js), so the avatar is alive
// before, between and after speech. The 16 mouth numbers per video frame come from the lip model running on the device.
package ai.stork.live

import android.app.Activity
import android.app.ActivityManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.opengl.EGL14
import android.opengl.GLES30
import android.opengl.GLSurfaceView
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.util.AttributeSet
import android.util.Log
import android.view.Choreographer
import android.view.MotionEvent
import java.nio.ByteBuffer
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.roundToInt
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.opengles.GL10
import kotlin.math.floor
import kotlin.math.min

/**
 * What the view has measured since it started or since [StorkLiveView.resetStats]. Times are milliseconds per drawn frame.
 *
 * Two clocks: pictures ("frames": [framesDrawn], [fps] and the times) are drawn up to [StorkLiveView.maxFramesPerSecond] a second (60 by
 * default) with the motion blended between steps; the motion ("steps": [stepsShown], [stepsSkipped]) moves on 25 times a second, and
 * everything counted per video frame (the lip counters, the spoken time) goes by steps.
 */
public data class StorkLiveStats(
    public val seconds: Double,
    /** pictures drawn, and pictures per second over the time between the first and the newest (up to maxFramesPerSecond, not 25) */
    public val framesDrawn: Int,
    @Deprecated("Counts 25-a-second steps without a picture, not frames; the same as stepsSkipped.", ReplaceWith("stepsSkipped"))
    val framesSkipped: Int,
    val fps: Double,
    /** processor time on the drawing thread per frame (controls, mesh, uploads, issuing the draw calls) */
    public val cpuMsMean: Double, val cpuMsP95: Double,
    /** graphics-chip time per frame (the three passes), when the chip can report it; otherwise NaN */
    public val gpuMsMean: Double, val gpuMsP95: Double,
    /** processor + graphics chip */
    public val frameMsMean: Double, val frameMsP95: Double,
    /** the background sort: milliseconds per order, and how many frames old an order is when it is used (1 = made from the frame before) */
    public val sortMsMean: Double, val orderAgeFrames: Double,
    public val lipFramesDrawn: Int, val lipFramesLate: Int,
    /** milliseconds of lip-model work per second of speech */
    public val lipModelMsPerSecond: Double,
    public val gpu: String, val gpuTiming: String,
    /** 25-a-second steps with a picture drawn, and steps that passed without one (a rate below 25 on purpose, or a hitch); together they grow by 25 a second while drawing */
    public val stepsShown: Int = 0, val stepsSkipped: Int = 0,
)

public class StorkLiveView @JvmOverloads constructor(context: Context, attrs: AttributeSet? = null) : GLSurfaceView(context, attrs), GLSurfaceView.Renderer, Choreographer.FrameCallback {
    /** Called on the main thread when the avatar is loaded and about to be drawn. */
    public var onReady: (() -> Unit)? = null
    /** Called on the main thread when loading or drawing failed. */
    public var onError: ((Throwable) -> Unit)? = null
    /** Called on the main thread when a spoken file has ended, or after stop(). */
    public var onSpeechEnded: (() -> Unit)? = null
    /** Called on the main thread when [isSpeaking] changes (managed speech, or loud sound pushed in [AudioMode.HOST]). */
    public var onSpeakingChanged: ((Boolean) -> Unit)? = null
    /** Called on the main thread while an avatar downloads: bytes of its `.bin` so far, and the total (-1 when the server does not say). */
    public var onLoadProgress: ((Long, Long) -> Unit)? = null
    /** Loudness of the voice, 0 to 1. Applies at once (before 0.3.0: from the next stream). */
    public var volume: Float
        get() = voice.volume
        set(v) { voice.volume = v }
    /** Seconds the sound is held back so the lips are ready; null = the lip model's own rule (0.215 s). [AudioMode.MANAGED] only. */
    public var delay: Double?
        get() = voice.delay
        set(v) { voice.delay = v }

    /**
     * Draw each Gaussian in a quad that only covers the pixels it can colour (see AvatarRenderer). The picture is the same (byte-identical
     * on the phones measured) and the graphics chip has much less to do. On by default since 0.2.0; set it to false for exactly the web
     * client's shaders. Set it before load().
     */
    @Volatile public var tightQuads: Boolean = true

    /**
     * Who plays the sound: [AudioMode.MANAGED] (default, `speak` / `appendAudio`, the view's own AudioTrack) or [AudioMode.HOST]
     * (your app plays it and calls [pushPlayedAudio]; the view creates no AudioTrack and never asks for audio focus). Changing it stops
     * whatever is being said.
     */
    public var audioMode: AudioMode
        get() = voice.mode
        set(v) { voice.mode = v }

    /** [AudioMode.MANAGED]: how the voice is played. Default: USAGE_MEDIA, CONTENT_TYPE_SPEECH. USAGE_VOICE_COMMUNICATION is allowed. Applies from the next stream. */
    @Volatile public var audioAttributes: AudioAttributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()

    /**
     * [AudioMode.MANAGED]: ask for transient audio focus while speaking (default true). Another app's short sound ducks her voice, a
     * transient loss pauses voice and lips together, a permanent loss stops her. Unplugging a headset stops her too.
     */
    public var requestAudioFocus: Boolean
        get() = voice.useFocus
        set(v) { voice.useFocus = v }

    /** [AudioMode.MANAGED]: the output device to prefer (AudioTrack.setPreferredDevice), or null for the system's choice. Applies from the next stream. */
    @Volatile public var preferredDevice: AudioDeviceInfo? = null

    /** How far the mouth moves: 1 = as the lip model says (default). */
    public var mouthGain: Double = 1.0
        set(v) { field = v; motion?.gain = v }
    /** Loudness (RMS, full scale 1) under which the mouth stays closed: the lip model's silence gate. Default 0.012, as the web client. */
    public var mouthGateThreshold: Double = 0.012
        set(v) { field = v; motion?.gateThreshold = v }

    /**
     * How far the lips trail the sound handed to the view, in milliseconds. [AudioMode.HOST]: the lip model's latency (about 265 ms):
     * delay your playout by this much if you can (see the README). [AudioMode.MANAGED]: 0, the view holds its own sound back instead.
     */
    public val lipLatencyMs: Int get() = voice.lipLatencyMs

    /** Whether loads, speech and statistics are reported to Stork (default true). Off: nothing is sent at all. */
    @Volatile public var telemetryEnabled: Boolean = true
    /** Where sessions are reported (must end with "/"). */
    @Volatile public var telemetryEndpoint: String = Session.API

    /** Taps on the mark ("Powered by stork.ai") and on the site-key band open a link in the browser. False: taps pass through to the view. */
    @Volatile public var watermarkTapsEnabled: Boolean = true

    /**
     * Follow the phone's heat and battery saver (default true): at thermal status "severe" or in battery saver the view draws at most
     * [degradedFramesPerSecond] pictures a second (20) instead of up to [maxFramesPerSecond] (60), and its surface is limited to 720 px ("moderate") or 512 px ("severe"). See [onPerformanceChanged].
     */
    public var adaptivePerformance: Boolean = true
        set(v) { field = v; updatePerformance() }
    /** Called on the main thread when [performance] changes. When `suggestFallback` is true, consider showing a still picture instead. */
    public var onPerformanceChanged: ((StorkLivePerformance) -> Unit)? = null
    /** What the view currently does to keep the phone cool. */
    @Volatile public var performance: StorkLivePerformance = StorkLivePerformance(25.0, 0, 0, false, false); private set

    /** Respect the system setting "Remove animations" (default true): she then holds her head still (breathing and blinks only) and makes no gestures; the lips still move. */
    public var respectReduceMotion: Boolean = true
        set(v) { field = v; updateReduceMotion() }

    /** Free the graphics memory and threads by itself when the view is detached from an Activity that is finishing (default true). */
    @Volatile public var releaseWhenActivityFinishes: Boolean = true

    /**
     * How much the lips are smoothed between the lip model's 40 ms frames, from 0 (as the model gives them) to 1. Default 0.8: no flicker,
     * no added delay. Applies to every source of lip frames: speak, appendAudio and pushPlayedAudio.
     */
    @Volatile public var smooth: Double = 0.8
    /**
     * Most frames drawn per second (default 60). Motion is worked out 25 times a second and blended in between. A phone that falls behind
     * draws 30, then one frame per step (and climbs back once it keeps up); while hot or in battery saver [degradedFramesPerSecond] caps it.
     */
    @Volatile public var maxFramesPerSecond: Int = 60
    /** Most frames drawn per second while the phone is hot or in battery saver ([adaptivePerformance]). Default 20, still blended; every 25 fps step is still counted. */
    public var degradedFramesPerSecond: Int = 20
        set(v) { field = v; updatePerformance() }

    /**
     * How the head moves while she is silent: [StorkLiveIdle.NATURAL] (default, a slow small sway), [StorkLiveIdle.STILL] (only breathing
     * and blinks) or [StorkLiveIdle.TRACK] (the speaking movement all the time, as before 0.2.2). While sound is heard she moves like a
     * speaker in every mode. Can be changed at any time.
     */
    public var idle: StorkLiveIdle = StorkLiveIdle.NATURAL
        set(v) { field = v; idleDriver?.idle = v }

    /**
     * Your site key. It is free: sign in at https://www.stork.ai/dashboard/live, add your app's identifier (its package name), and set
     * the key here before load(). Stork Live is free for any number of sessions, and each session is counted; the dashboard shows them.
     * Not needed in a debug build (a debuggable app). A release build without a key still works and shows a small band asking for one.
     */
    @Volatile public var siteKey: String? = null

    private val main = Handler(Looper.getMainLooper())
    private val lips: ExecutorService = Executors.newSingleThreadExecutor { r -> Thread(r, "stork-live-lips").apply { isDaemon = true } }
    private val voice: Voice = Voice(lips, { rate -> AndroidPcmOut(rate, audioAttributes, preferredDevice) }, AndroidFocus(context) { audioAttributes }, onEnded = { s -> sessionEnded(s) })

    // set by the loader, used on the drawing thread
    @Volatile private var pack: AvatarPack? = null
    @Volatile private var idlePack: AvatarPack? = null
    @Volatile private var motion: LocalMotion? = null
    private val speech: SpeechSession? get() = voice.speech
    private val loadToken = AtomicInteger(0)
    @Volatile private var loadingToken = 0                         // the load in progress (0: none)
    @Volatile private var destroyed = false
    // from outside: setMouth, setSpeaking, setConversationState
    @Volatile private var pendingMouth: FloatArray? = null
    @Volatile private var state: ConversationState = ConversationState.IDLE
    @Volatile private var speakingNow = false                       // the drawing thread's answer for isSpeaking
    @Volatile private var calm = false                              // "Remove animations"
    @Volatile private var degraded = false                          // hot, or battery saver (adaptivePerformance)
    private val pacing = FramePacing()                              // the missed-step fallback and the heat cap (FramePacing.kt)
    private var stepFrame = -1; private var stepGiven: FloatArray? = null   // drawing thread: what the last step decided
    private val hostSmooth = FloatArray(LipModel.KM)                // drawing thread
    private var mouthGivenUntil = 0L                                // drawing thread
    private val hostMouth = FloatArray(LipModel.KM)                 // drawing thread

    // drawing thread only
    private var renderer: AvatarRenderer? = null
    @Volatile private var idleDriver: IdleDriver? = null
    private val clock = StepClock()                                 // steps 25 a second (FramePacing.kt); t0 is read by the main thread too
    private var lastDraw = 0L
    private var viewW = 0; private var viewH = 0
    @Volatile private var markLink: FloatArray? = null
    @Volatile private var pictureSize = 512

    // main thread only
    private val gate = DrawGate(); private var ticking = false

    // counted sessions (Session.kt): one per load; the calls are made on their own thread and nothing waits for them
    private val counter: ExecutorService = Executors.newSingleThreadExecutor { r -> Thread(r, "stork-live-session").apply { isDaemon = true } }
    private val debuggable: Boolean = try { (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0 } catch (e: Throwable) { false }
    /** speech frames (1/25 s each) during which she was speaking, over the view's life; the drawing thread adds, anyone reads */
    private val spokenFrames = AtomicLong(0)
    private var wasSpeaking = false                                 // drawing thread only
    @Volatile private var countFace: String? = null                 // set by a load, taken when that avatar is first drawn
    private var session: Session? = null; private var sessionBase = 0L; private var usageTimer: Runnable? = null   // main thread only
    @Volatile private var notice: String? = null                    // the band's text, when there is one

    // statistics (drawing thread writes, anyone reads)
    private val statLock = Any()
    private var sDrawn = 0; private var sSteps = 0; private var sSkipped = 0; private var sStart = 0L; private var sFirst = 0L; private var sLast = 0L
    private val cpu = Ring(); private val gpuT = Ring(); private val both = Ring(); private val pendingCpu = ArrayDeque<Double>()
    private var lipDrawn = 0; private var lipLate = 0; private var lipMsPerSecond = 0.0
    private var drawnLipFrame = -1; private var drawnBs = FloatArray(0)
    private var lag0 = DoubleArray(3); private var gpuName = "unknown"; private var gpuTiming = "none"

    private class Ring(val cap: Int = 2048) {
        val v = DoubleArray(cap); var n = 0L; var sum = 0.0
        fun add(x: Double) { v[(n % cap).toInt()] = x; n++; sum += x }
        fun clear() { n = 0; sum = 0.0 }
        val mean: Double get() = if (n == 0L) Double.NaN else sum / n
        val p95: Double get() { val c = min(n, cap.toLong()).toInt(); if (c == 0) return Double.NaN; val s = v.copyOf(c); s.sort(); return s[min(c - 1, (c * 0.95).toInt())] }
    }

    init {
        setEGLContextClientVersion(3)
        setEGLConfigChooser(8, 8, 8, 8, 0, 0)
        preserveEGLContextOnPause = true
        setRenderer(this)
        renderMode = RENDERMODE_WHEN_DIRTY
        // read by screen readers; the picture itself carries no other information
        if (contentDescription == null) contentDescription = "AI avatar"
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
    }

    /** True while a load() is downloading or reading an avatar. */
    public val isLoading: Boolean get() = loadingToken != 0

    /**
     * Loads an avatar and starts drawing it. A bare name is a face from Stork's free library; `asset:///path` reads one from your APK's
     * assets; anything else with a slash is an address or a path of your own, without extension. Downloads are kept in the app's files
     * folder (see [StorkLiveAssets]). A second call while one is loading replaces it: only the last one is shown.
     */
    public fun load(avatar: String) { load(avatar, null, null) }

    /** [load] with the expected SHA-256 of the avatar's `.bin` (hex; a mismatch is reported as [StorkLiveError.IntegrityMismatch]) and an optional version of your choosing. */
    @JvmOverloads
    public fun load(avatar: String, sha256: String?, version: String? = null) {
        if (destroyed) return
        val token = loadToken.incrementAndGet(); loadingToken = token
        if (!glSupported()) { loadingToken = 0; main.post { onError?.invoke(StorkLiveError.Unsupported("this device has no OpenGL ES 3.0")) }; return }
        var lastPct = -1L
        Thread({
            try {
                val p = StorkLiveAssets.load(context, avatar, sha256, version) { got, total ->
                    val pct = if (total > 0) got * 100 / total else got / 1_000_000
                    if (pct != lastPct && token == loadToken.get()) { lastPct = pct; main.post { onLoadProgress?.invoke(got, total) } }
                }
                if (token == loadToken.get()) load(p, Session.faceOf(avatar), token)
            } catch (e: Throwable) { if (token == loadToken.get()) { loadingToken = 0; main.post { onError?.invoke(e) } } }
        }, "stork-live-load").start()
    }

    /** Starts drawing an avatar that is already in memory. Replaces a load() still in progress. */
    public fun load(avatar: AvatarPack) { if (!destroyed) { val t = loadToken.incrementAndGet(); loadingToken = t; load(avatar, "own", t) } }

    private fun glSupported(): Boolean = try {
        ((context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager)?.deviceConfigurationInfo?.reqGlEsVersion ?: 0x30000) >= 0x30000
    } catch (e: Throwable) { true }

    private fun load(avatar: AvatarPack, face: String, token: Int) {
        try {
            val assets = context.assets
            val idleP = idlePack ?: assets.open("storklive/idle.json").use { j -> assets.open("storklive/idle.bin").use { b -> AvatarPack.fromStreams(j, b) } }
            if (motion == null) motion = assets.open("storklive/motion.json").use { j -> assets.open("storklive/motion.bin").use { b -> LocalMotion(AvatarPack.fromStreams(j, b), idleP.floats("rest")) } }
                .also { it.gain = mouthGain; it.gateThreshold = mouthGateThreshold; voice.motion = it }
            idlePack = idleP
            synchronized(loadLock) {
                if (token != loadToken.get()) return                                 // a newer load() came in meanwhile
                pack = avatar; countFace = face; loadGen++                             // together: the drawing thread reads them as one
            }
            // GLSurfaceView runs queued events as soon as its thread exists, which can be before it has a context (a cached avatar
            // loads faster than the surface appears). Building then crashed inside the first GL call. With no context yet there is
            // nothing to do here: onSurfaceCreated builds whatever `pack` holds. And when the surface came up in between and has
            // already built this very load, building again would announce it ready twice.
            queueEvent { if (EGL14.eglGetCurrentContext() != EGL14.EGL_NO_CONTEXT && builtGen != loadGen) build() }
        } catch (e: Throwable) { if (token == loadToken.get()) main.post { onError?.invoke(e) } } finally { if (loadingToken == token) loadingToken = 0 }
    }

    private val loadLock = Any()
    @Volatile private var loadGen = 0     // goes up with every load()
    private var builtGen = -1             // the load the renderer was last built for (drawing thread)

    private fun build() {   // drawing thread, context current
        val (gen, p) = synchronized(loadLock) { loadGen to (pack ?: return) }
        try {
            builtGen = gen
            renderer?.release(); renderer = null
            val r = AvatarRenderer(p, tightQuads = tightQuads)
            idleDriver = idleDriver ?: IdleDriver(p, idlePack!!, r.rig.km).also { it.idle = idle; it.state = state; it.reduceMotion = calm }
            r.onGpuTime = { ms -> synchronized(statLock) { gpuT.add(ms); val c = pendingCpu.removeFirstOrNull(); if (c != null) both.add(c + ms) } }
            markLink = r.markLink; pictureSize = r.size
            // a new load is a new session, and its band (if any) is decided afresh; a rebuilt context keeps the band it had
            val face = countFace; countFace = null
            if (face != null) notice = null
            r.setNotice(notice)
            synchronized(statLock) { gpuName = r.gpu; gpuTiming = r.gpuTiming; pendingCpu.clear() }
            renderer = r
            if (clock.t0 == 0L) { clock.restart(System.nanoTime()); synchronized(statLock) { sStart = clock.t0 } }
            pacing.reset(nowS())                                                   // a new avatar: misses start from zero, and its hitches are not slowness
            main.post { if (face != null) count(face); onReady?.invoke(); startTicking() }
            requestRender()
        } catch (e: Throwable) { renderer = null; main.post { onError?.invoke(StorkLiveError.Render(e)) } }
    }

    // ---- speaking

    /**
     * Says a whole piece of speech (mono floats at any sample rate; played at that rate). Whatever she was saying is stopped first.
     * [AudioMode.MANAGED] only (throws IllegalStateException in [AudioMode.HOST]).
     */
    public fun speak(pcm: FloatArray, sampleRate: Int) {
        synchronized(statLock) { lipDrawn = 0; lipLate = 0; lipMsPerSecond = 0.0 }
        voice.speak(pcm, sampleRate)
    }

    /**
     * Live sound, piece by piece as it arrives (mono floats at any sample rate). The first piece starts her speaking; each piece is heard
     * `delay` seconds after you append it. [AudioMode.MANAGED] only.
     */
    public fun appendAudio(pcm: FloatArray, sampleRate: Int) {
        if (speech?.isActive != true) synchronized(statLock) { lipDrawn = 0; lipLate = 0; lipMsPerSecond = 0.0 }
        voice.append(pcm, sampleRate)
    }

    /** Stops the voice; the mouth eases back to rest. */
    public fun stop() { voice.stop() }

    /** She is speaking: managed speech is playing, or (in [AudioMode.HOST]) loud sound was pushed and is on her lips now. */
    public val isSpeaking: Boolean get() = speech?.isActive == true || speakingNow

    // ---- lips only (AudioMode.HOST)

    /**
     * [AudioMode.HOST]: sound your app has just handed to the loudspeaker. Any thread; the samples are copied out at once (the buffer may be
     * reused as soon as this returns), with no allocation. Meant to be called straight from LiveKit's / WebRTC's
     * `AudioTrackSink.onData(audioData, bitsPerSample, sampleRate, numberOfChannels, numberOfFrames, …)`.
     * `bitsPerSample`: 16 (signed, little-endian), 32 (float, little-endian) or 8 (unsigned). Interleaved channels are mixed to mono.
     * Read from the buffer's position; `frames` < 0 means everything up to its limit. The position is not changed.
     * Ignored until an avatar has loaded.
     */
    @JvmOverloads
    public fun pushPlayedAudio(data: ByteBuffer, bitsPerSample: Int, sampleRate: Int, channels: Int, frames: Int = -1) {
        voice.push(data, bitsPerSample, sampleRate, channels, frames)
    }

    /** [AudioMode.HOST]: as above, 16-bit samples (interleaved when `channels` > 1). */
    @JvmOverloads
    public fun pushPlayedAudio(data: ShortArray, sampleRate: Int, channels: Int, offset: Int = 0, length: Int = data.size - offset) {
        voice.push(data, offset, length, sampleRate, channels)
    }

    /** [AudioMode.HOST]: as above, float samples -1..1 (interleaved when `channels` > 1). */
    @JvmOverloads
    public fun pushPlayedAudio(data: FloatArray, sampleRate: Int, channels: Int, offset: Int = 0, length: Int = data.size - offset) {
        voice.push(data, offset, length, sampleRate, channels)
    }

    /** Barge-in: forget the sound pushed (or queued) and not yet on her lips; the mouth eases back to rest. Also stops managed speech. */
    public fun flush() { voice.flush() }

    // ---- driving it from outside

    /**
     * The mouth for the next video frame: 16 controls in the first presenter's space (what the lip model produces; they are translated for
     * other faces), as `setMouth` in the Swift package. Call it once per frame, 25 times a second, while there is speech; when no call
     * arrives for a frame, the mouth eases back to rest. Mouth controls given here count as speech for the head. Speech from
     * speak / appendAudio / pushPlayedAudio takes precedence while it has a frame. Any thread.
     */
    public fun setMouth(controls: FloatArray) { pendingMouth = controls.copyOf() }

    /**
     * Tells the view whether she is speaking, for apps that know it better than the sound does (an agent's turn events): true moves the head
     * like a speaker's even across pauses ([ConversationState.SPEAKING]); false returns to [ConversationState.IDLE] if she was speaking.
     */
    public fun setSpeaking(speaking: Boolean) {
        if (speaking) setConversationState(ConversationState.SPEAKING) else if (state == ConversationState.SPEAKING) setConversationState(ConversationState.IDLE)
    }

    /** What the conversation is doing: see [ConversationState]. Any thread. */
    public fun setConversationState(state: ConversationState) { this.state = state; idleDriver?.state = state }

    /** The state last given to [setConversationState] / [setSpeaking]. */
    public val conversationState: ConversationState get() = state

    /**
     * For checking lip sync from outside: the number of the speech frame in the picture drawn last (-1 when the mouth was not driven by speech),
     * followed by that picture's controls (mouth, then eyes). A copy; safe to call from any thread.
     */
    public fun drawnControls(): Pair<Int, FloatArray> = synchronized(statLock) { drawnLipFrame to drawnBs.clone() }

    private fun sessionEnded(s: SpeechSession) {   // the session is already stopped
        synchronized(statLock) { lipDrawn = s.drawn; lipLate = s.late; lipMsPerSecond = s.modelMsPerSecond }
        main.post { onSpeechEnded?.invoke() }
    }

    // ---- counted sessions: tell Stork this avatar was loaded, then how long it speaks. Never waited for; a failure changes nothing here.

    private fun count(face: String) {   // main thread
        try {
            flushUsage()                                             // an avatar loaded earlier into this view: its last word
            val log: (String) -> Unit = { m -> if (debuggable || Log.isLoggable(LOG_TAG, Log.DEBUG)) Log.d(LOG_TAG, m) }
            val base = spokenFrames.get()
            val s = Session(siteKey, face, context.packageName, debuggable, api = telemetryEndpoint, log = log, enabled = telemetryEnabled) { why ->
                // the band across the top: "free key" in a release build without one, or a key that belongs to another site; a tap leads to the key
                val text = Session.noticeText(why); notice = text; log("band: $text")
                queueEvent { renderer?.setNotice(text) }
            }
            session = s; sessionBase = base
            log("session: face=$face app=${context.packageName} debug=$debuggable key=${if (siteKey.isNullOrBlank()) "none" else "set"}")
            counter.execute { s.start() }
            scheduleUsage()
        } catch (e: Throwable) { }
    }

    /** Milliseconds she has spoken since the current session began. */
    private fun spokenMs(): Long = (spokenFrames.get() - sessionBase) * 1000 / IdleDriver.FPS.toLong()

    private fun scheduleUsage() {   // at most once a minute, and only when the total grew (Session.report)
        if (usageTimer != null || session == null) return
        val r = object : Runnable { override fun run() { sendUsage(); main.postDelayed(this, 60_000) } }
        usageTimer = r; main.postDelayed(r, 60_000)
    }

    private fun sendUsage() {
        try { val s = session ?: return; val ms = spokenMs(); counter.execute { s.report(ms) } } catch (e: Throwable) { }
    }

    /** The view is going away or the app is going to the background: stop the timer and report once more. */
    private fun flushUsage() {
        usageTimer?.let { main.removeCallbacks(it) }; usageTimer = null
        sendUsage()
    }

    // ---- the clock: motion moves on 25 times a second, pictures are drawn up to `maxFramesPerSecond` and blended in between

    private fun nowS(): Double = System.nanoTime() / 1e9
    private fun targetFps(): Int = pacing.target(maxFramesPerSecond, degraded, degradedFramesPerSecond)

    private fun startTicking() {
        if (!ticking && isAttachedToWindow && !destroyed) {
            // drawing again (attach, resume, lifecycle): misses start from zero, hitches are not slowness, and the pause is not a gap between steps
            ticking = true; pacing.reset(nowS()); clock.resync()
            Choreographer.getInstance().postFrameCallback(this)
        }
    }
    private fun stopTicking() { if (ticking) { ticking = false; Choreographer.getInstance().removeFrameCallback(this) } }

    override fun doFrame(frameTimeNanos: Long) {
        if (!ticking) return
        val start = clock.t0
        if (start != 0L) {
            // a frame every display tick, at most `maxFramesPerSecond`; motion is blended between the 25 steps a second. A phone that misses
            // steps draws 30 a second, then one frame per step (FramePacing); a hot phone at most `degradedFramesPerSecond`. Steps passed
            // without a picture are counted and stepped through by the drawing thread (StepClock).
            val fps = targetFps()
            if (gate.want(frameTimeNanos, start, fps)) requestRender()
            // a low rate (hot phone): ask to be called back only when the next picture is due, not at every vsync
            if (fps < 25) { val delayMs = ((gate.nextDue(fps) - System.nanoTime()) / 1e6 - 4).toLong().coerceIn(0L, 80L); Choreographer.getInstance().postFrameCallbackDelayed(this, delayMs); return }
        }
        Choreographer.getInstance().postFrameCallback(this)
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow(); if (pack != null) startTicking(); scheduleUsage()
        registerSystemListeners(); updateReduceMotion(); updatePerformance()
    }
    override fun onDetachedFromWindow() {
        stopTicking(); stop(); flushUsage(); unregisterSystemListeners()
        if (releaseWhenActivityFinishes && activity()?.let { it.isFinishing || it.isDestroyed } == true) destroy()
        super.onDetachedFromWindow()
    }
    override fun onResume() { super.onResume(); voice.host?.suspended = false; if (pack != null) startTicking(); scheduleUsage(); updateReduceMotion() }
    override fun onPause() { stopTicking(); stop(); voice.host?.suspended = true; flushUsage(); super.onPause() }
    // the app going to the background, also when the activity does not pass on onPause()
    override fun onWindowVisibilityChanged(visibility: Int) {
        super.onWindowVisibilityChanged(visibility)
        if (visibility == VISIBLE) { if (isAttachedToWindow) scheduleUsage() } else flushUsage()
    }

    /** Frees everything. The view cannot be used afterwards. Called by itself when the Activity finishes (see [releaseWhenActivityFinishes]) or with [bindLifecycle]. */
    public fun destroy() {
        if (destroyed) return
        destroyed = true; loadToken.incrementAndGet(); loadingToken = 0
        stopTicking(); voice.release(); flushUsage(); session = null; lips.shutdownNow(); unregisterSystemListeners()
        try { counter.shutdown() } catch (e: Throwable) { }          // not shutdownNow: the last report is still sent
        queueEvent { renderer?.release(); renderer = null }
    }

    /** True after [destroy]. */
    public val isDestroyed: Boolean get() = destroyed

    private fun activity(): Activity? { var c: Context? = context; while (c is ContextWrapper) { if (c is Activity) return c; c = c.baseContext }; return null }

    // ---- the system: headset unplugged, battery saver, heat, "Remove animations"

    private var listening = false
    private var thermalListener: Any? = null
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(c: Context, intent: Intent) {
            when (intent.action) {
                AudioManager.ACTION_AUDIO_BECOMING_NOISY -> if (audioMode == AudioMode.MANAGED) stop()     // the headset was unplugged: do not carry on through the loudspeaker
                PowerManager.ACTION_POWER_SAVE_MODE_CHANGED -> updatePerformance()
            }
        }
    }

    private fun registerSystemListeners() {
        if (listening || destroyed) return
        listening = true
        try {
            val f = IntentFilter().apply { addAction(AudioManager.ACTION_AUDIO_BECOMING_NOISY); addAction(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED) }
            if (Build.VERSION.SDK_INT >= 33) context.registerReceiver(receiver, f, Context.RECEIVER_NOT_EXPORTED) else context.registerReceiver(receiver, f)
        } catch (e: Throwable) { }
        if (Build.VERSION.SDK_INT >= 29) try {
            val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
            val l = PowerManager.OnThermalStatusChangedListener { updatePerformance() }
            pm.addThermalStatusListener(context.mainExecutor, l); thermalListener = l
        } catch (e: Throwable) { }
    }

    private fun unregisterSystemListeners() {
        if (!listening) return
        listening = false
        try { context.unregisterReceiver(receiver) } catch (e: Throwable) { }
        if (Build.VERSION.SDK_INT >= 29) try {
            val l = thermalListener as? PowerManager.OnThermalStatusChangedListener
            if (l != null) (context.getSystemService(Context.POWER_SERVICE) as PowerManager).removeThermalStatusListener(l)
        } catch (e: Throwable) { }
        thermalListener = null
    }

    private fun updateReduceMotion() {
        val off = try { Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f } catch (e: Throwable) { false }
        calm = respectReduceMotion && off; idleDriver?.reduceMotion = calm
    }

    private fun updatePerformance() {
        if (Looper.myLooper() != Looper.getMainLooper()) { main.post { updatePerformance() }; return }
        val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val thermal = if (Build.VERSION.SDK_INT >= 29) try { pm?.currentThermalStatus ?: 0 } catch (e: Throwable) { 0 } else 0
        val saver = try { pm?.isPowerSaveMode == true } catch (e: Throwable) { false }
        val adapt = adaptivePerformance
        val deg = adapt && (thermal >= PowerManager.THERMAL_STATUS_SEVERE || saver)
        val cap = if (!adapt) 0 else if (thermal >= PowerManager.THERMAL_STATUS_SEVERE) 512 else if (thermal >= PowerManager.THERMAL_STATUS_MODERATE) 720 else 0
        if (degraded && !deg) pacing.startGrace(nowS())                    // cooled down: back to the full rate, misses ignored for a moment
        degraded = deg; if (cap != surfaceCap) applySurfaceCap(cap)
        val p = StorkLivePerformance(targetFps().toDouble(), cap, thermal, saver, thermal >= PowerManager.THERMAL_STATUS_CRITICAL)
        if (p != performance) { performance = p; onPerformanceChanged?.invoke(p) }
    }

    private var surfaceCap = 0
    private fun applySurfaceCap(cap: Int) {
        surfaceCap = cap
        val w = width; val h = height
        if (cap > 0 && w > 0 && h > 0 && maxOf(w, h) > cap) { val k = cap.toDouble() / maxOf(w, h); holder.setFixedSize((w * k).roundToInt().coerceAtLeast(1), (h * k).roundToInt().coerceAtLeast(1)) }
        else holder.setSizeFromLayout()
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) { super.onSizeChanged(w, h, oldw, oldh); if (surfaceCap > 0) applySurfaceCap(surfaceCap) }

    // ---- drawing thread

    override fun onSurfaceCreated(gl: GL10?, config: EGLConfig?) {
        renderer?.abandon(); renderer = null                    // a new context: the old one's objects are gone with it
        if (pack != null) build()
    }

    override fun onSurfaceChanged(gl: GL10?, width: Int, height: Int) { viewW = width; viewH = height }

    override fun onDrawFrame(gl: GL10?) {
        val r = renderer; val id = idleDriver
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0); GLES30.glViewport(0, 0, viewW, viewH); GLES30.glDisable(GLES30.GL_SCISSOR_TEST)
        GLES30.glClearColor(0f, 0f, 0f, 1f); GLES30.glClear(GLES30.GL_COLOR_BUFFER_BIT)
        if (r == null || id == null) return
        val now = System.nanoTime(); clock.tick(now); val i = clock.i; val fr = clock.fr
        val dtMs = if (lastDraw == 0L) 40.0 else min(100.0, (now - lastDraw) / 1e6); lastDraw = now
        val sp = speech
        if (clock.newStep) {
            // once per 40 ms step: the speech frame is counted, blinks, head and gestures move on (counts stay per video frame, 25 a second)
            val steps = clock.steps; val skipped = steps - 1                  // steps passed without a picture are counted and stepped through too
            if (clock.gap >= 1 && pacing.stepped(clock.gap, now / 1e9, counting = targetFps() >= 25)) main.post { updatePerformance() }
            // mouth: the speech frame due now if it has arrived (managed speech, or sound pushed by the app), else whatever setMouth gave, else ease back to rest
            val host = voice.host; var mouth: FloatArray? = null; var heard = false; var spoke = false; var drivenFrame = -1
            if (sp != null) {
                mouth = sp.mouth(now, steps); heard = sp.soundHeard(now); spoke = sp.due; if (mouth != null) drivenFrame = sp.lastFrame
                synchronized(statLock) { lipDrawn = sp.drawn; lipLate = sp.late; lipMsPerSecond = sp.modelMsPerSecond }
                // the reply is over: answer "not speaking" before onSpeechEnded is posted, so a listener that checks isSpeaking sees false
                if (sp.ended(now)) { heard = false; spoke = false; if (speakingNow) { speakingNow = false; main.post { onSpeakingChanged?.invoke(false) } }; voice.end(sp) }
            } else if (host != null && audioMode == AudioMode.HOST) {
                mouth = host.mouth(now, hostMouth, steps); heard = host.soundHeard(now); spoke = heard; if (mouth != null) drivenFrame = host.lastFrame
                synchronized(statLock) { lipDrawn = host.drawn; lipLate = host.late; lipMsPerSecond = host.modelMsPerSecond }
            }
            val given = pendingMouth; pendingMouth = null; stepGiven = given
            if (mouth == null && given != null) mouthGivenUntil = now + (SpeechSession.SPEECH_HOLD * 1e9).toLong()
            if (now < mouthGivenUntil) { heard = true; spoke = true }
            // counted as the web client counts: every video frame of the 25 a second during which she is speaking (frames this phone skipped included)
            if (spoke) { spokenFrames.addAndGet(if (wasSpeaking) steps.toLong() else 1L); wasSpeaking = true } else wasSpeaking = false
            val speakingAnswer = heard
            if (speakingAnswer != speakingNow) { speakingNow = speakingAnswer; main.post { onSpeakingChanged?.invoke(speakingAnswer) } }
            if (state == ConversationState.SPEAKING) heard = true
            // steps not drawn (a capped rate, a missed step) are still stepped through, so head, blinks and gestures keep their timing
            for (k in i - skipped until i) id.step(k, heard)
            id.step(i, heard)
            stepFrame = drivenFrame
            synchronized(statLock) { sSteps++; sSkipped += skipped }
        }
        // every drawn frame: the smoothed mouth for this very moment (the SDK's own speech, or host audio; else whatever setMouth gave),
        // blended blinks, head and gestures. Smoothing reads frame f + 1, which has always arrived by now: no added delay in either mode.
        val w = smooth / 4; val hs = voice.host
        val smoothed = if (sp != null) sp.smoothMouth(now, w) else if (hs != null && audioMode == AudioMode.HOST) hs.smoothMouth(now, w, hostSmooth) else null
        id.frame(i, fr, smoothed ?: stepGiven, dtMs)
        val ms = try { r.frame(id.bs, id.pose) } catch (e: Throwable) { renderer = null; main.post { onError?.invoke(StorkLiveError.Render(e)) }; return }
        val done = System.nanoTime()
        synchronized(statLock) {
            if (sDrawn == 0) sFirst = now
            sDrawn++; sLast = now; cpu.add((done - now) / 1e6)
            if (r.gpuTiming == "timer-query") { pendingCpu.addLast((done - now) / 1e6); while (pendingCpu.size > 8) pendingCpu.removeFirst() }
            lag0 = r.lag.clone(); drawnLipFrame = if (smoothed != null) stepFrame else -1; drawnBs = id.bs.clone()
        }
        if (ms.isNaN()) return
        // the finished picture, as large as fits, centred
        val side = min(viewW, viewH); r.present((viewW - side) / 2, (viewH - side) / 2, side, side)
    }

    // ---- statistics

    public val stats: StorkLiveStats get() = synchronized(statLock) {
        val span = if (sDrawn > 1) (sLast - sFirst) / 1e9 else 0.0
        StorkLiveStats(
            seconds = if (sStart == 0L) 0.0 else (System.nanoTime() - sStart) / 1e9,
            framesDrawn = sDrawn, framesSkipped = sSkipped, fps = if (span > 0) (sDrawn - 1) / span else 0.0, stepsShown = sSteps, stepsSkipped = sSkipped,
            cpuMsMean = cpu.mean, cpuMsP95 = cpu.p95, gpuMsMean = gpuT.mean, gpuMsP95 = gpuT.p95, frameMsMean = both.mean, frameMsP95 = both.p95,
            sortMsMean = if (lag0[0] > lagBase[0]) (lag0[2] - lagBase[2]) / (lag0[0] - lagBase[0]) else Double.NaN,
            orderAgeFrames = if (lag0[0] > lagBase[0]) (lag0[1] - lagBase[1]) / (lag0[0] - lagBase[0]) else Double.NaN,
            lipFramesDrawn = lipDrawn, lipFramesLate = lipLate, lipModelMsPerSecond = lipMsPerSecond, gpu = gpuName, gpuTiming = gpuTiming,
        )
    }
    private var lagBase = DoubleArray(3)

    /** Starts the frame statistics afresh (the lip counters restart with each speak). */
    public fun resetStats(): Unit = synchronized(statLock) { sDrawn = 0; sSteps = 0; sSkipped = 0; sStart = System.nanoTime(); sFirst = 0; sLast = 0; cpu.clear(); gpuT.clear(); both.clear(); pendingCpu.clear(); lagBase = lag0.clone() }

    // ---- the mark of a free avatar is a link, as on the web; so is the band, which leads to the free key

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (!watermarkTapsEnabled) return super.onTouchEvent(event)
        val link = markLink; val band = notice != null
        if (link == null && !band) return super.onTouchEvent(event)
        val side = min(width, height); if (side <= 0) return super.onTouchEvent(event)
        val k = pictureSize.toFloat() / side; val x = (event.x - (width - side) / 2f) * k; val y = (event.y - (height - side) / 2f) * k
        val onBand = band && x >= 0 && x <= pictureSize && y >= 0 && y <= NoticeBand.HEIGHT
        val onMark = link != null && x >= link[0] && x <= link[0] + link[2] && y >= link[1] && y <= link[1] + link[3]
        if (!onBand && !onMark) return super.onTouchEvent(event)
        if (event.actionMasked == MotionEvent.ACTION_UP) { performClick(); try { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(if (onBand) Session.KEY_LINK else Watermark.LINK)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) } catch (e: Exception) { } }
        return true
    }

    private companion object { const val LOG_TAG = "StorkLive" }

    override fun performClick(): Boolean = super.performClick()
}
