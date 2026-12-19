// Downloaded avatars, kept on disk so the next start needs no network. Nothing here touches Android (StorkLiveAssets passes in the
// folder), so it is unit-tested on a desktop JVM against a small local server.
//
//  - Kept in the app's files folder (not the cache folder the system may empty), one folder per address + version + expected hash.
//  - A download goes to a ".part" file and is renamed only when complete: its length must match Content-Length (a cut-off download is
//    refused, not cached), it must not be empty, and when a SHA-256 is expected it must match (otherwise the file is deleted).
//  - Without an expected hash or a version, the address may change under the same name (the free library's `@1` tag moves with
//    every release): after `revalidateAfterMs` the files are checked again with If-None-Match / If-Modified-Since, so updates arrive.
//    Offline, the kept copy is used.
package ai.stork.live

import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.Properties

internal class AvatarStore(
    private val root: File,
    private val revalidateAfterMs: Long = 24 * 3600 * 1000L,
    private val now: () -> Long = { System.currentTimeMillis() },
    private val open: (String) -> HttpURLConnection = { URL(it).openConnection() as HttpURLConnection },
) {
    companion object {
        fun sha256Hex(bytes: ByteArray): String = hex(MessageDigest.getInstance("SHA-256").digest(bytes))
        fun hex(d: ByteArray): String { val b = StringBuilder(d.size * 2); for (x in d) b.append(String.format("%02x", x.toInt() and 0xff)); return b.toString() }
        private fun fileSha(f: File): String { val md = MessageDigest.getInstance("SHA-256"); f.inputStream().use { s -> val buf = ByteArray(65536); while (true) { val n = s.read(buf); if (n <= 0) break; md.update(buf, 0, n) } }; return hex(md.digest()) }
    }

    /** The folder an avatar is kept in. */
    fun folder(base: String, version: String?, sha256: String?): File =
        File(root, sha256Hex("$base\n${version.orEmpty()}\n${sha256?.lowercase().orEmpty()}".toByteArray()).substring(0, 32))

    /**
     * Makes sure `<base>.json` and `<base>.bin` are on disk and returns their folder. Blocks. `sha256` is the expected SHA-256 of the
     * .bin (hex), `jsonSha256` of the .json. `onProgress(bytes, total)` reports the .bin's download (total -1 when unknown).
     */
    fun ensure(base: String, sha256: String? = null, jsonSha256: String? = null, version: String? = null, onProgress: ((Long, Long) -> Unit)? = null): File {
        val dir = folder(base, version, sha256); val json = File(dir, "avatar.json"); val bin = File(dir, "avatar.bin"); val metaF = File(dir, "meta.properties")
        val meta = Properties(); if (metaF.isFile) try { metaF.inputStream().use { meta.load(it) } } catch (e: IOException) { }
        val have = json.isFile && json.length() > 0 && bin.isFile && bin.length() > 0
        if (have) {
            if (sha256 != null || jsonSha256 != null) {
                // pinned: check the kept copy (a damaged file is fetched again), never revalidated
                val ok = (sha256 == null || fileSha(bin).equals(sha256, true)) && (jsonSha256 == null || fileSha(json).equals(jsonSha256, true))
                if (ok) return dir
                json.delete(); bin.delete()
            } else {
                val checked = meta.getProperty("checked")?.toLongOrNull() ?: 0L
                if (version != null || now() - checked < revalidateAfterMs) return dir
                try {
                    val pj = download("$base.json", json, null, meta.getProperty("etag.json"), meta.getProperty("lm.json"), null, meta, "json")
                    val pb = download("$base.bin", bin, null, meta.getProperty("etag.bin"), meta.getProperty("lm.bin"), onProgress, meta, "bin")
                    commit(pj, json); commit(pb, bin)
                    meta.setProperty("checked", now().toString()); saveMeta(meta, metaF)
                } catch (e: Exception) { /* offline or a bad answer: the kept copy is used */ }
                return dir
            }
        }
        dir.mkdirs()
        val pj = download("$base.json", json, jsonSha256, null, null, null, meta, "json")!!
        val pb = download("$base.bin", bin, sha256, null, null, onProgress, meta, "bin")!!
        commit(pj, json); commit(pb, bin)
        meta.setProperty("checked", now().toString()); saveMeta(meta, metaF)
        return dir
    }

    fun load(base: String, sha256: String? = null, jsonSha256: String? = null, version: String? = null, onProgress: ((Long, Long) -> Unit)? = null): AvatarPack {
        val dir = ensure(base, sha256, jsonSha256, version, onProgress)
        return AvatarPack(File(dir, "avatar.json").readText(), File(dir, "avatar.bin").readBytes())
    }

    fun clear() { root.deleteRecursively() }

    private fun saveMeta(meta: Properties, f: File) { try { f.outputStream().use { meta.store(it, null) } } catch (e: IOException) { } }

    private fun commit(part: File?, dest: File) {
        if (part == null) return
        dest.delete()
        if (!part.renameTo(dest)) { part.delete(); throw IOException("could not keep ${dest.path}") }
    }

    /** Downloads `url` into `<dest>.part` and returns it, or null when the server says the kept copy is current (304). */
    private fun download(url: String, dest: File, sha256: String?, etag: String?, lastModified: String?, onProgress: ((Long, Long) -> Unit)?, meta: Properties, tag: String): File? {
        val c = try { open(url) } catch (e: IOException) { throw StorkLiveError.Network(url, null, e) }
        val part = File(dest.path + ".part")
        try {
            c.connectTimeout = 15000; c.readTimeout = 30000; c.useCaches = false
            if (etag != null) c.setRequestProperty("If-None-Match", etag)
            if (lastModified != null) c.setRequestProperty("If-Modified-Since", lastModified)
            val code = try { c.responseCode } catch (e: IOException) { throw StorkLiveError.Network(url, null, e) }
            if (code == 304 && (etag != null || lastModified != null)) return null
            if (code != 200) throw StorkLiveError.Network(url, code)
            val length = c.contentLengthLong
            val md = MessageDigest.getInstance("SHA-256"); var got = 0L
            part.parentFile?.mkdirs()
            try {
                c.inputStream.use { inp -> part.outputStream().use { o ->
                    val buf = ByteArray(65536)
                    while (true) { val n = inp.read(buf); if (n < 0) break; o.write(buf, 0, n); md.update(buf, 0, n); got += n; onProgress?.invoke(got, length) }
                } }
            } catch (e: IOException) {
                part.delete()
                if (length > 0 && got < length) throw StorkLiveError.Truncated(url, length, got)
                throw StorkLiveError.Network(url, null, e)
            }
            if ((length >= 0 && got != length) || got == 0L) { part.delete(); throw StorkLiveError.Truncated(url, length, got) }
            val actual = hex(md.digest())
            if (sha256 != null && !actual.equals(sha256, true)) { part.delete(); throw StorkLiveError.IntegrityMismatch(url, sha256.lowercase(), actual) }
            val et = c.getHeaderField("ETag"); if (et != null) meta.setProperty("etag.$tag", et) else meta.remove("etag.$tag")
            val lm = c.getHeaderField("Last-Modified"); if (lm != null) meta.setProperty("lm.$tag", lm) else meta.remove("lm.$tag")
            return part
        } catch (e: StorkLiveError) { part.delete(); throw e } finally { c.disconnect() }
    }
}
