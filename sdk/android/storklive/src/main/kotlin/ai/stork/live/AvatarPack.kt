// Loads a Stork Live data pack (a .json index + a .bin blob) and unpacks the compact number formats.
// A port of src/pack.js. Version 1 of the avatar format is frozen: this reader refuses anything newer.
package ai.stork.live

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.nio.ByteOrder

public class AvatarPackException(message: String) : Exception(message)

public class AvatarPack(manifestJson: String, blob: ByteArray) {
    private class Entry(
        val dtype: String, val shape: IntArray, val offset: Int,
        val q16lo: DoubleArray?, val q16scale: DoubleArray?, val bary2: Boolean, val asInt32: Boolean, val attrs: IntArray?,
    ) { val count: Int get() = shape.fold(1) { a, b -> a * b } }

    private val entries = LinkedHashMap<String, Entry>()
    private val buf: ByteBuffer = ByteBuffer.wrap(blob).order(ByteOrder.LITTLE_ENDIAN)

    /** Size of the .bin blob in bytes. */
    public val byteCount: Int = blob.size

    /** The file's `__format` entry (name, version, ...), or null for files written before it existed. */
    public val format: Map<String, Any?>?

    init {
        val man = try { Json.parse(manifestJson) as? Map<*, *> } catch (e: IllegalArgumentException) { throw AvatarPackException("the index is not readable JSON: ${e.message}") }
            ?: throw AvatarPackException("the index is not a JSON object")
        @Suppress("UNCHECKED_CAST")
        format = man["__format"] as? Map<String, Any?>
        val version = (format?.get("version") as? Double)?.toInt()
        if (version != null && version > FORMAT_VERSION) throw AvatarPackException("this avatar file is format version $version; this client reads up to $FORMAT_VERSION. Update stork-live.")
        for ((k, v) in man) {
            val key = k as String
            if (key.startsWith("__")) continue
            val m = v as? Map<*, *> ?: throw AvatarPackException("entry $key is not an object")
            val dtype = m["dtype"] as? String ?: throw AvatarPackException("entry $key has no dtype")
            val width = WIDTH[dtype] ?: throw AvatarPackException("entry $key has an unknown dtype $dtype")
            val shape = (m["shape"] as? List<*>)?.map { (it as Double).toInt() }?.toIntArray() ?: throw AvatarPackException("entry $key has no shape")
            val offset = (m["offset"] as? Double)?.toInt() ?: throw AvatarPackException("entry $key has no offset")
            val q16 = m["q16"] as? Map<*, *>
            val doubles = { name: String -> (q16?.get(name) as? List<*>)?.map { it as Double }?.toDoubleArray() }
            val e = Entry(dtype, shape, offset, doubles("lo"), doubles("scale"), m["bary2"] == true, m["as"] == "int32", (m["attrs"] as? List<*>)?.map { (it as Double).toInt() }?.toIntArray())
            if (shape.any { it < 0 } || offset < 0 || offset.toLong() + e.count.toLong() * width > blob.size) throw AvatarPackException("entry $key runs past the end of the data")
            if (q16 != null && (e.q16lo == null || e.q16scale == null || shape.isEmpty())) throw AvatarPackException("entry $key has a bad q16 range")
            entries[key] = e
        }
    }

    public val keys: Set<String> get() = entries.keys
    public fun has(key: String): Boolean = entries.containsKey(key)
    private fun entry(key: String): Entry = entries[key] ?: throw AvatarPackException("the file has no entry '$key'")

    /** The shape of the unpacked array (what `__shape` holds in the web client). */
    public fun shape(key: String): IntArray {
        val e = entry(key)
        return when {
            e.q16lo != null -> e.shape
            e.bary2 -> intArrayOf(e.shape[0], 3)
            e.attrs != null -> intArrayOf(e.shape[0], e.shape[1], 14)
            else -> e.shape
        }
    }

    /** An entry as 32-bit floats: plain float32, `q16` (16-bit numbers with a per-column range) or `bary2` (two barycentric weights stored, the third is what is left). */
    public fun floats(key: String): FloatArray {
        val e = entry(key); val n = e.count
        if (e.q16lo != null) {
            val lo = e.q16lo; val sc = e.q16scale!!; val cols = n / e.shape[0].coerceAtLeast(1); val f = FloatArray(n)
            if (lo.size < cols || sc.size < cols) throw AvatarPackException("entry $key: q16 range has fewer columns than the data")
            val raw = raw16(e, n, key)
            for (i in 0 until n) { val c = i % cols; f[i] = (lo[c] + raw[i] * sc[c]).toFloat() }
            return f
        }
        if (e.bary2) {
            val r = e.shape[0]; val raw = raw16(e, r * 2, key); val f = FloatArray(r * 3)
            for (i in 0 until r) { val u = raw[i * 2] / 65535.0; val v = raw[i * 2 + 1] / 65535.0; f[i * 3] = u.toFloat(); f[i * 3 + 1] = v.toFloat(); f[i * 3 + 2] = (1 - u - v).toFloat() }
            return f
        }
        if (e.dtype != "float32") throw AvatarPackException("entry $key is ${e.dtype}, not floats")
        val f = FloatArray(n); buf.duplicate().order(ByteOrder.LITTLE_ENDIAN).position(e.offset).let { (it as ByteBuffer).asFloatBuffer().get(f) }
        return f
    }

    /** An entry as 32-bit integers: int32, or uint16 (with or without `as: int32`). */
    public fun ints(key: String): IntArray {
        val e = entry(key); val n = e.count
        return when (e.dtype) {
            "int32" -> IntArray(n).also { (buf.duplicate().order(ByteOrder.LITTLE_ENDIAN).position(e.offset) as ByteBuffer).asIntBuffer().get(it) }
            "uint16" -> raw16(e, n, key)
            "uint8" -> IntArray(n) { buf.get(e.offset + it).toInt() and 255 }
            "int8" -> IntArray(n) { buf.get(e.offset + it).toInt() }
            else -> throw AvatarPackException("entry $key is ${e.dtype}, not integers")
        }
    }

    /** An int8 or uint8 entry as bytes. With `attrs` (offsets stored for some attributes only) the result is the full 14 the renderer indexes, zeros elsewhere. */
    public fun bytes(key: String): ByteArray {
        val e = entry(key)
        val raw = rawBytes(key)
        val attrs = e.attrs ?: return raw
        val (na, k, c) = Triple(e.shape[0], e.shape[1], e.shape[2]); val f = ByteArray(na * k * 14)
        for (i in 0 until na * k) for (j in 0 until c) f[i * 14 + attrs[j]] = raw[i * c + j]
        return f
    }

    /** An int8 or uint8 entry exactly as stored (for `attrs` entries: only the stored columns; see [attrs]). */
    internal fun rawBytes(key: String): ByteArray {
        val e = entry(key)
        if (e.dtype != "int8" && e.dtype != "uint8") throw AvatarPackException("entry $key is ${e.dtype}, not bytes")
        if (e.attrs != null && (e.shape.size != 3 || e.attrs.size != e.shape[2] || e.attrs.any { it !in 0..13 })) throw AvatarPackException("entry $key has a bad attrs list")
        val out = ByteArray(e.count); (buf.duplicate().position(e.offset) as ByteBuffer).get(out)
        return out
    }

    /** Which of the 14 attribute slots the stored columns of an `attrs` entry are, or null for an entry stored in full. */
    internal fun attrs(key: String): IntArray? = entry(key).attrs?.clone()

    /** The shape as stored in the file. */
    internal fun storedShape(key: String): IntArray = entry(key).shape.clone()

    private fun raw16(e: Entry, n: Int, key: String): IntArray {
        if (e.dtype != "uint16") throw AvatarPackException("entry $key is ${e.dtype}, expected uint16")
        val sb = (buf.duplicate().order(ByteOrder.LITTLE_ENDIAN).position(e.offset) as ByteBuffer).asShortBuffer()
        return IntArray(n) { sb.get(it).toInt() and 0xffff }
    }

    public companion object {
        public const val FORMAT_VERSION: Int = 1
        /** Stork's free library: the npm package stork-live-avatars, served by jsDelivr. */
        public const val LIBRARY: String = "https://cdn.jsdelivr.net/npm/stork-live-avatars@1/"
        private val WIDTH = mapOf("float32" to 4, "int32" to 4, "int8" to 1, "uint8" to 1, "uint16" to 2)

        /** Reads `<base>.json` and `<base>.bin` from disk. */
        public fun fromFiles(base: String): AvatarPack = AvatarPack(File("$base.json").readText(), File("$base.bin").readBytes())

        public fun fromStreams(manifest: InputStream, blob: InputStream): AvatarPack = AvatarPack(manifest.readBytes().toString(Charsets.UTF_8), blob.readBytes())

        /** Where an avatar name leads: a bare name ('a', 'b', ...) is a face from Stork's free library; anything with a slash or colon is an address or path of your own (without extension). */
        public fun address(avatar: String): String = if (avatar.contains('/') || avatar.contains(':')) avatar else LIBRARY + avatar

        /**
         * Downloads (or reads) an avatar. Blocks: call it off the main thread.
         * With [cacheDir], a downloaded file is kept there and read from there the next time (and never checked again: [StorkLiveAssets]
         * keeps files by address and version, checks hashes and picks up updates, and is what [StorkLiveView.load] uses since 0.3.0).
         */
        public fun fetch(avatar: String, cacheDir: File? = null): AvatarPack {
            val base = address(avatar)
            if (!base.startsWith("http://") && !base.startsWith("https://")) return fromFiles(base.removePrefix("file://"))
            val name = base.replace(Regex("[^A-Za-z0-9._-]"), "_")
            val json = get("$base.json", cacheDir?.let { File(it, "$name.json") })
            val bin = get("$base.bin", cacheDir?.let { File(it, "$name.bin") })
            return AvatarPack(json.toString(Charsets.UTF_8), bin)
        }

        private fun get(url: String, cache: File?): ByteArray {
            if (cache != null && cache.isFile && cache.length() > 0) return cache.readBytes()
            val c = URL(url).openConnection() as HttpURLConnection
            c.connectTimeout = 15000; c.readTimeout = 30000
            try {
                if (c.responseCode != 200) throw IOException("$url answered ${c.responseCode}")
                val data = c.inputStream.use { it.readBytes() }
                val length = c.contentLengthLong
                if ((length >= 0 && data.size.toLong() != length) || data.isEmpty()) throw StorkLiveError.Truncated(url, length, data.size.toLong())   // a cut-off download is never kept
                if (cache != null) { cache.parentFile?.mkdirs(); val tmp = File(cache.path + ".part"); tmp.writeBytes(data); tmp.renameTo(cache) }
                return data
            } finally { c.disconnect() }
        }
    }
}
