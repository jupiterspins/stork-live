// Stork Live is free for any number of sessions, and every session is counted. A port of src/session.js.
//
// When an avatar has loaded this tells Stork that it happened: the site key, which face, this client's name and version, and the
// app's identifier. While the avatar speaks it reports for how long. Nothing about the person using the app is sent: no device or
// advertising identifier, no audio. The avatar never waits for these calls and works the same if they fail.
//
// A site key is free: https://www.stork.ai/dashboard/live. In a debuggable build of the app none is needed.
// In a release build without one, the avatar shows a small "free key" band.
//
// Nothing here touches Android (the view passes in what it knows), so it is unit-tested on a desktop JVM.
package ai.stork.live

import java.net.HttpURLConnection
import java.net.URL

internal class Session(
    siteKey: String?, private val face: String, private val app: String, private val debug: Boolean,
    private val api: String = API, private val log: (String) -> Unit = {},
    /** false: nothing is sent at all (StorkLiveView.telemetryEnabled). The band for a release build without a key is decided here, with no call. */
    private val enabled: Boolean = true,
    /** the HTTP POST (url, body) -> answer; replaced in tests */
    private val http: (String, String) -> String = ::httpPost,
    /** Called with "key" or "site" when the avatar should show the band; from the constructor or from the thread that calls [start]. Never in a debuggable app. */
    private val onNotice: (String) -> Unit,
) {
    companion object {
        const val VERSION = "0.3.0"
        const val API = "https://www.stork.ai/live/v1/"
        /** Where a tap on the band leads. */
        const val KEY_LINK = "https://www.stork.ai/dashboard/live?ref=live-key"
        const val TIMEOUT_MS = 8000

        /** A bare name ("a", "b", …) is a face from Stork's free library and is named; an address or a path of your own is only called "own". */
        fun faceOf(avatar: String): String = if (avatar.contains('/') || avatar.contains(':') || avatar.contains('\\')) "own" else avatar

        /** The band's text for a notice. */
        fun noticeText(why: String): String = if (why == "site") "This Stork Live key belongs to another site" else "Stork Live: add your free site key"

        fun quote(s: String): String {
            val b = StringBuilder(s.length + 2).append('"')
            for (c in s) when {
                c == '"' -> b.append("\\\""); c == '\\' -> b.append("\\\\"); c == '\n' -> b.append("\\n"); c == '\r' -> b.append("\\r"); c == '\t' -> b.append("\\t")
                c < ' ' || c == ' ' || c == ' ' -> b.append("\\u").append(String.format("%04x", c.code))
                else -> b.append(c)
            }
            return b.append('"').toString()
        }

        /** Everything the session call sends. `siteKey` is left out when there is none, `debug` unless it is true. */
        fun sessionBody(siteKey: String?, face: String, app: String, debug: Boolean): String =
            "{" + (if (siteKey != null) "\"siteKey\":${quote(siteKey)}," else "") +
                "\"face\":${quote(face)},\"client\":\"android\",\"version\":${quote(VERSION)},\"platform\":\"android\",\"app\":${quote(app)}" + (if (debug) ",\"debug\":true" else "") + "}"

        fun usageBody(session: String, spokenMs: Long): String = "{\"session\":${quote(session)},\"spokenMs\":$spokenMs}"
    }

    private val siteKey: String? = siteKey?.trim()?.takeIf { it.isNotEmpty() }
    /** The session's identifier once the server has given one; null before that, and for good if the call failed. */
    @Volatile var id: String? = null; private set
    private var sent = 0L

    init {
        // No key in a release build: say so at once, without waiting for the server.
        if (this.siteKey == null && !debug) notice("key")
    }

    private fun notice(why: String) { try { onNotice(why) } catch (e: Throwable) { } }

    /** Tells Stork the avatar was loaded. Blocks for up to the timeout: call it off the main thread. Never throws. */
    fun start() {
        if (!enabled) { log("session: telemetry is off, nothing sent"); return }
        try {
            val reply = post("session", sessionBody(siteKey, face, app, debug))
            log("session: $reply")
            val j = Json.parse(reply) as? Map<*, *> ?: return
            id = (j["session"] as? String)?.takeIf { it.isNotEmpty() }
            val n = j["notice"]
            if (!debug && (n == "key" || n == "site")) notice(n as String)
        } catch (e: Throwable) { log("session: failed, ignored ($e)") /* counting never gets in the avatar's way */ }
    }

    /** The avatar has spoken `ms` in total. Sent only when there is a session and the total grew. Blocks: call it off the main thread. Never throws. */
    fun report(ms: Long) {
        if (!enabled) return
        try {
            val s = id ?: return
            if (ms <= sent) return
            sent = ms
            val reply = post("usage", usageBody(s, ms))
            log("usage: spokenMs=$ms -> $reply")
        } catch (e: Throwable) { log("usage: failed, ignored ($e)") }
    }

    private fun post(path: String, body: String): String = http(api + path, body)
}

internal fun httpPost(url: String, body: String): String {
    val c = URL(url).openConnection() as HttpURLConnection
    try {
        val bytes = body.toByteArray(Charsets.UTF_8)
        c.requestMethod = "POST"; c.connectTimeout = Session.TIMEOUT_MS; c.readTimeout = Session.TIMEOUT_MS; c.useCaches = false; c.doOutput = true; c.instanceFollowRedirects = false
        c.setRequestProperty("Content-Type", "text/plain")
        // the platform's default User-Agent names the phone's model and system build; this says only what the body already says
        c.setRequestProperty("User-Agent", "stork-live-android/${Session.VERSION}")
        c.setFixedLengthStreamingMode(bytes.size)
        c.outputStream.use { it.write(bytes) }
        val stream = if (c.responseCode >= 400) c.errorStream else c.inputStream
        return stream?.use { it.readBytes().toString(Charsets.UTF_8) } ?: ""
    } finally { c.disconnect() }
}
