package com.sinchpush

/**
 * A request that needs an Activity. With none attached it is remembered and issued once on the next host resume.
 *
 * Thread-safe. The activity is read under the lock, and React attaches it before calling `onHostResume`, so a
 * resume racing [request] either makes the activity visible to it or finds the request pending.
 */
internal class DeferredActivityRequest<A : Any>(
  private val currentActivity: () -> A?,
  private val issue: (A) -> Unit,
) {
  private var pending = false

  @Synchronized
  fun request() {
    pending = true
    onHostResume()
  }

  @Synchronized
  fun onHostResume() {
    if (!pending) return
    val activity = currentActivity() ?: return
    pending = false
    issue(activity)
  }
}
