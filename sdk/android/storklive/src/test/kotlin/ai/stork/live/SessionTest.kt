package ai.stork.live

import com.sun.net.httpserver.HttpServer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetSocketAddress
import java.net.ServerSocket

/** Counted sessions (Session.kt) against a small server on this machine: what is sent, what the answers lead to, and that a failure is silent. */
class SessionTest {
    private class Got(val path: String, val headers: Map<String, List<String>>, val body: String)

    /** Runs `block` with the address of a server that records each request and answers with `reply(path)`. */
    private fun server(reply: (String) -> Pair<Int, String>, block: (String, MutableList<Got>) -> Unit) {
        val got = java.util.Collections.synchronizedList(ArrayList<Got>())
        val s = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        s.createContext("/") { x ->
            got.add(Got(x.requestURI.path, x.requestHeaders.mapKeys { it.key.lowercase() }, x.requestBody.readBytes().toString(Charsets.UTF_8)))
            val (code, text) = reply(x.requestURI.path); val b = text.toByteArray()
            x.sendResponseHeaders(code, b.size.toLong()); x.responseBody.use { it.write(b) }
        }
        s.start()
        try { block("http://127.0.0.1:${s.address.port}/live/v1/", got) } finally { s.stop(0) }
    }

    @Suppress("UNCHECKED_CAST")
    private fun json(s: String) = Json.parse(s) as Map<String, Any?>

    @Test fun faceIsALibraryNameOrOwn() {
        assertEquals("a", Session.faceOf("a")); assertEquals("h", Session.faceOf("h"))
        assertEquals("own", Session.faceOf("https://example.com/faces/anna")); assertEquals("own", Session.faceOf("/data/user/0/app/files/anna")); assertEquals("own", Session.faceOf("file:///x/anna"))
    }

    @Test fun bodyHasExactlyTheAgreedFields() {
        val withKey = json(Session.sessionBody("pk_stork_x", "a", "com.example.app", false))
        assertEquals(mapOf("siteKey" to "pk_stork_x", "face" to "a", "client" to "android", "version" to "0.3.0", "platform" to "android", "app" to "com.example.app"), withKey)
        val debug = json(Session.sessionBody(null, "own", "com.example.app", true))
        assertEquals(mapOf("face" to "own", "client" to "android", "version" to "0.3.0", "platform" to "android", "app" to "com.example.app", "debug" to true), debug)
        assertEquals(mapOf("session" to "s\"1\\", "spokenMs" to 36040.0), json(Session.usageBody("s\"1\\", 36040)))
    }

    @Test fun sessionThenUsage() {
        server({ p -> 200 to if (p.endsWith("/session")) """{"session":"abc123","site":"ok","notice":null}""" else """{"ok":true}""" }) { api, got ->
            val notices = ArrayList<String>()
            val s = Session(" pk_stork_x ", "a", "com.example.app", false, api = api) { notices.add(it) }
            assertTrue(notices.isEmpty())                                    // a key: nothing is shown before the server answers
            s.report(1000); assertEquals(0, got.size)                        // no session yet: nothing to report
            s.start()
            assertEquals("abc123", s.id); assertTrue(notices.isEmpty())
            val first = got[0]
            assertEquals("/live/v1/session", first.path); assertEquals("pk_stork_x", json(first.body)["siteKey"])
            assertEquals(listOf("text/plain"), first.headers["content-type"]); assertNull(first.headers["origin"]); assertNull(first.headers["cookie"])
            assertEquals(listOf("stork-live-android/0.3.0"), first.headers["user-agent"])
            s.report(0); assertEquals(1, got.size)                           // nothing spoken: nothing sent
            s.report(5000); s.report(5000); s.report(4000)                   // only a total that grew is sent
            assertEquals(2, got.size); assertEquals("/live/v1/usage", got[1].path)
            assertEquals(mapOf("session" to "abc123", "spokenMs" to 5000.0), json(got[1].body))
            s.report(9040); assertEquals(9040.0, json(got[2].body)["spokenMs"])
        }
    }

    @Test fun bandWithoutAKeyAtOnceAndWhenTheServerSaysSo() {
        val early = ArrayList<String>()
        Session(null, "a", "com.example.app", false, api = "http://127.0.0.1:1/") { early.add(it) }
        assertEquals(listOf("key"), early)                                   // before any call
        val blank = ArrayList<String>(); Session("  ", "a", "com.example.app", false, api = "http://127.0.0.1:1/") { blank.add(it) }
        assertEquals(listOf("key"), blank)
        server({ 200 to """{"session":"s1","site":"other-site","notice":"site"}""" }) { api, _ ->
            val n = ArrayList<String>(); val s = Session("pk_stork_other", "a", "com.example.app", false, api = api) { n.add(it) }
            s.start(); assertEquals(listOf("site"), n); assertEquals("s1", s.id)
        }
        server({ 200 to """{"session":null,"site":"unregistered","notice":"key"}""" }) { api, got ->
            val n = ArrayList<String>(); val s = Session("pk_stork_wrong", "a", "com.example.app", false, api = api) { n.add(it) }
            s.start(); assertEquals(listOf("key"), n); assertNull(s.id)
            s.report(5000); assertEquals(1, got.size)                        // no session: no usage call
        }
        assertEquals("Stork Live: add your free site key", Session.noticeText("key")); assertEquals("This Stork Live key belongs to another site", Session.noticeText("site"))
    }

    @Test fun neverABandInADebugBuild() {
        server({ 200 to """{"session":"s1","site":"local","notice":"key"}""" }) { api, got ->
            val n = ArrayList<String>(); val s = Session(null, "a", "com.example.app", true, api = api) { n.add(it) }
            s.start()
            assertTrue(n.isEmpty()); assertEquals(true, json(got[0].body)["debug"]); assertFalse(json(got[0].body).containsKey("siteKey"))
        }
    }

    @Test fun failuresAreSilent() {
        val port = ServerSocket(0).use { it.localPort }                       // nothing listens here
        val s = Session("pk_stork_x", "a", "com.example.app", false, api = "http://127.0.0.1:$port/") { throw IllegalStateException("not called") }
        s.start(); assertNull(s.id); s.report(5000)
        server({ 500 to "<html>oops</html>" }) { api, _ -> val t = Session("pk_stork_x", "a", "com.example.app", false, api = api) { }; t.start(); assertNull(t.id) }
        // a callback that throws does not reach the caller either
        Session(null, "a", "com.example.app", false, api = "http://127.0.0.1:$port/") { throw IllegalStateException("boom") }.start()
    }

    @Test fun telemetryOffSendsNothing() {
        val calls = ArrayList<String>()
        val fake: (String, String) -> String = { url, _ -> calls.add(url); """{"session":"abc","notice":null}""" }
        val notices = ArrayList<String>()
        val off = Session("pk_stork_x", "a", "com.example.app", false, enabled = false, http = fake) { notices.add(it) }
        off.start(); off.report(5000); off.report(9000)
        assertTrue("no request at all with telemetry off: $calls", calls.isEmpty())
        assertNull(off.id)
        // the band for a release build without a key needs no call, and is still shown
        Session(null, "a", "com.example.app", false, enabled = false, http = fake) { notices.add(it) }.start()
        assertEquals(listOf("key"), notices); assertTrue(calls.isEmpty())
        // on: the same fake sees both calls, at the configured endpoint
        val on = Session("pk_stork_x", "a", "com.example.app", false, api = "https://example.test/v9/", http = fake) { }
        on.start(); on.report(5000)
        assertEquals(listOf("https://example.test/v9/session", "https://example.test/v9/usage"), calls)
    }
}
