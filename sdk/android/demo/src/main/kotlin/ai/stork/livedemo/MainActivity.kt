// Stork Live demo: face "a" from the free library, idling; a button makes her say the web example's sentence.
//
// Scripted tests, started with an intent extra so they can be driven from adb; evidence goes to the app's external files folder:
//   adb shell am start -n ai.stork.livedemo/.MainActivity --es test parity     -> parity/plain/*.png, parity/mark/*.png, parity/done.json
//   adb shell am start -n ai.stork.livedemo/.MainActivity --es test lip        -> lip-track.json
//   adb shell am start -n ai.stork.livedemo/.MainActivity --es test live [--ef volume 0] [--ei idle 10] [--ez tight true] [--ez stream true] [--ei repeat 4]   -> stats.json, lip-log.json
// Any run takes [--ez nomark true] and [--es siteKey pk_stork_…] (a debug build needs none; a release build without one shows the "free key" band).
// The examples use the default identifier; a build with -PdemoAppId=<id> is started as <id>/ai.stork.livedemo.MainActivity.
package ai.stork.livedemo

import ai.stork.live.AvatarPack
import ai.stork.live.AvatarRenderer
import ai.stork.live.LipModel
import ai.stork.live.LocalMotion
import ai.stork.live.OffscreenGl
import ai.stork.live.StorkLiveStats
import ai.stork.live.StorkLiveView
import ai.stork.live.readWav
import android.app.Activity
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.os.Debug
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.URL
import java.nio.ByteBuffer

class MainActivity : Activity() {
    private val tag = "StorkLiveDemo"
    private val main = Handler(Looper.getMainLooper())
    private lateinit var status: TextView
    private var face: StorkLiveView? = null
    private val out: File by lazy { getExternalFilesDir(null) ?: filesDir }

    private fun say(text: String) { Log.i(tag, text); main.post { status.text = text } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (Build.VERSION.SDK_INT >= 27) { setShowWhenLocked(true); setTurnScreenOn(true) }
        status = TextView(this).apply { setTextColor(Color.LTGRAY); textSize = 13f; setPadding(32, 24, 32, 24) }
        val column = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(Color.BLACK); gravity = Gravity.CENTER_HORIZONTAL }
        setContentView(column)
        val test = intent.getStringExtra("test")
        if (test == "parity" || test == "lip") {
            column.addView(status)
            Thread({ try { if (test == "parity") parity() else lip() } catch (e: Throwable) { Log.e(tag, "test failed", e); File(out, "$test-error.txt").writeText(Log.getStackTraceString(e)); say("$test failed: $e") } }, "test").start()
            return
        }
        val view = StorkLiveView(this); face = view
        val side = resources.displayMetrics.widthPixels
        column.addView(FrameLayout(this).apply { addView(view, FrameLayout.LayoutParams(side, side)) }, LinearLayout.LayoutParams(side, side).apply { topMargin = 160 })
        val button = Button(this).apply { text = "Speak"; isEnabled = false }
        column.addView(button, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = 48 })
        column.addView(status)
        // --ei repeat N: the sentence N times over, for a long run
        val sample by lazy { val (pcm, rate) = readWav(assets.open("sample.wav").use { it.readBytes() }); val n = intent.getIntExtra("repeat", 1).coerceIn(1, 20)
            (if (n == 1) pcm else FloatArray(pcm.size * n) { pcm[it % pcm.size] }) to rate }
        button.setOnClickListener { val (pcm, rate) = sample; view.speak(pcm, rate) }
        view.onError = { e -> Log.e(tag, "avatar failed", e); say("failed: $e") }
        view.onReady = { android.util.Log.i("StorkLiveDemo", "ready"); button.isEnabled = true; say("face a, idling"); if (test == "live") live(view, sample.first, sample.second) }
        view.siteKey = intent.getStringExtra("siteKey")
        view.volume = intent.getFloatExtra("volume", 1f); view.tightQuads = intent.getBooleanExtra("tight", false)
        say("loading face a…")
        if (intent.getBooleanExtra("nomark", false)) {
            // --ez nomark true: face a as an avatar file of your own would be, without the mark (a copy of its index with the three mark entries left out), to see the band on its own
            Thread({
                try {
                    val base = AvatarPack.address("a")
                    val manifest = bytes("$base.json", File(cacheDir, "parity/a.json")).toString(Charsets.UTF_8); val blob = bytes("$base.bin", File(cacheDir, "parity/a.bin"))
                    view.load(AvatarPack(JSONObject(manifest).apply { remove("wm_pill_png"); remove("wm_bird_png"); remove("wm_meta") }.toString(), blob))
                } catch (e: Throwable) { Log.e(tag, "avatar failed", e); say("failed: $e") }
            }, "nomark").start()
        } else view.load(intent.getStringExtra("avatar") ?: "a")
    }

    override fun onResume() { super.onResume(); face?.onResume() }
    override fun onPause() { face?.onPause(); super.onPause() }
    override fun onDestroy() { face?.destroy(); super.onDestroy() }

    // ---- live: idle for 10 s, then the sentence; statistics for both

    private fun live(view: StorkLiveView, pcm: FloatArray, rate: Int) {
        val idleSeconds = intent.getIntExtra("idle", 10)
        val lipLog = JSONArray(); File(out, "lip-log.json").delete()
        val result = JSONObject(); val launch = System.currentTimeMillis(); val thermalAtStart = thermal()
        File(out, "stats.json").delete()
        view.resetStats(); say("live test: idling for $idleSeconds s")
        main.postDelayed({
            result.put("idle", json(view.stats)); result.put("memoryAfterIdle", memory())
            view.resetStats()
            view.onSpeechEnded = {
                view.onSpeechEnded = null
                result.put("speaking", json(view.stats)); result.put("memoryAfterSpeaking", memory())
                result.put("speechSeconds", pcm.size.toDouble() / rate)
                result.put("device", JSONObject().put("manufacturer", Build.MANUFACTURER).put("model", Build.MODEL).put("soc", if (Build.VERSION.SDK_INT >= 31) Build.SOC_MODEL else Build.HARDWARE).put("android", Build.VERSION.RELEASE).put("sdk", Build.VERSION.SDK_INT))
                result.put("view", JSONObject().put("width", view.width).put("height", view.height).put("displayHz", display?.refreshRate?.toDouble() ?: 0.0))
                result.put("thermalStatus", thermal()); result.put("thermalStatusAtStart", thermalAtStart); result.put("tightQuads", view.tightQuads); result.put("stream", intent.getBooleanExtra("stream", false)); result.put("volume", view.volume.toDouble()); result.put("build", if (BuildConfig.DEBUG) "debug" else "release")
                result.put("secondsSinceLaunch", (System.currentTimeMillis() - launch) / 1000.0)
                File(out, "stats.json").writeText(result.toString(1))
                say("live test done: stats.json written")
            }
            say("live test: speaking at ${System.currentTimeMillis()}")
            // what was on screen, sampled every 10 ms: [milliseconds since speak(), speech frame number or -1, the 16 mouth controls]; compared with the JavaScript model's track afterwards
            val t0 = System.nanoTime(); var last = -2
            val sampler = object : Runnable { override fun run() {
                if (view.onSpeechEnded == null) { File(out, "lip-log.json").writeText(lipLog.toString()); return }
                val (f, bs) = view.drawnControls()
                if (f != last && bs.size >= 16) { last = f; lipLog.put(JSONArray().put((System.nanoTime() - t0) / 1e6).put(f).put(JSONArray().apply { for (j in 0 until 16) put(bs[j].toDouble()) })) }
                main.postDelayed(this, 10)
            } }
            if (intent.getBooleanExtra("stream", false)) {
                // as a voice agent would deliver it: 40 ms pieces in real time through appendAudio(), then stop()
                main.post(sampler)
                Thread({
                    val piece = rate / 25; var o = 0; val start = System.nanoTime()
                    while (o < pcm.size) { val n = minOf(piece, pcm.size - o); view.appendAudio(pcm.copyOfRange(o, o + n), rate); o += n
                        val due = start + o * 1_000_000_000L / rate; val wait = (due - System.nanoTime()) / 1_000_000; if (wait > 0) Thread.sleep(wait) }
                    Thread.sleep(700); main.post { view.stop() }
                }, "stream").start()
            } else { view.speak(pcm, rate); main.post(sampler) }
        }, idleSeconds * 1000L)
    }

    private fun num(v: Double): Any = if (v.isNaN() || v.isInfinite()) JSONObject.NULL else Math.round(v * 1000) / 1000.0

    private fun json(s: StorkLiveStats) = JSONObject()
        .put("seconds", num(s.seconds)).put("framesDrawn", s.framesDrawn).put("stepsShown", s.stepsShown).put("stepsSkipped", s.stepsSkipped).put("fps", num(s.fps))
        .put("cpuMsMean", num(s.cpuMsMean)).put("cpuMsP95", num(s.cpuMsP95)).put("gpuMsMean", num(s.gpuMsMean)).put("gpuMsP95", num(s.gpuMsP95))
        .put("frameMsMean", num(s.frameMsMean)).put("frameMsP95", num(s.frameMsP95)).put("sortMsMean", num(s.sortMsMean)).put("orderAgeFrames", num(s.orderAgeFrames))
        .put("lipFramesDrawn", s.lipFramesDrawn).put("lipFramesLate", s.lipFramesLate).put("lipModelMsPerSecondOfSpeech", num(s.lipModelMsPerSecond))
        .put("gpu", s.gpu).put("gpuTiming", s.gpuTiming)

    private fun memory(): JSONObject {
        val rt = Runtime.getRuntime(); val mi = Debug.MemoryInfo(); Debug.getMemoryInfo(mi); val mb = 1024.0 * 1024.0
        return JSONObject().put("javaHeapUsedMB", num((rt.totalMemory() - rt.freeMemory()) / mb)).put("javaHeapMaxMB", num(rt.maxMemory() / mb))
            .put("nativeHeapAllocatedMB", num(Debug.getNativeHeapAllocatedSize() / mb)).put("totalPssMB", num(mi.totalPss / 1024.0))
            .put("graphicsMB", num((mi.getMemoryStat("summary.graphics")?.toDoubleOrNull() ?: Double.NaN) / 1024.0))
    }

    private fun thermal(): Any {
        if (Build.VERSION.SDK_INT < 29) return JSONObject.NULL
        val s = (getSystemService(Context.POWER_SERVICE) as PowerManager).currentThermalStatus
        return listOf("none", "light", "moderate", "severe", "critical", "emergency", "shutdown").getOrElse(s) { "status $s" }
    }

    // ---- parity: the Swift tools' test frames, drawn offscreen at 512x512 and saved as PNG files

    private fun bytes(url: String, cache: File): ByteArray { if (!cache.isFile) { cache.parentFile?.mkdirs(); cache.writeBytes(URL(url).openStream().use { it.readBytes() }) }; return cache.readBytes() }

    private fun parity() {
        val dir = File(out, "parity"); dir.deleteRecursively(); dir.mkdirs()
        say("parity: downloading face a")
        val base = AvatarPack.address("a")
        val manifest = bytes("$base.json", File(cacheDir, "parity/a.json")).toString(Charsets.UTF_8); val blob = bytes("$base.bin", File(cacheDir, "parity/a.bin"))
        // The test-only way to compare without the mark: a copy of the avatar's index with the three mark entries left out.
        // The library has no switch for it: a file that carries the mark is always drawn with it.
        val plain = JSONObject(manifest).apply { remove("wm_pill_png"); remove("wm_bird_png"); remove("wm_meta") }.toString()
        val frames = JSONArray(assets.open("frames.json").use { it.readBytes() }.toString(Charsets.UTF_8))
        fun floats(a: JSONArray) = FloatArray(a.length()) { a.getDouble(it).toFloat() }
        val gl = OffscreenGl(); val done = JSONObject()
        try {
            for ((name, man) in listOf("plain" to plain, "mark" to manifest)) {
                val pack = AvatarPack(man, blob); val t0 = System.nanoTime()
                val r = AvatarRenderer(pack, backgroundSort = false)
                done.put("gpu", r.gpu).put("glVersion", r.glVersion).put("gpuTiming", r.gpuTiming).put("${name}SetupMs", (System.nanoTime() - t0) / 1e6).put("${name}HasMark", r.hasMark)
                File(dir, name).mkdirs()
                val bmp = Bitmap.createBitmap(r.size, r.size, Bitmap.Config.ARGB_8888)
                for (i in 0 until frames.length()) {
                    val f = frames.getJSONObject(i); val fname = f.getString("name")
                    if (name == "plain" && fname.startsWith("mark-")) continue
                    r.frame(floats(f.getJSONArray("bs")), floats(f.getJSONArray("pose")), if (f.has("t")) f.getDouble("t") else null)
                    bmp.copyPixelsFromBuffer(ByteBuffer.wrap(r.readRGBA()))
                    File(dir, "$name/$fname.png").outputStream().use { bmp.compress(Bitmap.CompressFormat.PNG, 100, it) }
                    say("parity: $name/$fname")
                }
                if (name == "plain") {   // how long one frame takes when nothing else is going on: draw, then wait for the graphics chip
                    val f = frames.getJSONObject(0); val bs = floats(f.getJSONArray("bs")); val pose = floats(f.getJSONArray("pose")); val ms = DoubleArray(60)
                    for (i in ms.indices) { val t = System.nanoTime(); r.frame(bs, pose); r.finish(); ms[i] = (System.nanoTime() - t) / 1e6 }
                    val s = ms.copyOfRange(10, 60); s.sort(); done.put("benchFrameMsMedian", s[25]).put("benchFrameMsMax", s[49])
                    // the same with rasterisation switched off: what is left is the processor's work plus the vertex stage (no pixels are filled)
                    android.opengl.GLES30.glEnable(android.opengl.GLES30.GL_RASTERIZER_DISCARD)
                    for (i in ms.indices) { val t = System.nanoTime(); r.frame(bs, pose); r.finish(); ms[i] = (System.nanoTime() - t) / 1e6 }
                    android.opengl.GLES30.glDisable(android.opengl.GLES30.GL_RASTERIZER_DISCARD)
                    val v = ms.copyOfRange(10, 60); v.sort(); done.put("benchNoRasterMsMedian", v[25])
                }
                r.release()
            }
            // the optional tighter quads: the same four frames (to compare with the plain ones) and the same timing
            run {
                val r = AvatarRenderer(AvatarPack(plain, blob), backgroundSort = false, tightQuads = true)
                File(dir, "tight").mkdirs(); val bmp = Bitmap.createBitmap(r.size, r.size, Bitmap.Config.ARGB_8888)
                for (i in 0 until 4) { val f = frames.getJSONObject(i)
                    r.frame(floats(f.getJSONArray("bs")), floats(f.getJSONArray("pose"))); bmp.copyPixelsFromBuffer(ByteBuffer.wrap(r.readRGBA()))
                    File(dir, "tight/${f.getString("name")}.png").outputStream().use { bmp.compress(Bitmap.CompressFormat.PNG, 100, it) } }
                val f = frames.getJSONObject(0); val bs = floats(f.getJSONArray("bs")); val pose = floats(f.getJSONArray("pose")); val ms = DoubleArray(60)
                for (i in ms.indices) { val t = System.nanoTime(); r.frame(bs, pose); r.finish(); ms[i] = (System.nanoTime() - t) / 1e6 }
                val s = ms.copyOfRange(10, 60); s.sort(); done.put("benchTightFrameMsMedian", s[25])
                r.release()
            }
        } finally { gl.release() }
        File(dir, "done.json").writeText(done.toString(1))
        say("parity done: ${dir.path}")
    }

    // ---- lip: the lip model's track for the sample sentence, in the format sdk/swift/Tools/lip-reference.mjs compares

    private fun lip() {
        val (pcm, rate) = readWav(assets.open("sample.wav").use { it.readBytes() }); check(rate == 16000)
        val weights = assets.open("storklive/motion.json").use { j -> assets.open("storklive/motion.bin").use { b -> AvatarPack.fromStreams(j, b) } }
        val rest = assets.open("storklive/idle.json").use { j -> assets.open("storklive/idle.bin").use { b -> AvatarPack.fromStreams(j, b) } }.floats("rest")
        val chunk = intent.getIntExtra("chunk", 1024)
        fun arr(y: FloatArray, o: Int) = JSONArray().apply { for (j in 0 until 16) put(y[o + j].toDouble()) }
        val raw = JSONArray(); val net = LipModel(weights); var o = 0; var ms = 0.0
        while (o < pcm.size) { val n = minOf(chunk, pcm.size - o); val t = System.nanoTime(); val got = net.push(pcm, o, n); ms += (System.nanoTime() - t) / 1e6; for ((f, y) in got) raw.put(JSONObject().put("f", f).put("y", arr(y, 0))); o += n }
        val gated = JSONArray(); val lm = LocalMotion(weights, rest); lm.open(); o = 0; var ms2 = 0.0
        while (o < pcm.size) { val n = minOf(chunk, pcm.size - o); val t = System.nanoTime(); val got = lm.push(pcm, o, n); ms2 += (System.nanoTime() - t) / 1e6
            if (got != null) for (i in 0 until got.count) gated.put(JSONObject().put("f", got.firstFrame + i).put("y", arr(got.controls, i * 16))); o += n }
        val seconds = pcm.size / 16000.0
        File(out, "lip-track.json").writeText(JSONObject().put("samples", pcm.size).put("chunk", chunk).put("msPerSecondFirstRun", ms / seconds).put("msPerSecondSecondRun", ms2 / seconds).put("raw", raw).put("gated", gated).toString())
        say("lip done: ${raw.length()} frames, ${"%.1f".format(ms / seconds)} then ${"%.1f".format(ms2 / seconds)} ms per second of speech")
    }
}
