// Stork Live: a talking avatar drawn natively.
//
//   val face = StorkLiveView(context); layout.addView(face)
//   face.siteKey = "pk_stork_…"                     // free: https://www.stork.ai/dashboard/live (not needed in a debug build)
//   face.load("a")                                   // "a" to "h" are free library faces; or "https://…/name", or a file path, without extension
//   face.speak(pcm, 24000)                           // her lips follow the sound; the sound is played in step with them
//
// Blinks, head movement and the resting face are produced here (a port of `_tick` in src/stork-live.js), so the avatar is alive
// before, between and after speech. The 16 mouth numbers per video frame come from the lip model running on the device.
package ai.stork.live

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.opengl.EGL14
import android.opengl.GLES30
import android.opengl.GLSurfaceView
import android.os.Handler
import android.os.Looper
import android.util.AttributeSet
import android.util.Log
import android.view.Choreographer
import android.view.MotionEvent
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.opengles.GL10
import kotlin.math.floor
import kotlin.math.min

/** What the view has measured since it started or since [StorkLiveView.resetStats]. Times are milliseconds per drawn frame. */
public data class StorkLiveStats(
    public val seconds: Double,
    public val framesDrawn: Int, val framesSkipped: Int, val fps: Double,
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
)

public class StorkLiveView @JvmOverloads constructor(context: Context, attrs: AttributeSet? = null) : GLSurfaceView(context, attrs), GLSurfaceView.Renderer, Choreographer.FrameCallback {
    /** Called on the main thread when the avatar is loaded and about to be drawn. */
    public var onReady: (() -> Unit)? = null
    /** Called on the main thread when loading or drawing failed. */
    public var onError: ((Throwable) -> Unit)? = null
    /** Called on the main thread when a spoken file has ended, or after stop(). */
    public var onSpeechEnded: (() -> Unit)? = null
    /** Loudness of the voice, 0 to 1 (applies from the next speak or appendAudio that starts a stream). */
    @Volatile public var volume: Float = 1f
    /** Seconds the sound is held back so the lips are ready; null = the lip model's own rule (0.215 s). */
    @Volatile public var delay: Double? = null

    /**
     * Draw each Gaussian in a quad that only covers the pixels it can colour (see AvatarRenderer). The picture is the same and the graphics chip
     * has much less to do; off by default so that the shaders are exactly the web client's. Set it before load().
     */
    @Volatile public var tightQuads: Boolean = true

    /**
     * How the head moves while she is silent: [StorkLiveIdle.NATURAL] (default, a slow small sway), [StorkLiveIdle.STILL] (only breathing
     * and blinks) or [StorkLiveIdle.TRACK] (the speaking movement all the time, as before 0.2.2). While sound is heard she moves like a
     * speaker in every mode. Can be changed at any time.
     */
    /** How much the lips are smoothed between the lip model's 40 ms frames, from 0 (as the model gives them) to 1. Default 0.8: no flicker, no added delay. */
    @Volatile public var smooth: Double = 0.8
    /** Most frames drawn per second (default 60). Motion is worked out 25 times a second and blended in between. A phone that falls behind draws 30, then one frame per step. */
    @Volatile public var maxFramesPerSecond: Int = 60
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

    // set by the loader, used on the drawing thread
    @Volatile private var pack: AvatarPack? = null
    @Volatile private var idlePack: AvatarPack? = null
    @Volatile private var motion: LocalMotion? = null
    @Volatile private var speech: SpeechSession? = null
    @Volatile private var loading = false

    // drawing thread only
    private var renderer: AvatarRenderer? = null
    @Volatile private var idleDriver: IdleDriver? = null
    private var t0 = 0L; private var shown = -1; private var lastDraw = 0L; @Volatile private var missed = 0
    private var viewW = 0; private var viewH = 0
    @Volatile private var markLink: FloatArray? = null
    @Volatile private var pictureSize = 512

    // main thread only
    private var lastRequest = 0L; private var requested = -1; private var ticking = false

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
    private var sDrawn = 0; private var sSkipped = 0; private var sStart = 0L; private var sFirst = 0L; private var sLast = 0L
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
    }

    /** Loads an avatar and starts drawing it. A bare name is a face from Stork's free library; anything with a slash is an address or a path of your own, without extension. */
    public fun load(avatar: String) {
        if (loading) return; loading = true
        val cache = java.io.File(context.cacheDir, "stork-live")
        Thread({
            try { load(AvatarPack.fetch(avatar, cache), Session.faceOf(avatar)) } catch (e: Throwable) { loading = false; main.post { onError?.invoke(e) } }
        }, "stork-live-load").start()
    }

    /** Starts drawing an avatar that is already in memory. */
    public fun load(avatar: AvatarPack) { load(avatar, "own") }

    private fun load(avatar: AvatarPack, face: String) {
        try {
            val assets = context.assets
            val idleP = idlePack ?: assets.open("storklive/idle.json").use { j -> assets.open("storklive/idle.bin").use { b -> AvatarPack.fromStreams(j, b) } }
            if (motion == null) motion = assets.open("storklive/motion.json").use { j -> assets.open("storklive/motion.bin").use { b -> LocalMotion(AvatarPack.fromStreams(j, b), idleP.floats("rest")) } }
            idlePack = idleP
            synchronized(loadLock) { pack = avatar; countFace = face; loadGen++ }   // together: the drawing thread reads them as one
            // GLSurfaceView runs queued events as soon as its thread exists, which can be before it has a context (a cached avatar
            // loads faster than the surface appears). Building then crashed inside the first GL call. With no context yet there is
            // nothing to do here: onSurfaceCreated builds whatever `pack` holds. And when the surface came up in between and has
            // already built this very load, building again would announce it ready twice.
            queueEvent { if (EGL14.eglGetCurrentContext() != EGL14.EGL_NO_CONTEXT && builtGen != loadGen) build() }
        } catch (e: Throwable) { main.post { onError?.invoke(e) } } finally { loading = false }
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
            idleDriver = idleDriver ?: IdleDriver(p, idlePack!!, r.rig.km).also { it.idle = idle }
            r.onGpuTime = { ms -> synchronized(statLock) { gpuT.add(ms); val c = pendingCpu.removeFirstOrNull(); if (c != null) both.add(c + ms) } }
            markLink = r.markLink; pictureSize = r.size
            // a new load is a new session, and its band (if any) is decided afresh; a rebuilt context keeps the band it had
            val face = countFace; countFace = null
            if (face != null) notice = null
            r.setNotice(notice)
            synchronized(statLock) { gpuName = r.gpu; gpuTiming = r.gpuTiming; pendingCpu.clear() }
            renderer = r
            if (t0 == 0L) { t0 = System.nanoTime(); synchronized(statLock) { sStart = t0 } }
            main.post { if (face != null) count(face); onReady?.invoke(); startTicking() }
            requestRender()
        } catch (e: Throwable) { renderer = null; main.post { onError?.invoke(e) } }
    }

    // ---- speaking

    /** Says a whole piece of speech (mono floats at any sample rate). Whatever she was saying is stopped first. */
    public fun speak(pcm: FloatArray, sampleRate: Int) {
        stop()
        val s = newSession() ?: throw IllegalStateException("the avatar is not loaded yet")
        s.append(pcm, sampleRate); s.finish()
    }

    /** Live sound, piece by piece as it arrives (mono floats at any sample rate). The first piece starts her speaking; each piece is heard `delay` seconds after you append it. */
    public fun appendAudio(pcm: FloatArray, sampleRate: Int) {
        val s = speech?.takeIf { it.isActive } ?: newSession() ?: throw IllegalStateException("the avatar is not loaded yet")
        s.append(pcm, sampleRate)
    }

    /** Stops the voice; the mouth eases back to rest. */
    public fun stop() {
        val s = speech ?: return
        speech = null; closeSession(s)
    }

    public val isSpeaking: Boolean get() = speech?.isActive == true

    /**
     * For checking lip sync from outside: the number of the speech frame in the picture drawn last (-1 when the mouth was not driven by speech),
     * followed by that picture's controls (mouth, then eyes). A copy; safe to call from any thread.
     */
    public fun drawnControls(): Pair<Int, FloatArray> = synchronized(statLock) { drawnLipFrame to drawnBs.clone() }

    private fun newSession(): SpeechSession? {
        val m = motion ?: return null
        synchronized(statLock) { lipDrawn = 0; lipLate = 0; lipMsPerSecond = 0.0 }
        return SpeechSession(m, lips, volume, delay).also { speech = it }
    }

    private fun closeSession(s: SpeechSession) {
        synchronized(statLock) { lipDrawn = s.drawn; lipLate = s.late; lipMsPerSecond = s.modelMsPerSecond }
        s.stop(); main.post { onSpeechEnded?.invoke() }
    }

    // ---- counted sessions: tell Stork this avatar was loaded, then how long it speaks. Never waited for; a failure changes nothing here.

    private fun count(face: String) {   // main thread
        try {
            flushUsage()                                             // an avatar loaded earlier into this view: its last word
            val log: (String) -> Unit = { m -> if (debuggable || Log.isLoggable(LOG_TAG, Log.DEBUG)) Log.d(LOG_TAG, m) }
            val base = spokenFrames.get()
            val s = Session(siteKey, face, context.packageName, debuggable, log = log) { why ->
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

    // ---- the 25-a-second clock

    private fun startTicking() { if (!ticking && isAttachedToWindow) { ticking = true; Choreographer.getInstance().postFrameCallback(this) } }
    private fun stopTicking() { if (ticking) { ticking = false; Choreographer.getInstance().removeFrameCallback(this) } }

    override fun doFrame(frameTimeNanos: Long) {
        if (!ticking) return
        val start = t0
        if (start != 0L) {
            // a frame every display tick, at most `maxFramesPerSecond`; motion is blended between the 25 steps a second. A phone that starts
            // missing steps draws 30 a second, and one that keeps missing them goes back to one frame per step (smoothed lips all the same).
            val m = missed
            if (m >= 6) { val i = floor((System.nanoTime() - start) / 1e9 * IdleDriver.FPS).toInt(); if (i != requested) { requested = i; requestRender() } }
            else { val gap = 1e9 / (if (m >= 2) 30 else maxFramesPerSecond.coerceIn(25, 120)); if (frameTimeNanos - lastRequest >= gap - 2_000_000) { lastRequest = frameTimeNanos; requestRender() } }
        }
        Choreographer.getInstance().postFrameCallback(this)
    }

    override fun onAttachedToWindow() { super.onAttachedToWindow(); if (pack != null) startTicking(); scheduleUsage() }
    override fun onDetachedFromWindow() { stopTicking(); stop(); flushUsage(); super.onDetachedFromWindow() }
    override fun onResume() { super.onResume(); if (pack != null) startTicking(); scheduleUsage() }
    override fun onPause() { stopTicking(); stop(); flushUsage(); super.onPause() }
    // the app going to the background, also when the activity does not pass on onPause()
    override fun onWindowVisibilityChanged(visibility: Int) {
        super.onWindowVisibilityChanged(visibility)
        if (visibility == VISIBLE) { if (isAttachedToWindow) scheduleUsage() } else flushUsage()
    }

    /** Frees everything. The view cannot be used afterwards. */
    public fun destroy() {
        stopTicking(); stop(); flushUsage(); session = null; lips.shutdownNow()
        try { counter.shutdown() } catch (e: Throwable) { }          // not shutdownNow: the last report is still sent
        queueEvent { renderer?.release(); renderer = null }
    }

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
        val now = System.nanoTime(); val x = (now - t0) / 1e9 * IdleDriver.FPS; val i = floor(x).toInt(); val fr = x - i
        val dtMs = if (lastDraw == 0L) 40.0 else min(100.0, (now - lastDraw) / 1e6); lastDraw = now
        val sp = speech
        if (i != shown) {
            // once per 40 ms step: the speech frame is counted, blinks and head move on (counts stay per video frame, 25 a second)
            val skipped = if (shown >= 0) i - shown - 1 else 0; shown = i
            if (skipped in 1..4) missed++                                   // steps this phone could not draw in time (a longer gap is a pause, not slowness)
            var heard = false
            if (sp != null) {
                sp.mouth(now); heard = sp.soundHeard(now)
                // counted as the web client counts: every video frame of the 25 a second during which she is speaking (frames this phone had to skip included)
                if (sp.due) { spokenFrames.addAndGet(if (wasSpeaking) (1 + skipped).coerceIn(1, 25).toLong() else 1L); wasSpeaking = true } else wasSpeaking = false
                synchronized(statLock) { lipDrawn = sp.drawn; lipLate = sp.late; lipMsPerSecond = sp.modelMsPerSecond }
                if (sp.ended(now) && speech === sp) { speech = null; closeSession(sp) }
            }
            if (sp == null) wasSpeaking = false
            id.step(i, heard)
            synchronized(statLock) { sSkipped += skipped }
        }
        // every drawn frame: the smoothed mouth for this very moment, blended blinks and head
        val mouth = speech?.smoothMouth(now, smooth / 4)
        id.frame(i, fr, mouth, dtMs)
        val ms = try { r.frame(id.bs, id.pose) } catch (e: Throwable) { renderer = null; main.post { onError?.invoke(e) }; return }
        val done = System.nanoTime()
        synchronized(statLock) {
            if (sDrawn == 0) sFirst = now
            sDrawn++; sLast = now; cpu.add((done - now) / 1e6)
            if (r.gpuTiming == "timer-query") { pendingCpu.addLast((done - now) / 1e6); while (pendingCpu.size > 8) pendingCpu.removeFirst() }
            lag0 = r.lag.clone(); drawnLipFrame = if (mouth != null && sp != null) sp.lastFrame else -1; drawnBs = id.bs.clone()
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
            framesDrawn = sDrawn, framesSkipped = sSkipped, fps = if (span > 0) (sDrawn - 1) / span else 0.0,
            cpuMsMean = cpu.mean, cpuMsP95 = cpu.p95, gpuMsMean = gpuT.mean, gpuMsP95 = gpuT.p95, frameMsMean = both.mean, frameMsP95 = both.p95,
            sortMsMean = if (lag0[0] > lagBase[0]) (lag0[2] - lagBase[2]) / (lag0[0] - lagBase[0]) else Double.NaN,
            orderAgeFrames = if (lag0[0] > lagBase[0]) (lag0[1] - lagBase[1]) / (lag0[0] - lagBase[0]) else Double.NaN,
            lipFramesDrawn = lipDrawn, lipFramesLate = lipLate, lipModelMsPerSecond = lipMsPerSecond, gpu = gpuName, gpuTiming = gpuTiming,
        )
    }
    private var lagBase = DoubleArray(3)

    /** Starts the frame statistics afresh (the lip counters restart with each speak). */
    public fun resetStats(): Unit = synchronized(statLock) { sDrawn = 0; sSkipped = 0; sStart = System.nanoTime(); sFirst = 0; sLast = 0; cpu.clear(); gpuT.clear(); both.clear(); pendingCpu.clear(); lagBase = lag0.clone() }

    // ---- the mark of a free avatar is a link, as on the web; so is the band, which leads to the free key

    override fun onTouchEvent(event: MotionEvent): Boolean {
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
