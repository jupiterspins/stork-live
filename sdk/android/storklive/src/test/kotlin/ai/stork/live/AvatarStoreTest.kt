package ai.stork.live

import com.sun.net.httpserver.HttpServer
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.net.InetSocketAddress
import java.nio.file.Files

/** The download cache (AvatarStore.kt) against a small server on this machine: integrity, cut-off downloads, revalidation. */
class AvatarStoreTest {
    private class Files0(var json: ByteArray, var bin: ByteArray, var etag: String = "\"v1\"", var shortBy: Int = 0)
    private class Hit(val path: String, val ifNoneMatch: String?)

    private fun server(f: Files0, block: (String, MutableList<Hit>) -> Unit) {
        val hits = java.util.Collections.synchronizedList(ArrayList<Hit>())
        val s = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        s.createContext("/") { x ->
            val inm = x.requestHeaders.getFirst("If-None-Match"); hits.add(Hit(x.requestURI.path, inm))
            val body = if (x.requestURI.path.endsWith(".json")) f.json else f.bin
            x.responseHeaders.add("ETag", f.etag)
            if (inm == f.etag) { x.sendResponseHeaders(304, -1); x.close(); return@createContext }
            if (f.shortBy > 0 && x.requestURI.path.endsWith(".bin")) {
                // announce the full length, send less, close: a cut-off download
                x.sendResponseHeaders(200, body.size.toLong())
                try { x.responseBody.write(body, 0, body.size - f.shortBy); x.responseBody.flush() } catch (e: Exception) { }
                x.close(); return@createContext
            }
            x.sendResponseHeaders(200, body.size.toLong()); x.responseBody.use { it.write(body) }
        }
        s.start()
        try { block("http://127.0.0.1:${s.address.port}/faces/a", hits) } finally { s.stop(0) }
    }

    private fun tmp(): File = Files.createTempDirectory("stork-store").toFile()
    private val json = "{}".toByteArray()
    private val bin = ByteArray(200_000) { (it * 31).toByte() }

    @Test fun downloadsOnceThenReadsFromDisk() {
        server(Files0(json, bin)) { base, hits ->
            val root = tmp(); val st = AvatarStore(root)
            var progress = 0L
            val dir = st.ensure(base, onProgress = { got, total -> progress = got; assertEquals(bin.size.toLong(), total) })
            assertEquals(bin.size.toLong(), progress)
            assertArrayEquals(bin, File(dir, "avatar.bin").readBytes())
            assertEquals(2, hits.size)
            st.load(base)                                                    // a valid (empty) avatar, from disk
            assertEquals(2, hits.size)
            assertFalse(File(dir, "avatar.bin.part").exists())
        }
    }

    @Test fun aWrongHashIsRefusedAndNothingIsKept() {
        server(Files0(json, bin)) { base, _ ->
            val root = tmp(); val st = AvatarStore(root)
            val wrong = "0".repeat(64)
            try { st.ensure(base, sha256 = wrong); fail("a wrong hash must be refused") } catch (e: StorkLiveError.IntegrityMismatch) {
                assertEquals(wrong, e.expectedSha256); assertEquals(AvatarStore.sha256Hex(bin), e.actualSha256)
            }
            val dir = st.folder(base, null, wrong)
            assertFalse(File(dir, "avatar.bin").exists()); assertFalse(File(dir, "avatar.bin.part").exists())
            // the right hash: kept, and checked again (not downloaded) next time
            val right = AvatarStore.sha256Hex(bin)
            val d2 = st.ensure(base, sha256 = right.uppercase())
            assertArrayEquals(bin, File(d2, "avatar.bin").readBytes())
            // a file damaged on disk is noticed and fetched again
            File(d2, "avatar.bin").writeBytes(ByteArray(10))
            st.ensure(base, sha256 = right); assertArrayEquals(bin, File(d2, "avatar.bin").readBytes())
        }
    }

    @Test fun aCutOffDownloadIsRefusedAndNothingIsKept() {
        server(Files0(json, bin, shortBy = 50_000)) { base, _ ->
            val root = tmp(); val st = AvatarStore(root)
            try { st.ensure(base); fail("a cut-off download must be refused") } catch (e: StorkLiveError) {
                assertTrue("Truncated or Network, got $e", e is StorkLiveError.Truncated || e is StorkLiveError.Network)
                if (e is StorkLiveError.Truncated) { assertEquals(bin.size.toLong(), e.expectedBytes); assertTrue(e.receivedBytes < bin.size) }
            }
            val dir = st.folder(base, null, null)
            assertFalse(File(dir, "avatar.bin").exists()); assertFalse(File(dir, "avatar.bin.part").exists())
        }
    }

    @Test fun aMovingAddressIsCheckedAgainAndUpdatesArrive() {
        val f = Files0(json, bin)
        server(f) { base, hits ->
            val clock = longArrayOf(1_000_000L); val root = tmp()
            val st = AvatarStore(root, revalidateAfterMs = 1000, now = { clock[0] })
            val dir = st.ensure(base); assertEquals(2, hits.size)
            clock[0] += 500; st.ensure(base); assertEquals("not yet due", 2, hits.size)
            clock[0] += 1000; st.ensure(base)
            assertEquals(4, hits.size); assertEquals(hits.joinToString { it.path + "=" + it.ifNoneMatch } + " / " + File(dir, "meta.properties").readText(), "\"v1\"", hits[3].ifNoneMatch)   // a conditional request, answered 304
            assertArrayEquals(bin, File(dir, "avatar.bin").readBytes())
            // a new release under the same address
            val bin2 = ByteArray(1000) { 7 }; f.bin = bin2; f.etag = "\"v2\""
            clock[0] += 2000; st.ensure(base)
            assertArrayEquals(bin2, File(dir, "avatar.bin").readBytes())
            // a pinned version is never checked again
            val n = hits.size; val st2 = AvatarStore(root, revalidateAfterMs = 0, now = { clock[0] })
            st2.ensure(base, version = "1.2.0"); assertEquals(n + 2, hits.size)
            clock[0] += 99_999; st2.ensure(base, version = "1.2.0"); assertEquals(n + 2, hits.size)
        }
    }

    @Test fun offlineUsesTheKeptCopy() {
        val root = tmp(); var base = ""
        server(Files0(json, bin)) { b, _ -> base = b; AvatarStore(root).ensure(b) }
        val clock = longArrayOf(System.currentTimeMillis() + 10 * 86_400_000L)    // long overdue for a check; the server is gone
        val dir = AvatarStore(root, now = { clock[0] }).ensure(base)
        assertArrayEquals(bin, File(dir, "avatar.bin").readBytes())
    }

    @Test fun aServerErrorIsTyped() {
        val s = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        s.createContext("/") { x -> x.sendResponseHeaders(404, -1); x.close() }; s.start()
        try { AvatarStore(tmp()).ensure("http://127.0.0.1:${s.address.port}/x"); fail() } catch (e: StorkLiveError.Network) { assertEquals(404, e.httpCode) } finally { s.stop(0) }
    }
}
