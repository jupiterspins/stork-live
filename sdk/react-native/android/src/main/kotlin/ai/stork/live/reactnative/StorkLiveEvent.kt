package ai.stork.live.reactnative

import com.facebook.react.bridge.WritableMap
import com.facebook.react.uimanager.events.Event

/** One of the three direct events of the view. `data` is the event's payload as JavaScript receives it in `nativeEvent`. */
internal class StorkLiveEvent(surfaceId: Int, viewTag: Int, private val name: String, private val data: WritableMap) : Event<StorkLiveEvent>(surfaceId, viewTag) {
    override fun getEventName(): String = name
    override fun getEventData(): WritableMap = data
    override fun canCoalesce(): Boolean = false          // every speaking=true / speaking=false must arrive

    companion object {
        const val READY = "topStorkReady"
        const val SPEAKING = "topStorkSpeaking"
        const val ERROR = "topStorkError"
    }
}
