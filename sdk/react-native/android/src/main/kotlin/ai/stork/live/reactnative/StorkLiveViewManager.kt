// The view manager behind requireNativeComponent('StorkLiveNativeView'). The contract is in src/native.js.
// A classic SimpleViewManager: it runs in the old architecture and, through the legacy-view interop layer, in the new one.
package ai.stork.live.reactnative

import com.facebook.react.bridge.ReadableArray
import com.facebook.react.uimanager.SimpleViewManager
import com.facebook.react.uimanager.ThemedReactContext
import com.facebook.react.uimanager.annotations.ReactProp

class StorkLiveViewManager : SimpleViewManager<StorkLiveHostView>() {
    override fun getName(): String = NAME

    override fun createViewInstance(reactContext: ThemedReactContext): StorkLiveHostView = StorkLiveHostView(reactContext)

    @ReactProp(name = "avatar")
    fun setAvatar(view: StorkLiveHostView, avatar: String?) { view.setAvatar(avatar) }

    @ReactProp(name = "siteKey")
    fun setSiteKey(view: StorkLiveHostView, siteKey: String?) { view.setSiteKey(siteKey) }

    /** Every prop of this update is set: load now, so the key is in place whatever order the props came in. */
    override fun onAfterUpdateTransaction(view: StorkLiveHostView) { super.onAfterUpdateTransaction(view); view.applyProps() }

    override fun getExportedCustomDirectEventTypeConstants(): MutableMap<String, Any> = mutableMapOf(
        StorkLiveEvent.READY to mapOf("registrationName" to "onStorkReady"),
        StorkLiveEvent.SPEAKING to mapOf("registrationName" to "onStorkSpeaking"),
        StorkLiveEvent.ERROR to mapOf("registrationName" to "onStorkError"),
    )

    // commands are sent by name: UIManager.dispatchViewManagerCommand(tag, 'speakUrl', [url])
    override fun receiveCommand(view: StorkLiveHostView, commandId: String, args: ReadableArray?) {
        try {
            val n = args?.size() ?: 0
            when (commandId) {
                "speakUrl" -> view.speakUrl((if (n > 0) args?.getString(0) else null) ?: throw IllegalArgumentException("speakUrl needs an address"))
                "pushAudio" -> view.pushAudio(
                    (if (n > 0) args?.getString(0) else null) ?: throw IllegalArgumentException("pushAudio needs base64 PCM"),
                    if (args != null && n > 1 && !args.isNull(1)) args.getInt(1) else 24000,
                )
                "stop" -> view.stopSpeaking()
                else -> view.fail("unknown command: $commandId")
            }
        } catch (e: Throwable) { view.fail(e) }
    }

    override fun onDropViewInstance(view: StorkLiveHostView) {
        view.drop()
        super.onDropViewInstance(view)
    }

    companion object { const val NAME = "StorkLiveNativeView" }
}
