// The avatar as a composable. A thin wrapper: the StorkLiveView inside does the work; this keeps a state object in step with it,
// follows the screen's lifecycle and frees the view when the composable leaves.
//
//   val avatar = rememberStorkLiveState()
//   StorkLiveAvatar("a", Modifier.size(240.dp), state = avatar, siteKey = "pk_stork_…")
//   if (avatar.isReady) avatar.view?.speak(pcm, 24000)
package ai.stork.live.compose

import ai.stork.live.AudioMode
import ai.stork.live.ConversationState
import ai.stork.live.StorkLiveIdle
import ai.stork.live.StorkLivePerformance
import ai.stork.live.StorkLiveView
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner

/** What the avatar is doing, as Compose state. Read it anywhere; it changes on the main thread. */
@Stable
public class StorkLiveState {
    /** An avatar is downloading or being read. */
    public var isLoading: Boolean by mutableStateOf(false); internal set
    /** Download progress of the avatar's data, 0 to 1; null when unknown or not downloading. */
    public var progress: Float? by mutableStateOf(null); internal set
    /** She is on screen. */
    public var isReady: Boolean by mutableStateOf(false); internal set
    /** The last failure (loading or drawing); cleared by the next load. */
    public var error: Throwable? by mutableStateOf(null); internal set
    /** Speech is playing (managed) or loud sound pushed in AudioMode.HOST is on her lips. */
    public var isSpeaking: Boolean by mutableStateOf(false); internal set
    /** What the view does to keep the phone cool; `suggestFallback` = show a still picture instead. */
    public var performance: StorkLivePerformance? by mutableStateOf(null); internal set
    /** The view itself, for speak / appendAudio / pushPlayedAudio / flush / setMouth. Null before the composable is first laid out and after it has left. */
    public var view: StorkLiveView? by mutableStateOf(null); internal set
    internal var requested: String? = null
}

@Composable
public fun rememberStorkLiveState(): StorkLiveState = remember { StorkLiveState() }

/**
 * The Stork Live avatar. `avatar` as in [StorkLiveView.load] (a library letter, an address, `asset:///path`); changing it loads the new one.
 * `sha256`: the expected SHA-256 of the avatar's .bin. `configure` runs once on the new view (set anything not offered here).
 * Drawing pauses while the screen is stopped; the view is destroyed when the composable leaves the composition.
 */
@Composable
public fun StorkLiveAvatar(
    avatar: String,
    modifier: Modifier = Modifier,
    state: StorkLiveState = rememberStorkLiveState(),
    siteKey: String? = null,
    sha256: String? = null,
    audioMode: AudioMode = AudioMode.MANAGED,
    conversationState: ConversationState = ConversationState.IDLE,
    idle: StorkLiveIdle = StorkLiveIdle.NATURAL,
    contentDescription: String = "AI avatar",
    configure: (StorkLiveView) -> Unit = {},
) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    AndroidView(
        factory = { ctx ->
            StorkLiveView(ctx).apply {
                releaseWhenActivityFinishes = false                          // onRelease below frees it
                onReady = { state.isReady = true; state.isLoading = false; state.progress = null }
                onError = { e -> state.error = e; state.isLoading = false; state.progress = null }
                onLoadProgress = { got, total -> state.progress = if (total > 0) got.toFloat() / total else null }
                onSpeakingChanged = { state.isSpeaking = it }
                onSpeechEnded = { state.isSpeaking = isSpeaking }
                onPerformanceChanged = { state.performance = it }
                configure(this)
                state.view = this
            }
        },
        modifier = modifier,
        onRelease = { v -> state.view = null; state.isReady = false; state.requested = null; v.destroy() },
        update = { v ->
            v.siteKey = siteKey
            if (v.audioMode != audioMode) v.audioMode = audioMode
            if (v.conversationState != conversationState) v.setConversationState(conversationState)
            v.idle = idle
            v.contentDescription = contentDescription
            val key = "$avatar\n${sha256.orEmpty()}"
            if (state.requested != key) {
                state.requested = key; state.error = null; state.isLoading = true; state.progress = null
                v.load(avatar, sha256)
            }
        },
    )
    // pause drawing while the screen is stopped
    val view = state.view
    DisposableEffect(lifecycle, view) {
        if (view == null) return@DisposableEffect onDispose { }
        val observer = LifecycleEventObserver { _, e ->
            when (e) {
                Lifecycle.Event.ON_START -> view.onResume()
                Lifecycle.Event.ON_STOP -> view.onPause()
                else -> {}
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
}
