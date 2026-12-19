// Getting avatar files ahead of time, checking them, and where they come from.
package ai.stork.live

import android.app.ActivityManager
import android.content.Context
import android.content.pm.ConfigurationInfo
import java.io.File
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.coroutines.suspendCoroutine

/**
 * Avatar files: download ahead of time (with an optional SHA-256 to check), read from your APK's assets, or point the free library
 * at another address. Downloads are kept in the app's files folder (`files/stork-live/avatars`), not the cache folder.
 */
public object StorkLiveAssets {
    /** Where a bare face name ("a" … "h") is fetched from: `<libraryBaseUrl><name>.json` and `.bin`. Must end with "/". */
    @Volatile public var libraryBaseUrl: String = AvatarPack.LIBRARY

    /**
     * How long a download without a pinned hash or version is used before it is checked again with the server (a conditional request:
     * nothing is downloaded when it has not changed). The free library's address moves with each release, so updates arrive this way.
     */
    @Volatile public var revalidateAfterMs: Long = 24 * 3600 * 1000L

    /** The prefix that loads an avatar from the app's assets: `view.load("asset:///faces/anna")` reads `faces/anna.json` and `.bin`. */
    public const val ASSET_PREFIX: String = "asset:///"

    /** The address of `avatar`: a bare name is a library face at [libraryBaseUrl]; anything with a slash or colon is used as it is. */
    public fun address(avatar: String): String = if (avatar.contains('/') || avatar.contains(':')) avatar else libraryBaseUrl + avatar

    internal fun store(context: Context): AvatarStore = AvatarStore(File(context.applicationContext.filesDir, "stork-live/avatars"), revalidateAfterMs)

    /**
     * Downloads an avatar into the files folder and checks it, so that a later `load` needs no network. Blocks: call it off the main thread.
     * `sha256` is the expected SHA-256 (hex) of the `.bin` file; on a mismatch the file is deleted and [StorkLiveError.IntegrityMismatch]
     * thrown. `version` (any string you choose) keeps different versions of one address apart and turns revalidation off.
     * `onProgress(bytes, totalBytes)` reports the `.bin` download (totalBytes -1 when the server does not say). Throws [StorkLiveError].
     */
    @JvmStatic @JvmOverloads
    public fun prefetchBlocking(context: Context, avatar: String, sha256: String? = null, version: String? = null, onProgress: ((Long, Long) -> Unit)? = null) {
        val base = address(avatar)
        require(base.startsWith("http://") || base.startsWith("https://")) { "only an http(s) address is downloaded: $base" }
        store(context).ensure(base, sha256, null, version, onProgress)
    }

    /**
     * [prefetchBlocking] as a suspending function: it runs on a thread of its own and resumes when done. Plain Kotlin (no kotlinx.coroutines
     * dependency), so cancelling the caller does not stop a download in progress; it finishes or fails on its own.
     */
    public suspend fun prefetch(context: Context, avatar: String, sha256: String? = null, onProgress: ((Long, Long) -> Unit)? = null, version: String? = null): Unit =
        suspendCoroutine { c ->
            Thread({ try { prefetchBlocking(context, avatar, sha256, version, onProgress); c.resume(Unit) } catch (e: Throwable) { c.resumeWithException(e) } }, "stork-live-prefetch").start()
        }

    /**
     * Reads (downloading if needed) an avatar. Blocks. A bare name or an http(s) address goes through the files folder as [prefetchBlocking];
     * `asset:///path` reads `path.json` / `path.bin` from the APK's assets; anything else is a file path (without extension).
     */
    @JvmStatic @JvmOverloads
    public fun load(context: Context, avatar: String, sha256: String? = null, version: String? = null, onProgress: ((Long, Long) -> Unit)? = null): AvatarPack {
        if (avatar.startsWith(ASSET_PREFIX)) return fromAssets(context, avatar.removePrefix(ASSET_PREFIX))
        val base = address(avatar)
        if (!base.startsWith("http://") && !base.startsWith("https://")) return AvatarPack.fromFiles(base.removePrefix("file://"))
        return store(context).load(base, sha256, null, version, onProgress)
    }

    /** Reads `<path>.json` and `<path>.bin` from the app's assets (put an avatar in your APK to need no network at all). */
    @JvmStatic
    public fun fromAssets(context: Context, path: String): AvatarPack {
        val a = context.assets
        return a.open("$path.json").use { j -> a.open("$path.bin").use { b -> AvatarPack.fromStreams(j, b) } }
    }

    /** Deletes every downloaded avatar. */
    @JvmStatic
    public fun clearCache(context: Context) { store(context).clear() }
}

/** Whether this device can be expected to draw the avatar. */
public object StorkLive {
    /**
     * True when the device has OpenGL ES 3.0 (required) and is not a low-memory device with a small app memory class (the avatar keeps
     * about 15 MB of data on the Java heap and about 130 MB of graphics memory). A heuristic: a true answer is not a promise, so still
     * handle [StorkLiveView.onError]; a false answer means show something else.
     */
    @JvmStatic
    public fun canRender(context: Context): Boolean {
        val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return false
        val info: ConfigurationInfo = am.deviceConfigurationInfo ?: return false
        if (info.reqGlEsVersion < 0x30000) return false
        if (am.isLowRamDevice && am.memoryClass < 192) return false
        return am.memoryClass >= 96
    }
}
