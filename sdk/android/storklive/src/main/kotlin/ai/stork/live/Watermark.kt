// The mark a free avatar carries: a "Powered by stork.ai" lockup, bottom right, and Stork's bird, which flies in over the picture,
// lands on the lockup's orange disc, and every so often takes off and comes back. Both images come from the avatar file.
// A port of `setWatermark` and `_wmDraw` in src/gpu.js, drawn with android.graphics.Canvas where the web client uses a 2D canvas.
// One round is 26 s: fly in and land (1.7 s), rest, take off at 22 s, away until the next round.
package ai.stork.live

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.os.Build
import java.nio.ByteBuffer
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * The band across the top of the picture with a line of text (Session.kt: a release build without a site key, or a key that belongs
 * to another site). A port of `_noticeDraw` in src/gpu.js. It is drawn on the same layer as the mark; an avatar file without a mark
 * gets that layer just for this (AvatarRenderer.setNotice).
 */
internal object NoticeBand {
    /** Height of the band in picture pixels; the whole band is a link. */
    const val HEIGHT = 40
    private const val LINK_TEXT = "stork.ai/live \u2192"
    private val fill = Paint().apply { color = 0xE00C0C14.toInt() }                     // rgba(12,12,20,0.88)
    private val text = Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply {
        textSize = 17f                                                                  // canvas: '600 17px system-ui'
        typeface = if (Build.VERSION.SDK_INT >= 28) Typeface.create(Typeface.SANS_SERIF, 600, false) else Typeface.create("sans-serif-medium", Typeface.NORMAL)
    }

    fun draw(c: Canvas, size: Int, line: String): Unit = synchronized(this) {
        val s = size.toFloat(); val h = HEIGHT.toFloat()
        c.drawRect(0f, 0f, s, h, fill)
        val fm = text.fontMetrics; val y = h / 2 + 1 - (fm.ascent + fm.descent) / 2    // canvas: textBaseline 'middle' at H / 2 + 1
        // canvas: fillText(text, 14, y, S - 150) squeezes a line that is wider than that
        text.color = 0xFFFAF8F4.toInt(); text.textAlign = Paint.Align.LEFT; text.textScaleX = 1f
        val w = text.measureText(line); if (w > s - 150) text.textScaleX = (s - 150) / w
        c.drawText(line, 14f, y, text)
        text.color = 0xFFF15A29.toInt(); text.textAlign = Paint.Align.RIGHT; text.textScaleX = 1f
        c.drawText(LINK_TEXT, s - 14, y, text)
    }
}

/** A bitmap holds premultiplied colour; a WebGL upload of a 2D canvas is not premultiplied. In place, RGBA bytes. */
internal fun unpremultiply(d: ByteArray) {
    var i = 0; val n = d.size
    while (i < n) { val a = d[i + 3].toInt() and 255
        if (a in 1..254) { val h = a / 2
            d[i] = min(255, ((d[i].toInt() and 255) * 255 + h) / a).toByte(); d[i + 1] = min(255, ((d[i + 1].toInt() and 255) * 255 + h) / a).toByte(); d[i + 2] = min(255, ((d[i + 2].toInt() and 255) * 255 + h) / a).toByte() }
        i += 4 }
}

internal class Watermark private constructor(pack: AvatarPack, private val size: Int) {
    companion object {
        /** Where the mark on a free avatar leads. */
        const val LINK = "https://www.stork.ai/live?ref=live-mark"

        /** null when the avatar file carries no mark (a licensed avatar). A file that carries one that cannot be read is an error, never "no mark". */
        fun of(pack: AvatarPack, size: Int): Watermark? = if (pack.has("wm_pill_png")) Watermark(pack, size) else null

        /** What `_wmDraw` calls the state: the picture of the mark is redrawn only while flying or when the state changes. */
        fun state(t: Double): String { val p = t % 26; return if (p < 1.7 || (p >= 22 && p < 23.3)) "fly" else if (p < 22) (if (t < 2.4) "fly" else "rest") else "away" }

        /** The image followed by copies of half, a quarter, ... of its size (each the average of the pixels it covers), as a browser keeps for shrinking a large image. */
        private fun halves(image: Bitmap): List<Bitmap> {
            val chain = arrayListOf(image); val w0 = image.width; val h0 = image.height
            val src = ByteArray(w0 * h0 * 4); image.copyPixelsToBuffer(ByteBuffer.wrap(src))       // RGBA, alpha premultiplied
            var w = w0; var h = h0
            while (w > 1 || h > 1) {
                w = max(1, w / 2); h = max(1, h / 2)
                val np = ByteArray(w * h * 4); val fx = w0.toDouble() / w; val fy = h0.toDouble() / h; val acc = DoubleArray(4)
                for (y in 0 until h) for (x in 0 until w) {
                    val xa = x * fx; val xb = (x + 1) * fx; val ya = y * fy; val yb = (y + 1) * fy
                    acc.fill(0.0); var area = 0.0
                    var sy = ya.toInt()
                    while (sy < yb && sy < h0) { val wy = min(sy + 1.0, yb) - max(sy.toDouble(), ya)
                        var sx = xa.toInt()
                        while (sx < xb && sx < w0) { val wgt = wy * (min(sx + 1.0, xb) - max(sx.toDouble(), xa))
                            if (wgt > 0) { val o = (sy * w0 + sx) * 4; for (ch in 0 until 4) acc[ch] += wgt * (src[o + ch].toInt() and 255); area += wgt }
                            sx++ }
                        sy++ }
                    for (ch in 0 until 4) np[(y * w + x) * 4 + ch] = (acc[ch] / max(area, 1e-9)).roundToInt().coerceIn(0, 255).toByte()
                }
                val b = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888); b.copyPixelsFromBuffer(ByteBuffer.wrap(np)); chain.add(b)
            }
            return chain
        }
    }

    private val pill: List<Bitmap>; private val bird: List<Bitmap>
    private val birdW: Double; private val birdH: Double
    private val px: Double; private val py: Double; private val pw: Double; private val ph: Double
    private val lx: Double; private val ly: Double; private val k: Double; private val bcx: Double; private val bcy: Double
    /** The lockup's rectangle in picture pixels, measured from the top left (the part of the picture that is a link). */
    val linkRect: RectF

    private val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
    private val canvas = Canvas(bitmap)
    private val layerSize = 256
    private val layer = Bitmap.createBitmap(layerSize, layerSize, Bitmap.Config.ARGB_8888)
    private val layerCanvas = Canvas(layer)
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)
    // canvas: shadowBlur 6 is a Gaussian blur of standard deviation 3; BlurMaskFilter's radius r gives 0.57735 r + 0.5
    private val blur = Paint().apply { maskFilter = BlurMaskFilter(((3 - 0.5) / 0.57735).toFloat(), BlurMaskFilter.Blur.NORMAL) }
    private val shadowPaint = Paint()
    private val dst = RectF()
    private val bytes = ByteArray(size * size * 4)
    private val buffer: ByteBuffer = ByteBuffer.wrap(bytes)
    /** the state last drawn ("" = nothing drawn yet) */
    var drawnState = ""

    init {
        val meta = pack.floats("wm_meta")
        if (meta.size < 8) throw AvatarPackException("wm_meta has fewer than 8 numbers")
        fun image(key: String): Bitmap {
            val d = pack.rawBytes(key); val o = BitmapFactory.Options().apply { inScaled = false; inPreferredConfig = Bitmap.Config.ARGB_8888 }
            return BitmapFactory.decodeByteArray(d, 0, d.size, o) ?: throw AvatarPackException("$key is not a readable image")
        }
        val fullBird = image("wm_bird_png")
        pill = halves(image("wm_pill_png")); bird = halves(fullBird); birdW = fullBird.width.toDouble(); birdH = fullBird.height.toDouble()
        val m = DoubleArray(8) { meta[it].toDouble() }   // [pw, ph, dx, dy, dr, bcx, bcy, br]
        pw = m[0]; ph = m[1]; px = size - pw - 12; py = size - ph - 12
        lx = px + m[2]; ly = py + m[3]; k = m[4] / m[7]; bcx = m[5]; bcy = m[6]
        linkRect = RectF(px.toFloat(), py.toFloat(), (px + pw).toFloat(), (py + ph).toFloat())
    }

    // A browser shrinks a large image in two steps: to the nearest half-size copy that is still at least as large as needed, then smoothly from there.
    private fun drawImage(c: Canvas, chain: List<Bitmap>, x: Double, y: Double, w: Double, h: Double, alpha: Double) {
        var im = chain[0]
        for (i in 1 until chain.size) if (chain[i].width >= abs(w) && chain[i].height >= abs(h)) im = chain[i]
        dst.set(x.toFloat(), y.toFloat(), (x + w).toFloat(), (y + h).toFloat())
        paint.alpha = (alpha * 255).roundToInt().coerceIn(0, 255)
        c.drawBitmap(im, null, dst, paint)
    }

    /** Draws the mark as it looks `t` seconds after it appeared, with the band's line of text across the top if there is one. The result is size x size RGBA bytes, alpha NOT premultiplied, top row first (what WebGL gets from a 2D canvas). */
    fun draw(t: Double, notice: String? = null): ByteBuffer {
        val S = size.toDouble(); val p = t % 26
        fun io(e: Double) = if (e < 0.5) 2 * e * e else 1 - 2 * (1 - e) * (1 - e)
        fun cl(v: Double) = max(0.0, min(1.0, v))
        fun bez(a: DoubleArray, b: DoubleArray, c: DoubleArray, d: DoubleArray, e: Double): DoubleArray { val m = 1 - e
            return doubleArrayOf(m * m * m * a[0] + 3 * m * m * e * b[0] + 3 * m * e * e * c[0] + e * e * e * d[0], m * m * m * a[1] + 3 * m * m * e * b[1] + 3 * m * e * e * c[1] + e * e * e * d[1]) }
        bitmap.eraseColor(0)
        drawImage(canvas, pill, px, py, pw, ph, cl(t / 0.5))
        if (notice != null) NoticeBand.draw(canvas, size, notice)
        var pos: DoubleArray? = null; var sc = 1.0; var rot = 0.0; var flap = 1.0; var al = 1.0
        val L = doubleArrayOf(lx, ly)
        if (p < 1.7) {            // in from the upper left, across the picture, down onto the disc
            val e = io(p / 1.7) * 0.9 + (p / 1.7) * 0.1
            val a = doubleArrayOf(-0.1 * S, 0.22 * S); val b = doubleArrayOf(0.34 * S, 0.16 * S); val c = doubleArrayOf(0.42 * S, 0.8 * S)
            val at = bez(a, b, c, L, e); val n = bez(a, b, c, L, min(1.0, e + 0.02))
            pos = at; rot = atan2(n[1] - at[1], n[0] - at[0]) * 0.4 * (1 - e); sc = 2.6 - 1.6 * e; flap = 1 + sin(p * 22) * 0.07 * (1 - e * e); al = cl(p / 0.15)
        } else if (p < 22) pos = L
        else if (p < 23.3) {      // up and out to the right
            val e = io((p - 22) / 1.3)
            pos = bez(L, doubleArrayOf(0.74 * S, 0.84 * S), doubleArrayOf(0.86 * S, 0.62 * S), doubleArrayOf(1.12 * S, 0.44 * S), e); rot = -0.3 * e; sc = 1 + 1.4 * e; flap = 1 + sin(p * 22) * 0.07 * e; al = 1 - cl((p - 23.1) / 0.2)
        }
        val ps = pos
        if (ps != null) {
            val kk = k * sc
            fun bird(c: Canvas, ox: Int, oy: Int, alpha: Double) {
                c.save(); c.translate((ps[0] - ox).toFloat(), (ps[1] - oy).toFloat()); c.rotate(Math.toDegrees(rot).toFloat()); c.scale(1f, flap.toFloat())
                drawImage(c, bird, -bcx * kk, -bcy * kk, birdW * kk, birdH * kk, alpha); c.restore()
            }
            if (sc > 1.02) {      // canvas: shadowColor rgba(0,0,0,0.45), shadowBlur 6, shadowOffsetY 2. Drawn by hand: the bird alone on a layer, its blurred alpha underneath.
                val ox = ps[0].roundToInt() - layerSize / 2; val oy = ps[1].roundToInt() - layerSize / 2
                layer.eraseColor(0); bird(layerCanvas, ox, oy, 1.0)
                val off = IntArray(2); val shadow = layer.extractAlpha(blur, off)
                shadowPaint.color = 0xff000000.toInt(); shadowPaint.alpha = (0.45 * al * 255).roundToInt().coerceIn(0, 255)
                canvas.drawBitmap(shadow, (ox + off[0]).toFloat(), (oy + off[1] + 2).toFloat(), shadowPaint); shadow.recycle()
                paint.alpha = (al * 255).roundToInt().coerceIn(0, 255)
                canvas.drawBitmap(layer, ox.toFloat(), oy.toFloat(), paint)
            } else bird(canvas, 0, 0, al)
        }
        buffer.rewind(); bitmap.copyPixelsToBuffer(buffer); buffer.rewind()
        unpremultiply(bytes)
        drawnState = state(t)
        return buffer
    }
}
