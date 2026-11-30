package com.sinchpush

import android.app.Activity
import android.view.View
import android.view.WindowManager
import java.lang.ref.WeakReference

/**
 * FLAG_SECURE for the OTP screen (CONTRACT D31). The RN `Modal` is its own dialog window and does
 * not inherit the activity's flag, so both windows are secured. The activity flag is restored
 * afterwards, but never cleared when the host app had set it itself. UI thread only.
 */
internal class OtpScreenSecurity {
  private var activityRef: WeakReference<Activity>? = null
  private var hostHadSecure = false

  fun secure(activity: Activity, dialogRoot: View?) {
    val held = activityRef?.get()
    if (held !== activity) {
      if (held != null) restore()
      hostHadSecure = hasSecure(activity.window.attributes.flags)
      activityRef = WeakReference(activity)
    }
    activity.window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
    val lp = dialogRoot?.layoutParams as? WindowManager.LayoutParams ?: return
    if (hasSecure(lp.flags)) return
    lp.flags = lp.flags or WindowManager.LayoutParams.FLAG_SECURE
    activity.windowManager.updateViewLayout(dialogRoot, lp)
  }

  fun restore() {
    val activity = activityRef?.get()
    activityRef = null
    if (activity != null && shouldClearOnRestore(hostHadSecure)) {
      activity.window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
    }
    hostHadSecure = false
  }

  companion object {
    private fun hasSecure(flags: Int) = flags and WindowManager.LayoutParams.FLAG_SECURE != 0

    /** The activity flag is cleared only when this screen set it, never when the host already had it. */
    fun shouldClearOnRestore(hostHadSecure: Boolean): Boolean = !hostHadSecure
  }
}
