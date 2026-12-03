package ai.stork.live

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

class AvatarPackTest {
    /** Builds a pack in memory the way the exporter lays one out. */
    private class Builder {
        val bin = java.io.ByteArrayOutputStream(); val man = StringBuilder("{")
        fun add(key: String, dtype: String, shape: List<Int>, data: ByteArray, extra: String = "") {
            while (bin.size() % 4 != 0) bin.write(0)
            if (man.length > 1) man.append(',')
            man.append("\"$key\": {\"dtype\": \"$dtype\", \"shape\": $shape, \"offset\": ${bin.size()}, \"bytes\": ${data.size}$extra}")
            bin.write(data)
        }
        fun u16(vararg v: Int) = ByteBuffer.allocate(v.size * 2).order(ByteOrder.LITTLE_ENDIAN).also { b -> v.forEach { b.putShort(it.toShort()) } }.array()
        fun i32(vararg v: Int) = ByteBuffer.allocate(v.size * 4).order(ByteOrder.LITTLE_ENDIAN).also { b -> v.forEach { b.putInt(it) } }.array()
        fun f32(vararg v: Float) = ByteBuffer.allocate(v.size * 4).order(ByteOrder.LITTLE_ENDIAN).also { b -> v.forEach { b.putFloat(it) } }.array()
        fun pack(format: String = "") = AvatarPack(man.toString() + format + "}", bin.toByteArray())
    }

    @Test fun plainArrays() {
        val b = Builder()
        b.add("f", "float32", listOf(2, 2), b.f32(1.5f, -2f, 3.25f, 1e-7f))
        b.add("i", "int32", listOf(3), b.i32(7, -1, 70000))
        b.add("u", "uint8", listOf(3), byteArrayOf(1, -1, 127))
        val p = b.pack()
        assertArrayEquals(floatArrayOf(1.5f, -2f, 3.25f, 1e-7f), p.floats("f"), 0f)
        assertArrayEquals(intArrayOf(2, 2), p.shape("f"))
        assertArrayEquals(intArrayOf(7, -1, 70000), p.ints("i"))
        assertArrayEquals(byteArrayOf(1, -1, 127), p.bytes("u"))
        assertArrayEquals(intArrayOf(1, 255, 127), p.ints("u"))
        assertTrue(p.has("f")); assertFalse(p.has("nope")); assertNull(p.format)
        assertThrows(AvatarPackException::class.java) { p.floats("nope") }
        assertThrows(AvatarPackException::class.java) { p.floats("i") }
    }

    @Test fun q16PerColumnRange() {
        val b = Builder()
        b.add("q", "uint16", listOf(2, 3), b.u16(0, 65535, 100, 32768, 1, 40000), ", \"q16\": {\"lo\": [-1.0, 10.5, 0.001], \"scale\": [0.5, 0.0001220703125, 3e-05]}")
        b.add("one", "uint16", listOf(3), b.u16(0, 1000, 65535), ", \"q16\": {\"lo\": [-6.41429328918457], \"scale\": [0.00034119924782633447]}")
        val p = b.pack()
        // f = lo[column] + value * scale[column], in doubles, stored as a float (src/pack.js)
        val want = floatArrayOf(-1f, (10.5 + 65535 * 0.0001220703125).toFloat(), (0.001 + 100 * 3e-05).toFloat(), (-1.0 + 32768 * 0.5).toFloat(), (10.5 + 0.0001220703125).toFloat(), (0.001 + 40000 * 3e-05).toFloat())
        assertArrayEquals(want, p.floats("q"), 0f)
        assertArrayEquals(intArrayOf(2, 3), p.shape("q"))
        // a one-dimensional entry has one column
        assertArrayEquals(floatArrayOf((-6.41429328918457).toFloat(), (-6.41429328918457 + 1000 * 0.00034119924782633447).toFloat(), (-6.41429328918457 + 65535 * 0.00034119924782633447).toFloat()), p.floats("one"), 0f)
    }

    @Test fun bary2RestoresTheThirdWeight() {
        val b = Builder()
        b.add("bary", "uint16", listOf(2, 2), b.u16(65535, 0, 13107, 26214), ", \"bary2\": true")
        val p = b.pack(); val f = p.floats("bary")
        assertArrayEquals(intArrayOf(2, 3), p.shape("bary"))
        assertArrayEquals(floatArrayOf(1f, 0f, 0f, (13107 / 65535.0).toFloat(), (26214 / 65535.0).toFloat(), (1 - 13107 / 65535.0 - 26214 / 65535.0).toFloat()), f, 0f)
    }

    @Test fun uint16AsInt32() {
        val b = Builder()
        b.add("tid", "uint16", listOf(3), b.u16(0, 928, 65535), ", \"as\": \"int32\"")
        assertArrayEquals(intArrayOf(0, 928, 65535), b.pack().ints("tid"))
    }

    @Test fun attrsExpandToFourteenSlots() {
        val b = Builder()
        // 2 moving Gaussians x 2 blend sets x 3 stored attributes (slots 0, 2 and 13)
        b.add("Bq", "int8", listOf(2, 2, 3), byteArrayOf(1, 2, 3, -4, -5, -6, 7, 8, 9, 127, -127, 0), ", \"attrs\": [0, 2, 13]")
        val p = b.pack(); val f = p.bytes("Bq")
        assertArrayEquals(intArrayOf(2, 2, 14), p.shape("Bq")); assertArrayEquals(intArrayOf(2, 2, 3), p.storedShape("Bq")); assertArrayEquals(intArrayOf(0, 2, 13), p.attrs("Bq"))
        assertEquals(2 * 2 * 14, f.size)
        val want = ByteArray(56)
        val rows = arrayOf(byteArrayOf(1, 2, 3), byteArrayOf(-4, -5, -6), byteArrayOf(7, 8, 9), byteArrayOf(127, -127, 0))
        for (i in 0 until 4) { want[i * 14] = rows[i][0]; want[i * 14 + 2] = rows[i][1]; want[i * 14 + 13] = rows[i][2] }
        assertArrayEquals(want, f)
        assertEquals(12, p.rawBytes("Bq").size)
    }

    @Test fun refusesANewerFormatAndBrokenFiles() {
        val b = Builder(); b.add("f", "float32", listOf(1), b.f32(1f))
        val ok = b.pack(", \"__format\": {\"name\": \"stork-live-avatar\", \"version\": 1, \"mark\": true}")
        assertEquals(1.0, ok.format!!["version"]); assertEquals(true, ok.format!!["mark"])
        val e = assertThrows(AvatarPackException::class.java) { b.pack(", \"__format\": {\"version\": 2}") }
        assertTrue(e.message!!.contains("format version 2"))
        assertThrows(AvatarPackException::class.java) { AvatarPack("{\"f\": {\"dtype\": \"float32\", \"shape\": [4], \"offset\": 0, \"bytes\": 16}}", ByteArray(8)) }   // runs past the end
        assertThrows(AvatarPackException::class.java) { AvatarPack("not json", ByteArray(0)) }
        assertThrows(AvatarPackException::class.java) { AvatarPack("{\"f\": {\"dtype\": \"float64\", \"shape\": [1], \"offset\": 0}}", ByteArray(8)) }
    }

    @Test fun libraryNamesAndAddresses() {
        assertEquals("https://cdn.jsdelivr.net/npm/stork-live-avatars@1/a", AvatarPack.address("a"))
        assertEquals("https://example.com/x/me", AvatarPack.address("https://example.com/x/me"))
        assertEquals("/data/me", AvatarPack.address("/data/me"))
    }

    /** A real library face, if the avatar library is next to this repository (or at $STORKLIVE_AVATARS). */
    @Test fun readsARealFace() {
        val base = File(System.getProperty("storklive.avatars") ?: "", "a")
        assumeTrue("no avatar library at ${base.parent}", File(base.path + ".json").isFile)
        val p = AvatarPack.fromFiles(base.path)
        val meta = p.floats("meta"); val nf = meta[5].toInt(); val nr = meta[6].toInt()
        assertEquals(512, meta[0].toInt()); assertEquals(137600, nf + nr)
        assertArrayEquals(intArrayOf(nf, 3), p.shape("bary")); assertEquals(24, p.shape("Bq")[1]); assertEquals(14, p.shape("Bq")[2])
        val bary = p.floats("bary"); for (i in 0 until nf) assertEquals(1f, bary[i * 3] + bary[i * 3 + 1] + bary[i * 3 + 2], 1e-6f)
        val tid = p.ints("tid"); val nt = p.shape("tri")[0]; assertTrue(tid.all { it in 0 until nt })
        val q = p.floats("f_q"); assertTrue(q.all { it.isFinite() })
        // the expanded offsets agree with the stored columns
        val full = p.bytes("Bq"); val raw = p.rawBytes("Bq"); val attrs = p.attrs("Bq")!!; val c = attrs.size
        for (i in 0 until 1000) for (j in 0 until c) assertEquals(raw[i * c + j], full[i * 14 + attrs[j]])
        assertTrue(p.has("wm_pill_png")); assertEquals(8, p.floats("wm_meta").size)
        val rig = AvatarRig(p); assertEquals(16, rig.km); assertEquals(3, rig.ke); assertEquals(478, rig.nv)
    }
}
