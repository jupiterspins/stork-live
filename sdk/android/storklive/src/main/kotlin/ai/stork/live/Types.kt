// Public enums and small value types added in 0.3.0: who plays the sound, what the conversation is doing, typed errors and the
// performance report.
package ai.stork.live

/** Who plays the avatar's voice. */
public enum class AudioMode {
    /**
     * The view plays the sound itself (an AudioTrack it owns), held back by [StorkLiveView.delay] so the lips are ready when it is heard.
     * `speak` / `appendAudio`. The default, and the only mode before 0.3.0.
     */
    MANAGED,

    /**
     * "Lips only": your app plays the sound (a WebRTC call, your own player) and tells the view what was played with
     * [StorkLiveView.pushPlayedAudio]. The view never creates an AudioTrack and never requests audio focus. The lips trail the pushed
     * sound by [StorkLiveView.lipLatencyMs]; see the README for keeping them in step.
     */
    HOST,
}

/** What the conversation is doing; changes how the avatar behaves while she is not speaking. */
public enum class ConversationState {
    /** As before 0.3.0: the idle movement chosen by [StorkLiveView.idle]. */
    IDLE,
    /** The person is talking: she looks at the camera, holds the head steadier, and now and then nods or lifts her eyes (randomised, at most one every 2.5 s). */
    LISTENING,
    /** The agent is working on an answer: a brief look aside, then back. */
    THINKING,
    /** She is speaking: the speaking head movement even across short pauses in the sound. */
    SPEAKING,
}

/** Errors the view and [StorkLiveAssets] report. Loading also passes on [AvatarPackException] for a file that is not an avatar. */
public sealed class StorkLiveError(message: String, cause: Throwable? = null) : Exception(message, cause) {
    /** The server could not be reached, or answered with an error (`httpCode`, when there was an answer). */
    public class Network(public val url: String, public val httpCode: Int?, cause: Throwable? = null) :
        StorkLiveError(if (httpCode != null) "$url answered $httpCode" else "$url could not be fetched: ${cause?.message}", cause)

    /** The download ended before the length the server announced (Content-Length), or was empty. Nothing was cached. */
    public class Truncated(public val url: String, public val expectedBytes: Long, public val receivedBytes: Long) :
        StorkLiveError("$url: received $receivedBytes of $expectedBytes bytes")

    /** The file's SHA-256 is not the one expected. The file was deleted. */
    public class IntegrityMismatch(public val url: String, public val expectedSha256: String, public val actualSha256: String) :
        StorkLiveError("$url: SHA-256 is $actualSha256, expected $expectedSha256")

    /** This device cannot draw the avatar (no OpenGL ES 3.0). See [StorkLive.canRender]. */
    public class Unsupported(message: String) : StorkLiveError(message)

    /** Drawing failed (a graphics error on this device). */
    public class Render(cause: Throwable) : StorkLiveError("drawing failed: ${cause.message}", cause)
}

/**
 * What the view is doing to keep the phone cool. [StorkLiveView.onPerformanceChanged] is called with a new one whenever it changes.
 * `thermalStatus` is PowerManager's THERMAL_STATUS_* (0 when unknown or before Android 10).
 */
public data class StorkLivePerformance(
    /** Most pictures a second the view draws now: maxFramesPerSecond (60), or degradedFramesPerSecond (20) when throttled; motion moves on 25 times a second. */
    public val fps: Double,
    /** The largest side, in pixels, of the view's drawing surface; 0 = the view's own size. */
    public val maxSurfacePixels: Int,
    public val thermalStatus: Int,
    public val powerSave: Boolean,
    /** The phone is critically hot: consider replacing the avatar with a still picture until this turns false. */
    public val suggestFallback: Boolean,
)
