// A reader for plain WAV files, for handing a recorded sentence to StorkLiveView.speak().
@file:JvmName("Wav")

package ai.stork.live

import kotlin.math.min

/** Reads a 16-bit PCM WAV file's bytes as mono floats (channels averaged) and its sample rate. The data chunk is looked for, not assumed at byte 44. */
public fun readWav(d: ByteArray): Pair<FloatArray, Int> {
    fun tag(p: Int) = String(d, p, 4, Charsets.ISO_8859_1)
    fun u16(p: Int) = (d[p].toInt() and 255) or ((d[p + 1].toInt() and 255) shl 8)
    fun u32(p: Int) = u16(p).toLong() or (u16(p + 2).toLong() shl 16)
    if (d.size < 12 || tag(0) != "RIFF" || tag(8) != "WAVE") throw IllegalArgumentException("not a WAV file")
    var p = 12; var channels = 0; var rate = 0; var ok = false
    while (p + 8 <= d.size) {
        val id = tag(p); val n = u32(p + 4); val body = p + 8
        if (id == "fmt ") { ok = u16(body) == 1 && u16(body + 14) == 16; channels = u16(body + 2); rate = u32(body + 4).toInt() }
        else if (id == "data") {
            if (!ok || channels < 1) throw IllegalArgumentException("WAV must be 16-bit PCM")
            val frames = (min(n, (d.size - body).toLong()) / (2 * channels)).toInt(); val pcm = FloatArray(frames)
            for (i in 0 until frames) { var s = 0.0; for (c in 0 until channels) s += u16(body + (i * channels + c) * 2).toShort() / 32768.0; pcm[i] = (s / channels).toFloat() }
            return pcm to rate
        }
        p = (body + n + (n and 1)).toInt()
    }
    throw IllegalArgumentException("no data chunk")
}
