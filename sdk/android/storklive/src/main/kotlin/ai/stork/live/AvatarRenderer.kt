// The avatar drawn with OpenGL ES 3.0: what `GpuAvatar` in src/gpu.js does with WebGL2, pass for pass.
//   pass 1  mix the stored offsets into a small float texture (24 fetches per texel)
//   pass 2  place, offset, project and blend every Gaussian, back to front, into a 16-bit float picture
//   pass 3  copy to the finished 8-bit 512x512 picture, with the mark of a free avatar composited in
//   present scale the finished picture to the view (the browser does this for a canvas)
// The processor's part (mesh, blend weights) is AvatarRig; the back-to-front order is DrawOrder, run on a background thread:
// a frame is drawn with the newest order that has arrived (one frame old in practice), as the web client does with its worker.
//
// Every method must be called on the thread that owns the OpenGL context (GLSurfaceView's renderer thread, or OffscreenGl).
package ai.stork.live

import android.graphics.Bitmap
import android.graphics.Canvas
import android.opengl.GLES30
import java.nio.ByteBuffer
import java.nio.FloatBuffer
import java.nio.IntBuffer
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicReference

/**
 * backgroundSort: work out the draw order on a background thread (false: on the calling thread, every frame with its own order; for tests).
 * tightQuads: draw each Gaussian in a quad that only covers the pixels it can colour, instead of the web shader's larger square. Same picture
 * (to within rounding), fewer pixels shaded. On by default (since 0.2.0); false gives the web client's shaders, unchanged.
 */
public class AvatarRenderer(pack: AvatarPack, private val backgroundSort: Boolean = true, private val exactZ: Boolean = true, public val tightQuads: Boolean = true) {
    /** the processor's per-frame work */
    internal val rig = AvatarRig(pack)
    private val orderer = DrawOrder(pack)
    /** side of the square picture in pixels (512) */
    public val size: Int = rig.size
    /** GL_RENDERER of the context */
    public val gpu: String = GLES30.glGetString(GLES30.GL_RENDERER) ?: "unknown"
    public val glVersion: String = GLES30.glGetString(GLES30.GL_VERSION) ?: "unknown"
    /** true if the avatar file carries the mark (every free library face); it is then always drawn */
    public val hasMark: Boolean get() = wm != null
    /** the mark's lockup in picture pixels from the top left [left, top, width, height], or null: that part of the picture is a link */
    public val markLink: FloatArray? get() = wm?.linkRect?.let { floatArrayOf(it.left, it.top, it.width(), it.height()) }
    /** how the graphics chip's time is measured: "timer-query", or "none" */
    public val gpuTiming: String

    /** Counters of the background sort: orders applied, their age in frames summed (1 = made from the frame before), sort milliseconds summed. */
    internal val lag = DoubleArray(3)
    /** Milliseconds the graphics chip spent on a frame's three passes, reported a frame or two later (only with gpuTiming == "timer-query"). */
    internal var onGpuTime: ((Double) -> Unit)? = null

    private val n = rig.n; private val oH: Int; private val sH: Int
    private val tStat: Int; private val tB: Int; private val tOff: Int; private val tTri: Int; private val tImg: Int; private val tOut: Int; private var tWm = 0
    private val fOff: Int; private val fImg: Int; private val fOut: Int
    private val pOff: Prog; private val pDraw: Prog; private val pCopy: Prog; private val pPresent: Prog
    private val vao: Int; private val vaoNone: Int; private val ibuf: Int; private val quad: Int
    private val triBuffer: FloatBuffer = FloatBuffer.wrap(rig.triData)
    private val wm: Watermark? = Watermark.of(pack, rig.size)
    private val wmT0 = System.nanoTime()
    private val wmRect: FloatArray
    // the band across the top (Session.kt). With a mark it is drawn on the mark's layer; without one, `overlay` is that layer.
    private var notice: String? = null
    private var overlay = false

    // the draw order
    private var fc = 0; private var haveOrder = false
    private val sorter: ExecutorService? = if (backgroundSort) Executors.newSingleThreadExecutor { r -> Thread(r, "stork-live-order").apply { isDaemon = true; priority = Thread.NORM_PRIORITY + 1 } } else null
    @Volatile private var busy = false
    private val ready = AtomicReference<Sorted?>(null)
    private val spare = ArrayList<IntArray>()
    private class Sorted(val order: IntArray, val seq: Int, val ms: Double)

    // graphics-chip timing
    private val queries = ArrayDeque<Int>(); private val freeQueries = ArrayDeque<Int>()
    private var released = false

    private class Prog(vs: String, fs: String) {
        val p: Int = GLES30.glCreateProgram()
        init {
            for ((type, src) in listOf(GLES30.GL_VERTEX_SHADER to vs, GLES30.GL_FRAGMENT_SHADER to fs)) {
                val s = GLES30.glCreateShader(type); GLES30.glShaderSource(s, src); GLES30.glCompileShader(s)
                val ok = IntArray(1); GLES30.glGetShaderiv(s, GLES30.GL_COMPILE_STATUS, ok, 0)
                if (ok[0] == 0) throw IllegalStateException("shader did not compile: " + GLES30.glGetShaderInfoLog(s))
                GLES30.glAttachShader(p, s); GLES30.glDeleteShader(s)
            }
            GLES30.glLinkProgram(p); val ok = IntArray(1); GLES30.glGetProgramiv(p, GLES30.GL_LINK_STATUS, ok, 0)
            if (ok[0] == 0) throw IllegalStateException("program did not link: " + GLES30.glGetProgramInfoLog(p))
        }
        private val locations = HashMap<String, Int>()
        fun u(name: String): Int = locations.getOrPut(name) { GLES30.glGetUniformLocation(p, name) }
    }

    private fun ftex(w: Int, h: Int, internal: Int, format: Int, type: Int, data: java.nio.Buffer?, filter: Int = GLES30.GL_NEAREST): Int {
        val t = IntArray(1); GLES30.glGenTextures(1, t, 0); GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, t[0])
        GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, internal, w, h, 0, format, type, data)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER, filter); GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER, filter)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE); GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE)
        return t[0]
    }

    private fun target(tex: Int, what: String): Int {
        val f = IntArray(1); GLES30.glGenFramebuffers(1, f, 0); GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, f[0])
        GLES30.glFramebufferTexture2D(GLES30.GL_FRAMEBUFFER, GLES30.GL_COLOR_ATTACHMENT0, GLES30.GL_TEXTURE_2D, tex, 0)
        if (GLES30.glCheckFramebufferStatus(GLES30.GL_FRAMEBUFFER) != GLES30.GL_FRAMEBUFFER_COMPLETE) throw IllegalStateException("$what target not usable on this graphics chip ($gpu)")
        return f[0]
    }

    init {
        val ext = " " + (GLES30.glGetString(GLES30.GL_EXTENSIONS) ?: "") + " "
        if (!ext.contains(" GL_EXT_color_buffer_float ") && !ext.contains(" GL_EXT_color_buffer_half_float ")) throw IllegalStateException("no float render target on this graphics chip ($gpu)")
        gpuTiming = if (ext.contains(" GL_EXT_disjoint_timer_query ")) "timer-query" else "none"
        GLES30.glPixelStorei(GLES30.GL_UNPACK_ALIGNMENT, 1); GLES30.glPixelStorei(GLES30.GL_PACK_ALIGNMENT, 1)
        val nf = rig.nf; val k = rig.k; val na = rig.na
        // ---- static per-Gaussian data: 5 texels each
        val act = pack.ints("act")
        val actOf = IntArray(n) { -1 }; for (a in 0 until na) actOf[act[a]] = a
        sH = (n * 5 + 2047) / 2048; val sd = FloatArray(2048 * sH * 4)
        val bary = pack.floats("bary"); val tid = pack.ints("tid"); val fo = pack.floats("f_off"); val fop = pack.floats("f_op"); val fq = pack.floats("f_q"); val fls = pack.floats("f_ls"); val fcol = pack.floats("f_col")
        for (i in 0 until nf) { val b = i * 20
            sd[b] = bary[i * 3]; sd[b + 1] = bary[i * 3 + 1]; sd[b + 2] = bary[i * 3 + 2]; sd[b + 3] = tid[i].toFloat()
            sd[b + 4] = fo[i * 3]; sd[b + 5] = fo[i * 3 + 1]; sd[b + 6] = fo[i * 3 + 2]; sd[b + 7] = fop[i]
            for (d in 0 until 4) sd[b + 8 + d] = fq[i * 4 + d]
            for (d in 0 until 3) { sd[b + 12 + d] = fls[i * 3 + d]; sd[b + 16 + d] = fcol[i * 3 + d] }
            sd[b + 15] = (actOf[i] + 1).toFloat(); sd[b + 19] = 0f }
        val rp = pack.floats("r_pos"); val rw = pack.floats("r_w"); val rop = pack.floats("r_op"); val rq = pack.floats("r_q"); val rls = pack.floats("r_ls"); val rcol = pack.floats("r_col")
        for (j in 0 until rig.nr) { val i = nf + j; val b = i * 20
            sd[b] = rp[j * 3]; sd[b + 1] = rp[j * 3 + 1]; sd[b + 2] = rp[j * 3 + 2]; sd[b + 3] = rw[j]; sd[b + 7] = rop[j]
            for (d in 0 until 4) sd[b + 8 + d] = rq[j * 4 + d]
            for (d in 0 until 3) { sd[b + 12 + d] = rls[j * 3 + d]; sd[b + 16 + d] = rcol[j * 3 + d] }
            sd[b + 15] = (actOf[i] + 1).toFloat(); sd[b + 19] = 1f }
        tStat = ftex(2048, sH, GLES30.GL_RGBA32F, GLES30.GL_RGBA, GLES30.GL_FLOAT, FloatBuffer.wrap(sd))
        // ---- the stored offsets: one layer per blend set, 4 texels (16 slots, 14 used) per moving Gaussian, signed bytes
        oH = (na * 4 + 1023) / 1024
        val layer = 1024 * oH * 4; val bq = ByteArray(layer * k)
        val raw = pack.rawBytes("Bq"); val cols = pack.storedShape("Bq")[2]; val attrs = pack.attrs("Bq") ?: IntArray(cols) { it }
        for (kk in 0 until k) { val lo = kk * layer; for (a in 0 until na) { val s = (a * k + kk) * cols; val d = lo + a * 16; for (c in 0 until cols) bq[d + attrs[c]] = raw[s + c] } }
        val tb = IntArray(1); GLES30.glGenTextures(1, tb, 0); tB = tb[0]; GLES30.glBindTexture(GLES30.GL_TEXTURE_2D_ARRAY, tB)
        GLES30.glTexImage3D(GLES30.GL_TEXTURE_2D_ARRAY, 0, GLES30.GL_RGBA8_SNORM, 1024, oH, k, 0, GLES30.GL_RGBA, GLES30.GL_BYTE, ByteBuffer.wrap(bq))
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D_ARRAY, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_NEAREST); GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D_ARRAY, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_NEAREST)
        tOff = ftex(1024, oH, GLES30.GL_RGBA16F, GLES30.GL_RGBA, GLES30.GL_HALF_FLOAT, null); fOff = target(tOff, "offset")
        // ---- per-frame triangle data: 8 texels per triangle
        tTri = ftex(1024, rig.triRows, GLES30.GL_RGBA32F, GLES30.GL_RGBA, GLES30.GL_FLOAT, triBuffer)
        // ---- picture target (16-bit float so thin layers do not band), and the finished 8-bit picture
        tImg = ftex(size, size, GLES30.GL_RGBA16F, GLES30.GL_RGBA, GLES30.GL_HALF_FLOAT, null); fImg = target(tImg, "picture")
        tOut = ftex(size, size, GLES30.GL_RGBA8, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, null, GLES30.GL_LINEAR); fOut = target(tOut, "output")
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0)
        pOff = Prog(Shaders.VS_FULL, Shaders.FS_OFF); pDraw = Prog(if (tightQuads) Shaders.VS_TIGHT else Shaders.VS, Shaders.FS); pCopy = Prog(Shaders.VS_FULL, Shaders.FS_COPY); pPresent = Prog(Shaders.VS_FULL, Shaders.FS_PRESENT)
        val ids = IntArray(2); GLES30.glGenVertexArrays(2, ids, 0); vao = ids[0]; vaoNone = ids[1]
        GLES30.glBindVertexArray(vao)
        GLES30.glGenBuffers(2, ids, 0); quad = ids[0]; ibuf = ids[1]
        GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, quad); GLES30.glBufferData(GLES30.GL_ARRAY_BUFFER, 32, FloatBuffer.wrap(floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)), GLES30.GL_STATIC_DRAW)
        GLES30.glEnableVertexAttribArray(0); GLES30.glVertexAttribPointer(0, 2, GLES30.GL_FLOAT, false, 0, 0)
        GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, ibuf); GLES30.glBufferData(GLES30.GL_ARRAY_BUFFER, n * 4, null, GLES30.GL_DYNAMIC_DRAW)
        GLES30.glEnableVertexAttribArray(1); GLES30.glVertexAttribIPointer(1, 1, GLES30.GL_UNSIGNED_INT, 0, 0); GLES30.glVertexAttribDivisor(1, 1)
        GLES30.glBindVertexArray(0)
        // ---- the mark
        wmRect = floatArrayOf(0f, 0f, size.toFloat(), size.toFloat())
        if (wm != null) { wmTexture(); wmDraw(0.0) }
        val e = GLES30.glGetError(); if (e != GLES30.GL_NO_ERROR) throw IllegalStateException("OpenGL error 0x${Integer.toHexString(e)} while setting up on $gpu")
    }

    private fun wmTexture() {
        if (tWm != 0) return
        val t = IntArray(1); GLES30.glGenTextures(1, t, 0); tWm = t[0]; GLES30.glActiveTexture(GLES30.GL_TEXTURE4); GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, tWm)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MIN_FILTER, GLES30.GL_LINEAR); GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_MAG_FILTER, GLES30.GL_LINEAR)
        GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_S, GLES30.GL_CLAMP_TO_EDGE); GLES30.glTexParameteri(GLES30.GL_TEXTURE_2D, GLES30.GL_TEXTURE_WRAP_T, GLES30.GL_CLAMP_TO_EDGE)
    }

    /**
     * Shows a band across the top of the picture with this line of text, or takes it away (null). A port of `setNotice` in src/gpu.js.
     * Call it on the context's thread.
     */
    internal fun setNotice(text: String?) {
        if (released || text == notice) return
        notice = text
        if (wm != null) { wmDraw((System.nanoTime() - wmT0) / 1e9, force = true); return }      // redraw the mark's layer with the band on it
        overlay = text != null
        if (text == null) return
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        NoticeBand.draw(Canvas(bmp), size, text)
        val px = ByteArray(size * size * 4); bmp.copyPixelsToBuffer(ByteBuffer.wrap(px)); bmp.recycle(); unpremultiply(px)
        wmTexture(); GLES30.glActiveTexture(GLES30.GL_TEXTURE4); GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, tWm)
        GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_RGBA, size, size, 0, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, ByteBuffer.wrap(px))
        GLES30.glActiveTexture(GLES30.GL_TEXTURE0)
    }

    private fun wmDraw(t: Double, force: Boolean = false) {
        val w = wm ?: return; val state = Watermark.state(t)
        if (!force && state != "fly" && state == w.drawnState) return
        val px = w.draw(t, notice)
        GLES30.glActiveTexture(GLES30.GL_TEXTURE4); GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, tWm)
        GLES30.glTexImage2D(GLES30.GL_TEXTURE_2D, 0, GLES30.GL_RGBA, size, size, 0, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, px)
    }

    private fun upload(order: IntArray) {
        GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, ibuf); GLES30.glBufferData(GLES30.GL_ARRAY_BUFFER, n * 4, IntBuffer.wrap(order), GLES30.GL_DYNAMIC_DRAW); haveOrder = true
    }

    /**
     * Draws one frame into the finished 512x512 picture. bs: mouth controls then eye controls; pose: 7 head-pose numbers.
     * markTime: for comparisons only, the mark's clock in seconds since it appeared (default: the real clock). It cannot switch the mark off.
     * Returns the milliseconds the processor spent here.
     */
    public fun frame(bs: FloatArray, pose: FloatArray, markTime: Double? = null): Double {
        check(!released) { "renderer was released" }
        val t0 = System.nanoTime()
        rig.update(bs, pose, exactZ)
        // ---- the draw order: worked out off this thread; this frame is drawn with the newest order that has arrived
        val seq = fc++
        if (sorter != null && haveOrder) {
            ready.getAndSet(null)?.let { s -> upload(s.order); lag[0]++; lag[1] += (seq - s.seq).toDouble(); lag[2] += s.ms; synchronized(spare) { spare.add(s.order) } }
            if (!busy) {
                busy = true
                val td = rig.triData.copyOf(rig.nt * 32); val r = rig.r.clone(); val sc = rig.sc; val twz = rig.twz; val c2 = rig.c2.clone()
                val out = synchronized(spare) { if (spare.isEmpty()) IntArray(n) else spare.removeAt(spare.size - 1) }
                sorter.execute { try { val t = System.nanoTime(); orderer.compute(td, r, sc, twz, c2, out); ready.set(Sorted(out, seq, (System.nanoTime() - t) / 1e6)) } finally { busy = false } }
            }
        } else {   // no background sort, or the very first frame: this frame's own order
            val out = synchronized(spare) { if (spare.isEmpty()) IntArray(n) else spare.removeAt(spare.size - 1) }
            orderer.compute(rig.triData, rig.r, rig.sc, rig.twz, rig.c2, out); upload(out); synchronized(spare) { spare.add(out) }
        }
        // ---- uploads: triangle data
        GLES30.glActiveTexture(GLES30.GL_TEXTURE1); GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, tTri)
        triBuffer.rewind(); GLES30.glTexSubImage2D(GLES30.GL_TEXTURE_2D, 0, 0, 0, 1024, rig.triRows, GLES30.GL_RGBA, GLES30.GL_FLOAT, triBuffer)
        pollGpuTimes()
        var query = 0
        if (gpuTiming == "timer-query" && onGpuTime != null && queries.size < 4) {
            query = if (freeQueries.isEmpty()) IntArray(1).also { GLES30.glGenQueries(1, it, 0) }[0] else freeQueries.removeFirst()
            GLES30.glBeginQuery(GL_TIME_ELAPSED_EXT, query)
        }
        GLES30.glDisable(GLES30.GL_DEPTH_TEST); GLES30.glDisable(GLES30.GL_SCISSOR_TEST); GLES30.glDisable(GLES30.GL_CULL_FACE); GLES30.glDisable(GLES30.GL_DITHER); GLES30.glColorMask(true, true, true, true)
        // ---- pass 1: mix the offsets
        GLES30.glDisable(GLES30.GL_BLEND); GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, fOff); GLES30.glViewport(0, 0, 1024, oH)
        GLES30.glUseProgram(pOff.p); GLES30.glBindVertexArray(vaoNone); GLES30.glActiveTexture(GLES30.GL_TEXTURE3); GLES30.glBindTexture(GLES30.GL_TEXTURE_2D_ARRAY, tB)
        GLES30.glUniform1i(pOff.u("uB"), 3); GLES30.glUniform4fv(pOff.u("uCk"), 96, rig.ck, 0); GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, 3)
        // ---- pass 2: place, offset, project and blend every Gaussian
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, fImg); GLES30.glViewport(0, 0, size, size); GLES30.glClearColor(0f, 0f, 0f, 0f); GLES30.glClear(GLES30.GL_COLOR_BUFFER_BIT)
        GLES30.glEnable(GLES30.GL_BLEND); GLES30.glBlendFunc(GLES30.GL_ONE, GLES30.GL_ONE_MINUS_SRC_ALPHA); val d = pDraw; GLES30.glUseProgram(d.p); GLES30.glBindVertexArray(vao)
        GLES30.glActiveTexture(GLES30.GL_TEXTURE0); GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, tStat); GLES30.glActiveTexture(GLES30.GL_TEXTURE2); GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, tOff)
        GLES30.glUniform1i(d.u("uStat"), 0); GLES30.glUniform1i(d.u("uTri"), 1); GLES30.glUniform1i(d.u("uOff"), 2)
        GLES30.glUniform1f(d.u("uSize"), size.toFloat()); GLES30.glUniform1f(d.u("uC"), rig.c); GLES30.glUniform1f(d.u("uD"), rig.d); GLES30.glUniform1f(d.u("uS"), rig.sc.toFloat())
        GLES30.glUniformMatrix3fv(d.u("uR"), 1, true, rig.r, 0); GLES30.glUniform3f(d.u("uTw"), rig.twx.toFloat(), rig.twy.toFloat(), rig.twz.toFloat())
        GLES30.glDrawArraysInstanced(GLES30.GL_TRIANGLE_STRIP, 0, 4, n)
        // ---- pass 3: copy to the finished picture
        if (wm != null) { if (markTime != null) wmDraw(markTime, force = true) else wmDraw((System.nanoTime() - wmT0) / 1e9) }
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, fOut); GLES30.glDisable(GLES30.GL_BLEND); GLES30.glViewport(0, 0, size, size); GLES30.glUseProgram(pCopy.p); GLES30.glBindVertexArray(vaoNone)
        GLES30.glActiveTexture(GLES30.GL_TEXTURE0); GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, tImg); GLES30.glUniform1i(pCopy.u("uImg"), 0)
        GLES30.glActiveTexture(GLES30.GL_TEXTURE4); val layer = wm != null || overlay
        GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, if (layer) tWm else tImg); GLES30.glUniform1i(pCopy.u("uWm"), 4); GLES30.glUniform1f(pCopy.u("uWmOn"), if (layer) 1f else 0f)
        GLES30.glUniform4fv(pCopy.u("uWmRect"), 1, wmRect, 0)
        GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, 3)
        if (query != 0) { GLES30.glEndQuery(GL_TIME_ELAPSED_EXT); queries.addLast(query) }
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0); GLES30.glActiveTexture(GLES30.GL_TEXTURE0)
        return (System.nanoTime() - t0) / 1e6
    }

    private fun pollGpuTimes() {
        val v = IntArray(1)
        while (queries.isNotEmpty()) {
            val q = queries.first()
            GLES30.glGetQueryObjectuiv(q, GLES30.GL_QUERY_RESULT_AVAILABLE, v, 0); if (v[0] == 0) break
            GLES30.glGetQueryObjectuiv(q, GLES30.GL_QUERY_RESULT, v, 0); queries.removeFirst(); freeQueries.addLast(q)
            onGpuTime?.invoke((v[0].toLong() and 0xffffffffL) / 1e6)       // nanoseconds, 32 bits: up to 4.29 s
        }
    }

    /** Draws the finished picture into the rectangle (x, y, w, h; y up from the bottom) of the framebuffer that is bound now (the view's, usually). */
    public fun present(x: Int, y: Int, w: Int, h: Int) {
        GLES30.glDisable(GLES30.GL_BLEND); GLES30.glDisable(GLES30.GL_DEPTH_TEST); GLES30.glDisable(GLES30.GL_SCISSOR_TEST); GLES30.glViewport(x, y, w, h)
        GLES30.glUseProgram(pPresent.p); GLES30.glBindVertexArray(vaoNone)
        GLES30.glActiveTexture(GLES30.GL_TEXTURE0); GLES30.glBindTexture(GLES30.GL_TEXTURE_2D, tOut); GLES30.glUniform1i(pPresent.u("uImg"), 0)
        GLES30.glUniform4f(pPresent.u("uRect"), x.toFloat(), y.toFloat(), w.toFloat(), h.toFloat())
        GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, 3)
    }

    /** Waits until the graphics chip has finished everything asked of it (for measuring only). */
    public fun finish() { GLES30.glFinish() }

    /** The finished picture as size x size RGBA bytes, top row first. Slow (it waits for the graphics chip): for tests and snapshots. */
    public fun readRGBA(): ByteArray {
        val s = size; val px = ByteArray(s * s * 4)
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, fOut); GLES30.glReadBuffer(GLES30.GL_COLOR_ATTACHMENT0)
        GLES30.glReadPixels(0, 0, s, s, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, ByteBuffer.wrap(px)); GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0)
        val out = ByteArray(s * s * 4); for (y in 0 until s) System.arraycopy(px, (s - 1 - y) * s * 4, out, y * s * 4, s * 4)   // OpenGL's first row is the bottom one
        return out
    }

    /** Frees the graphics objects (call on the context's thread) and stops the sorting thread. */
    public fun release() {
        if (released) return; released = true
        sorter?.shutdownNow()
        val tex = intArrayOf(tStat, tB, tOff, tTri, tImg, tOut, tWm); GLES30.glDeleteTextures(tex.size, tex, 0)
        val fb = intArrayOf(fOff, fImg, fOut); GLES30.glDeleteFramebuffers(3, fb, 0)
        val bufs = intArrayOf(quad, ibuf); GLES30.glDeleteBuffers(2, bufs, 0); val vaos = intArrayOf(vao, vaoNone); GLES30.glDeleteVertexArrays(2, vaos, 0)
        for (p in listOf(pOff, pDraw, pCopy, pPresent)) GLES30.glDeleteProgram(p.p)
        val q = (queries + freeQueries).toIntArray(); if (q.isNotEmpty()) GLES30.glDeleteQueries(q.size, q, 0)
    }

    /** Stops the sorting thread without touching OpenGL (when the context is already gone). */
    internal fun abandon() { released = true; sorter?.shutdownNow() }

    private companion object { const val GL_TIME_ELAPSED_EXT = 0x88BF }
}
