// speak({url}): fetch a sound file and decode it to mono floats with the phone's own decoders (wav, mp3, m4a/aac, ogg, flac...).
package ai.stork.live.reactnative

import android.content.Context
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.nio.ByteOrder

internal class Pcm(val samples: FloatArray, val sampleRate: Int)

internal object AudioFile {
    private const val MAX_BYTES = 64L * 1024 * 1024
    private const val MAX_SAMPLES = 48000 * 60 * 10          // ten minutes at 48 kHz: 115 MB of floats is already too much to hold

    /** Blocking; call it off the main thread. `cancelled` is asked now and then so a stop() does not wait for a long download. */
    fun load(context: Context, address: String, cancelled: () -> Boolean): Pcm {
        val uri = Uri.parse(address)
        val scheme = uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") {
            // a file path, file://, content:// or android.resource://
            val x = MediaExtractor()
            try {
                if (scheme == null || scheme == "file") x.setDataSource(uri.path ?: address) else x.setDataSource(context, uri, null)
                return decode(x, cancelled)
            } finally { x.release() }
        }
        val dir = File(context.cacheDir, "stork-live").apply { mkdirs() }
        val tmp = File.createTempFile("speak-", ".audio", dir)
        try {
            download(address, tmp, cancelled)
            val x = MediaExtractor()
            try { x.setDataSource(tmp.path); return decode(x, cancelled) } finally { x.release() }
        } finally { tmp.delete() }
    }

    private fun download(address: String, to: File, cancelled: () -> Boolean) {
        var url = URL(address); var hops = 0
        while (true) {
            val c = url.openConnection() as HttpURLConnection
            try {
                c.connectTimeout = 15000; c.readTimeout = 20000; c.instanceFollowRedirects = true
                val code = c.responseCode
                if (code in 300..399 && hops++ < 5) {            // http <-> https redirects are not followed by HttpURLConnection itself
                    url = URL(url, c.getHeaderField("Location") ?: throw IOException("redirect without a Location from $url")); continue
                }
                if (code !in 200..299) throw IOException("HTTP $code for $address")
                var n = 0L; val buf = ByteArray(64 * 1024)
                c.inputStream.use { input -> to.outputStream().use { out ->
                    while (true) {
                        if (cancelled()) throw InterruptedException()
                        val r = input.read(buf); if (r < 0) break
                        n += r; if (n > MAX_BYTES) throw IOException("the audio file is larger than ${MAX_BYTES / 1024 / 1024} MB")
                        out.write(buf, 0, r)
                    }
                } }
                return
            } finally { c.disconnect() }
        }
    }

    private class Floats { var a = FloatArray(1 shl 16); var n = 0
        fun room(k: Int) { if (n + k > MAX_SAMPLES) throw IOException("the audio is longer than ten minutes"); if (n + k > a.size) a = a.copyOf(maxOf(a.size * 2, n + k)) }
        fun done(): FloatArray = a.copyOf(n) }

    private fun decode(x: MediaExtractor, cancelled: () -> Boolean): Pcm {
        var track = -1; var format: MediaFormat? = null
        for (i in 0 until x.trackCount) { val f = x.getTrackFormat(i); if (f.getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true) { track = i; format = f; break } }
        val inFormat = format ?: throw IOException("no audio track in the file (not a sound file this phone can read?)")
        x.selectTrack(track)
        val mime = inFormat.getString(MediaFormat.KEY_MIME)!!
        val out = Floats()
        var rate = inFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE); var channels = inFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        var encoding = pcmEncoding(inFormat)

        if (mime == MediaFormat.MIMETYPE_AUDIO_RAW) {          // a wav file: the extractor already hands out PCM
            val buf = ByteBuffer.allocateDirect(maxOf(1 shl 18, if (inFormat.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) inFormat.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE) else 0))
            while (true) {
                if (cancelled()) throw InterruptedException()
                buf.clear(); val n = x.readSampleData(buf, 0); if (n < 0) break
                buf.position(0); buf.limit(n); mix(buf, channels, encoding, out); x.advance()
            }
            return Pcm(out.done(), rate)
        }

        val codec = MediaCodec.createDecoderByType(mime)
        try {
            codec.configure(inFormat, null, null, 0); codec.start()
            val info = MediaCodec.BufferInfo(); var inputDone = false
            while (true) {
                if (cancelled()) throw InterruptedException()
                if (!inputDone) {
                    val i = codec.dequeueInputBuffer(10_000)
                    if (i >= 0) {
                        val n = x.readSampleData(codec.getInputBuffer(i)!!, 0)
                        if (n < 0) { codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM); inputDone = true }
                        else { codec.queueInputBuffer(i, 0, n, x.sampleTime, 0); x.advance() }
                    }
                }
                val o = codec.dequeueOutputBuffer(info, 10_000)
                if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val f = codec.outputFormat
                    rate = f.getInteger(MediaFormat.KEY_SAMPLE_RATE); channels = f.getInteger(MediaFormat.KEY_CHANNEL_COUNT); encoding = pcmEncoding(f)
                } else if (o >= 0) {
                    if (info.size > 0) {
                        val b = codec.getOutputBuffer(o)!!; b.position(info.offset); b.limit(info.offset + info.size)
                        mix(b, channels, encoding, out)
                    }
                    codec.releaseOutputBuffer(o, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
                }
            }
        } finally { try { codec.stop() } catch (e: Exception) { }; codec.release() }
        return Pcm(out.done(), rate)
    }

    private fun pcmEncoding(f: MediaFormat): Int = if (f.containsKey(MediaFormat.KEY_PCM_ENCODING)) f.getInteger(MediaFormat.KEY_PCM_ENCODING) else AudioFormat.ENCODING_PCM_16BIT

    /** Interleaved PCM in `b` (position..limit) to mono floats: the channels are averaged. */
    private fun mix(b: ByteBuffer, channels: Int, encoding: Int, out: Floats) {
        b.order(ByteOrder.LITTLE_ENDIAN)
        val ch = maxOf(1, channels)
        val bytes = when (encoding) {
            AudioFormat.ENCODING_PCM_16BIT -> 2; AudioFormat.ENCODING_PCM_FLOAT -> 4; AudioFormat.ENCODING_PCM_8BIT -> 1
            AudioFormat.ENCODING_PCM_24BIT_PACKED -> 3; AudioFormat.ENCODING_PCM_32BIT -> 4
            else -> throw IOException("unsupported PCM encoding $encoding")
        }
        val frames = b.remaining() / (bytes * ch); out.room(frames)
        var p = b.position()
        for (i in 0 until frames) {
            var s = 0f
            for (c in 0 until ch) {
                s += when (encoding) {
                    AudioFormat.ENCODING_PCM_16BIT -> b.getShort(p) / 32768f
                    AudioFormat.ENCODING_PCM_FLOAT -> b.getFloat(p)
                    AudioFormat.ENCODING_PCM_8BIT -> ((b.get(p).toInt() and 0xff) - 128) / 128f
                    AudioFormat.ENCODING_PCM_24BIT_PACKED -> (((b.get(p).toInt() and 0xff) or ((b.get(p + 1).toInt() and 0xff) shl 8) or (b.get(p + 2).toInt() shl 16))) / 8388608f
                    else -> b.getInt(p) / 2147483648f
                }
                p += bytes
            }
            out.a[out.n++] = s / ch
        }
    }
}
