// Ties a StorkLiveView to an androidx Lifecycle (an Activity, a Fragment's view, a NavBackStackEntry). In its own file, so that
// StorkLiveView itself never refers to androidx.lifecycle: the library is compiled against lifecycle-common but does not bring it in
// (compileOnly); every app that has a LifecycleOwner to pass already has it.
@file:JvmName("StorkLiveLifecycle")
package ai.stork.live

import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner

/**
 * Follows `owner`'s lifecycle: drawing (and speech) pause on ON_STOP and resume on ON_START, and on ON_DESTROY the view releases its
 * graphics memory and threads ([StorkLiveView.destroy]). Replaces calling onResume / onPause / destroy by hand. Returns a function
 * that unbinds. Call it on the main thread.
 */
public fun StorkLiveView.bindLifecycle(owner: LifecycleOwner): () -> Unit {
    val view = this
    val observer = LifecycleEventObserver { _, event ->
        when (event) {
            Lifecycle.Event.ON_START -> view.onResume()
            Lifecycle.Event.ON_STOP -> view.onPause()
            Lifecycle.Event.ON_DESTROY -> view.destroy()
            else -> {}
        }
    }
    owner.lifecycle.addObserver(observer)
    return { owner.lifecycle.removeObserver(observer) }
}
