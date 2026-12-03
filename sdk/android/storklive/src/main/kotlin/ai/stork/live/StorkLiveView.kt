// Stork Live: a talking avatar drawn natively.
//
//   val face = StorkLiveView(context); layout.addView(face)
//   face.load("a")                                   // "a" to "h" are free library faces; or "https://…/name", or a file path, without extension
//   face.speak(pcm, 24000)                           // her lips follow the sound; the sound is played in step with them
//
// Blinks, head movement and the resting face are produced here (a port of `_tick` in src/stork-live.js), so the avatar is alive
// before, between and after speech. The 16 mouth numbers per video frame come from the lip model running on the device.
package ai.stork.live

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.opengl.GLES30
import android.opengl.GLSurfaceView
import android.os.Handler
import android.os.Looper
import android.util.AttributeSet
import android.view.Choreographer
import android.view.MotionEvent
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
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
    private var idle: IdleDriver? = null
    private var t0 = 0L; private var shown = -1
    private var viewW = 0; private var viewH = 0
    @Volatile private var markLink: FloatArray? = null
    @Volatile private var pictureSize = 512

    // main thread only
    private var requested = -1; private var ticking = false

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
            try { load(AvatarPack.fetch(avatar, cache)) } catch (e: Throwable) { loading = false; main.post { onError?.invoke(e) } }
        }, "stork-live-load").start()
    }

    /** Starts drawing an avatar that is already in memory. */
    public fun load(avatar: AvatarPack) {
        try {
            val assets = context.assets
            val idleP = idlePack ?: assets.open("storklive/idle.json").use { j -> assets.open("storklive/idle.bin").use { b -> AvatarPack.fromStreams(j, b) } }
            if (motion == null) motion = assets.open("storklive/motion.json").use { j -> assets.open("storklive/motion.bin").use { b -> LocalMotion(AvatarPack.fromStreams(j, b), idleP.floats("rest")) } }
            idlePack = idleP; pack = avatar
            queueEvent { build() }
        } catch (e: Throwable) { main.post { onError?.invoke(e) } } finally { loading = false }
    }

    private fun build() {   // drawing thread, context current
        val p = pack ?: return
        try {
            renderer?.release(); renderer = null
            val r = AvatarRenderer(p, tightQuads = tightQuads)
            idle = idle ?: IdleDriver(p, idlePack!!, r.rig.km)
            r.onGpuTime = { ms -> synchronized(statLock) { gpuT.add(ms); val c = pendingCpu.removeFirstOrNull(); if (c != null) both.add(c + ms) } }
            markLink = r.markLink; pictureSize = r.size
            synchronized(statLock) { gpuName = r.gpu; gpuTiming = r.gpuTiming; pendingCpu.clear() }
            renderer = r
            if (t0 == 0L) { t0 = System.nanoTime(); synchronized(statLock) { sStart = t0 } }
            main.post { onReady?.invoke(); startTicking() }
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

    // ---- the 25-a-second clock

    private fun startTicking() { if (!ticking && isAttachedToWindow) { ticking = true; Choreographer.getInstance().postFrameCallback(this) } }
    private fun stopTicking() { if (ticking) { ticking = false; Choreographer.getInstance().removeFrameCallback(this) } }

    override fun doFrame(frameTimeNanos: Long) {
        if (!ticking) return
        val start = t0
        if (start != 0L) { val i = floor((System.nanoTime() - start) / 1e9 * IdleDriver.FPS).toInt(); if (i != requested) { requested = i; requestRender() } }
        Choreographer.getInstance().postFrameCallback(this)
    }

    override fun onAttachedToWindow() { super.onAttachedToWindow(); if (pack != null) startTicking() }
    override fun onDetachedFromWindow() { stopTicking(); stop(); super.onDetachedFromWindow() }
    override fun onResume() { super.onResume(); if (pack != null) startTicking() }
    override fun onPause() { stopTicking(); stop(); super.onPause() }

    /** Frees everything. The view cannot be used afterwards. */
    public fun destroy() {
        stopTicking(); stop(); lips.shutdownNow()
        queueEvent { renderer?.release(); renderer = null }
    }

    // ---- drawing thread

    override fun onSurfaceCreated(gl: GL10?, config: EGLConfig?) {
        renderer?.abandon(); renderer = null                    // a new context: the old one's objects are gone with it
        if (pack != null) build()
    }

    override fun onSurfaceChanged(gl: GL10?, width: Int, height: Int) { viewW = width; viewH = height }

    override fun onDrawFrame(gl: GL10?) {
        val r = renderer; val id = idle
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0); GLES30.glViewport(0, 0, viewW, viewH); GLES30.glDisable(GLES30.GL_SCISSOR_TEST)
        GLES30.glClearColor(0f, 0f, 0f, 1f); GLES30.glClear(GLES30.GL_COLOR_BUFFER_BIT)
        if (r == null || id == null) return
        val now = System.nanoTime(); val i = floor((now - t0) / 1e9 * IdleDriver.FPS).toInt()
        if (i != shown) {
            val skipped = if (shown >= 0) i - shown - 1 else 0; shown = i
            // mouth: the speech frame due now if it has arrived, else ease back to rest
            val sp = speech; var mouth: FloatArray? = null
            if (sp != null) {
                mouth = sp.mouth(now)
                synchronized(statLock) { lipDrawn = sp.drawn; lipLate = sp.late; lipMsPerSecond = sp.modelMsPerSecond }
                if (sp.ended(now) && speech === sp) { speech = null; closeSession(sp) }
            }
            id.tick(i, mouth)
            val ms = try { r.frame(id.bs, id.pose) } catch (e: Throwable) { renderer = null; main.post { onError?.invoke(e) }; return }
            val done = System.nanoTime()
            synchronized(statLock) {
                if (sDrawn == 0) sFirst = now
                sDrawn++; sSkipped += skipped; sLast = now; cpu.add((done - now) / 1e6)
                if (r.gpuTiming == "timer-query") { pendingCpu.addLast((done - now) / 1e6); while (pendingCpu.size > 8) pendingCpu.removeFirst() }
                lag0 = r.lag.clone(); drawnLipFrame = if (mouth != null && sp != null) sp.lastFrame else -1; drawnBs = id.bs.clone()
            }
            if (ms.isNaN()) return
        }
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

    // ---- the mark of a free avatar is a link, as on the web

    override fun onTouchEvent(event: MotionEvent): Boolean {
        val link = markLink ?: return super.onTouchEvent(event)
        val side = min(width, height); if (side <= 0) return super.onTouchEvent(event)
        val k = pictureSize.toFloat() / side; val x = (event.x - (width - side) / 2f) * k; val y = (event.y - (height - side) / 2f) * k
        val hit = x >= link[0] && x <= link[0] + link[2] && y >= link[1] && y <= link[1] + link[3]
        if (!hit) return super.onTouchEvent(event)
        if (event.actionMasked == MotionEvent.ACTION_UP) { performClick(); try { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(Watermark.LINK)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) } catch (e: Exception) { } }
        return true
    }

    override fun performClick(): Boolean = super.performClick()
}
