package com.sinchpush

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.os.Build
import android.util.Log
import androidx.core.app.ActivityCompat
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.BaseActivityEventListener
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReadableArray
import com.facebook.react.bridge.ReadableMap
import com.facebook.react.bridge.WritableArray
import com.facebook.react.bridge.UiThreadUtil
import com.facebook.react.bridge.WritableMap
import com.facebook.react.uimanager.UIManagerHelper
import com.facebook.react.bridge.LifecycleEventListener
import com.sinchpush.e2ee.E2eeKeyOffer
import com.sinchpush.e2ee.E2eeRuntime
import com.sinchpush.socket.AndroidDeviceEnvironment
import com.sinchpush.socket.AndroidSocketLogger
import com.sinchpush.socket.DeviceInfoChanges
import com.sinchpush.socket.ForegroundServiceRefusedException
import com.sinchpush.socket.InstallationIdStore
import com.sinchpush.socket.InstallationIdUnavailableException
import com.sinchpush.socket.PushSocketConfig
import com.sinchpush.socket.NativeReports
import com.sinchpush.socket.RelayDisabledException
import com.sinchpush.socket.RelaySwitchController
import com.sinchpush.socket.ReportFlusher
import com.sinchpush.socket.ReportKey
import com.sinchpush.socket.ReportWire
import com.sinchpush.socket.SharedReportOutbox
import com.sinchpush.socket.SharedReportSession
import com.sinchpush.socket.SinchPushSocketController
import com.sinchpush.socket.SinchPushSocketNotifications
import com.sinchpush.socket.SinchPushSocketStore
import com.sinchpush.socket.DeviceInfoPurpose
import com.sinchpush.socket.SystemDeviceInfoProvider
import com.sinchpush.socket.toJsMap
import com.sinchpush.socket.toWritableArray

class SinchPushModuleImpl(private val reactContext: ReactApplicationContext) {
  private val otpMedia = OtpMediaLoader()
  private val notificationPermission =
    DeferredActivityRequest({ reactContext.currentActivity }, SinchPushNotifications::requestPermission)

  init {
    SinchPushEmitter.attachReactContext(reactContext)
    if (!legacyOtpCleaned) {
      legacyOtpCleaned = true
      LegacyOtpCleanup.run(reactContext.applicationContext)
    }
    // A tap on an OTP notification while the app runs hints JS (a cold start is covered by JS listing at start).
    reactContext.addActivityEventListener(object : BaseActivityEventListener() {
      override fun onNewIntent(intent: Intent) {
        OtpHint.messageIdFromIntent(intent)?.let(SinchPushEmitter::onOtpHint)
      }
    })
    DeviceInfoChanges.attach(reactContext.applicationContext)
    // E2EE (R4): a fetch that failed transiently is retried when the app comes to the foreground; the late
    // result is an update of a message the fallback already showed (n6). Never on the main thread.
    reactContext.addLifecycleEventListener(object : LifecycleEventListener {
      override fun onHostResume() {
        notificationPermission.onHostResume()
        retryE2eeFetches()
      }
      override fun onHostPause() {}
      override fun onHostDestroy() {}
    })
    if (BuildConfig.FCM_AVAILABLE) {
      // Notification channel must exist before posting (API 26+).
      SinchPushNotifications.ensureChannel(reactContext.applicationContext)
      // Trigger auto-detection of Firebase Cloud Messaging on module construction
      // (process start / JS context attach). The call is a no-op when firebase-messaging
      // is not on the runtime classpath, or when the library was built with
      // SinchPush_firebaseMessaging=none (no FCM source set).
      FcmBridge.fetchAndListen()
      // Ask for POST_NOTIFICATIONS permission on API 33+. No-op below.
      // With no activity yet, it is asked on the first resume.
      notificationPermission.request()
    }
  }

  fun getDeviceToken(promise: Promise) {
    val cached = SinchPushEmitter.latestToken
    if (cached != null) {
      promise.resolve(tokenMap(cached, SinchPushEmitter.latestTokenType))
    } else {
      promise.resolve(Arguments.createMap())
    }
  }

  fun registerForToken(promise: Promise) {
    if (BuildConfig.FCM_AVAILABLE) {
      FcmBridge.fetchAndListen()
      // Re-request permission in case the user previously denied and the
      // activity has changed.
      notificationPermission.request()
    }
    promise.resolve(null)
  }

  /**
   * The per-install id: a plain accessor over `InstallationIdStore`.
   *
   * Map unavailable storage to E_INSTALLATION_ID_UNAVAILABLE.
   */
  fun getInstallationId(promise: Promise) {
    try {
      promise.resolve(InstallationIdStore.get(reactContext.applicationContext).installationId())
    } catch (e: InstallationIdUnavailableException) {
      promise.reject("E_INSTALLATION_ID_UNAVAILABLE", e.message ?: "the installation id is unavailable", e)
    } catch (t: Throwable) {
      promise.reject("E_INSTALLATION_ID", t.message ?: t.javaClass.simpleName, t)
    }
  }

  /**
   * The facts `Subscribe` and `Hello` both carry, from the collectors `Hello` uses.
   *
   * Map unavailable storage to E_INSTALLATION_ID_UNAVAILABLE.
   */
  fun getDeviceInfo(promise: Promise) {
    try {
      val context = reactContext.applicationContext
      val info = SystemDeviceInfoProvider(
        AndroidDeviceEnvironment(context),
        AndroidSocketLogger,
        RelaySwitchController.switch(context),
      )
        .current(SinchPushSocketController.currentConfig(context), DeviceInfoPurpose.SUBSCRIBE)
      val map = Arguments.createMap()
      for ((key, value) in info.toJsMap()) map.putString(key, value)
      promise.resolve(map)
    } catch (e: InstallationIdUnavailableException) {
      promise.reject("E_INSTALLATION_ID_UNAVAILABLE", e.message ?: "the installation id is unavailable", e)
    } catch (t: Throwable) {
      promise.reject("E_DEVICE_INFO", t.message ?: t.javaClass.simpleName, t)
    }
  }

  /**
   * Turns the relay channel off or on for this install.
   *
   * Off stops the socket and disables the service component; on re-enables it
   * and starts nothing - the host calls `startPushSocket`.
   *
   * Rejects `E_SET_RELAY_ENABLED` when the choice did not reach storage: the
   * switch is applied for this process, but a restart will not see it.
   */
  fun setRelayEnabled(enabled: Boolean?, promise: Promise) {
    if (enabled == null) {
      promise.reject("E_SET_RELAY_ENABLED", "setRelayEnabled requires a boolean")
      return
    }
    try {
      settleRelaySwitch(RelaySwitchController.setEnabled(reactContext.applicationContext, enabled), promise)
    } catch (t: Throwable) {
      promise.reject("E_SET_RELAY_ENABLED", t.message ?: t.javaClass.simpleName, t)
    }
  }

  /** Whether the relay may run at all right now: the value JS last set, or the default. */
  fun isRelayEnabled(promise: Promise) {
    try {
      promise.resolve(RelaySwitchController.isEnabled(reactContext.applicationContext))
    } catch (t: Throwable) {
      promise.reject("E_RELAY_ENABLED", t.message ?: t.javaClass.simpleName, t)
    }
  }

  fun addListener(eventName: String?) {
  }

  fun removeListeners(count: Double) {
  }

  // --- Persistent push socket channel ---------------------------------------

  fun startPushSocket(config: ReadableMap?, promise: Promise) {
    try {
      val parsed = PushSocketConfig.fromReadableMap(config)
      val activity = reactContext.currentActivity
      if (activity != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        requestPostNotificationsPermission(activity)
      }
      SinchPushSocketController.start(reactContext.applicationContext, parsed)
      promise.resolve(null)
    } catch (e: RelayDisabledException) {
      // The relay is off: nothing was started and no socket state was written.
      promise.reject("E_RELAY_DISABLED", e.message, e)
    } catch (e: ForegroundServiceRefusedException) {
      // The platform would not start the foreground service that owns the socket.
      promise.reject("E_FGS_START_REFUSED", e.message, e)
    } catch (t: Throwable) {
      promise.reject("E_START_PUSH_SOCKET", t.message ?: t.javaClass.simpleName, t)
    }
  }

  fun stopPushSocket(promise: Promise) {
    try {
      SinchPushSocketController.stop(reactContext.applicationContext)
      promise.resolve(null)
    } catch (t: Throwable) {
      promise.reject("E_STOP_PUSH_SOCKET", t.message ?: t.javaClass.simpleName, t)
    }
  }

  fun getPushSocketState(promise: Promise) {
    promise.resolve(SinchPushSocketController.state().toWritableMap())
  }

  fun getPendingPushMessages(promise: Promise) {
    val epoch = com.sinchpush.e2ee.IdentityEpoch.current()
    val messages = SinchPushSocketController.messages()
    if (!com.sinchpush.e2ee.IdentityEpoch.commit(epoch) { promise.resolve(toWritableArray(messages)) }) {
      promise.resolve(Arguments.createArray())
    }
  }

  fun clearPendingPushMessages(promise: Promise) {
    SinchPushSocketController.clearMessages()
    promise.resolve(null)
  }

  fun displayNotification(title: String?, body: String?, data: ReadableMap?, promise: Promise) {
    try {
      val metadata = mutableMapOf<String, String>()
      data?.let { source ->
        val iterator = source.keySetIterator()
        while (iterator.hasNextKey()) {
          val key = iterator.nextKey()
          val value = source.getString(key)
          if (value != null) metadata[key] = value
        }
      }
      SinchPushSocketNotifications.ensureChannel(reactContext.applicationContext)
      SinchPushSocketNotifications.showLocal(
        reactContext.applicationContext,
        title,
        body,
        metadata,
      )
      promise.resolve(null)
    } catch (t: Throwable) {
      promise.reject("E_DISPLAY_NOTIFICATION", t.message ?: t.javaClass.simpleName, t)
    }
  }

  /**
   * Forwards to the socket owner. A report with no owner rejects
   * (`E_NOT_RUNNING`) rather than resolving, so the host never believes a
   * DISPLAYED/DISMISSED was recorded when nothing could carry it. With an owner
   * but no live connection the client queues it in the persisted outbox.
   */
  fun reportPushMessageStatus(messageId: String?, status: String?, promise: Promise) {
    if (messageId.isNullOrEmpty()) {
      promise.reject("E_INVALID_MESSAGE_ID", "messageId is required")
      return
    }
    try {
      when (SinchPushSocketController.reportFromHost(messageId, status)) {
        SinchPushSocketController.HostReport.ACCEPTED -> promise.resolve(null)
        SinchPushSocketController.HostReport.INVALID_STATUS -> promise.reject(
          "E_INVALID_STATUS",
          "status must be 'displayed' or 'dismissed', got '$status'",
        )
        SinchPushSocketController.HostReport.NOT_RUNNING -> promise.reject(
          "E_NOT_RUNNING",
          "the push socket is not running; call startPushSocket first",
        )
      }
    } catch (t: Throwable) {
      promise.reject("E_REPORT_STATUS", t.message ?: t.javaClass.simpleName, t)
    }
  }

  /** Feeds the `whenUnhandled` display rule. */
  fun setSocketHandlerRegistered(registered: Boolean?, promise: Promise) {
    SinchPushSocketController.setHandlerRegistered(registered == true)
    promise.resolve(null)
  }

  fun loadOtpMedia(url: String, requestId: String, promise: Promise) =
    otpMedia.load(url, requestId) { promise.resolve(it) }

  fun cancelOtpMedia(requestId: String) = otpMedia.cancel(requestId)

  fun getOtpTemplateCache(promise: Promise) {
    try {
      promise.resolve(OtpTemplateStore.of(reactContext).read())
    } catch (t: Throwable) {
      promise.reject("E_OTP_TEMPLATE_CACHE", t.message ?: t.javaClass.simpleName, t)
    }
  }

  fun setOtpTemplateCache(json: String?, promise: Promise) {
    try {
      OtpTemplateStore.of(reactContext).write(json)
      promise.resolve(null)
    } catch (t: Throwable) {
      promise.reject("E_OTP_TEMPLATE_CACHE", t.message ?: t.javaClass.simpleName, t)
    }
  }

  /** Cancels the notification posted for an OTP message id; an unknown id resolves. */
  fun dismissOtpNotification(requestId: String?, promise: Promise) {
    try {
      if (!requestId.isNullOrEmpty()) {
        SinchPushNotifications.cancelMessage(reactContext.applicationContext, requestId)
      }
      promise.resolve(null)
    } catch (t: Throwable) {
      promise.reject("E_OTP_DISMISS", t.message ?: t.javaClass.simpleName, t)
    }
  }

  /**
   * S7: the OTP id on the cold-start launch intent, once. The extras are removed so an activity
   * recreate does not replay it; later taps arrive through onNewIntent.
   */
  fun consumeLaunchOtpHint(promise: Promise) {
    try {
      val intent = reactContext.currentActivity?.intent
      promise.resolve(
        launchOtpHint.consume(
          read = { OtpHint.messageIdFromIntent(intent) },
          clear = {
            intent?.removeExtra(OtpHint.EXTRA_REQUEST_ID)
            intent?.removeExtra(OtpHint.KIND_KEY)
            intent?.removeExtra(OtpHint.MESSAGE_ID_KEY)
          },
        ),
      )
    } catch (t: Throwable) {
      promise.reject("E_OTP_LAUNCH_HINT", t.message ?: t.javaClass.simpleName, t)
    }
  }

  private val launchOtpHint = LaunchOtpHint()

  private val otpScreenSecurity = OtpScreenSecurity()

  /** FLAG_SECURE on the activity and the Modal's dialog window while the OTP screen shows (D31). */
  fun setOtpScreenSecure(secure: Boolean, viewTag: Double, promise: Promise) {
    UiThreadUtil.runOnUiThread {
      try {
        if (!secure) {
          otpScreenSecurity.restore()
        } else {
          val activity = reactContext.currentActivity
          if (activity == null) {
            Log.w(TAG, "setOtpScreenSecure: no current activity")
          } else {
            val tag = viewTag.toInt()
            val view = try {
              if (tag > 0) UIManagerHelper.getUIManagerForReactTag(reactContext, tag)?.resolveView(tag) else null
            } catch (t: Throwable) {
              Log.w(TAG, "setOtpScreenSecure: view $tag not resolved: ${t.javaClass.simpleName}")
              null
            }
            otpScreenSecurity.secure(activity, view?.rootView)
          }
        }
      } catch (t: Throwable) {
        Log.w(TAG, "setOtpScreenSecure failed: ${t.javaClass.simpleName}")
      }
      promise.resolve(false)
    }
  }

  /**
   * The provider-push reports waiting to be flushed, oldest first.
   *
   * Entries the native uploader is sending right now are left out, and the ones
   * returned are leased to JS for [JS_REPORT_LEASE_MS], so the two flushers do
   * not report the same delivery twice. A flush that gives up simply lets the
   * lease lapse.
   */
  fun getReportOutbox(promise: Promise) {
    val entries: WritableArray = Arguments.createArray()
    val claimed = SharedReportOutbox.get(reactContext.applicationContext)
      .claim(ReportFlusher.JS, JS_REPORT_LEASE_MS)
    for (entry in claimed) {
      val map: WritableMap = Arguments.createMap()
      map.putString("messageId", entry.messageId)
      map.putString("subscriberId", entry.subscriberId)
      map.putDouble("enqueuedAt", entry.enqueuedAtMs.toDouble())
      map.putInt("eventType", entry.eventType)
      entries.pushMap(map)
    }
    promise.resolve(entries)
  }

  /** Drops the named reports; the rest keep their place. */
  fun removeReportOutboxEntries(entries: ReadableArray?, promise: Promise) {
    val keys = mutableListOf<ReportKey>()
    if (entries != null) {
      for (index in 0 until entries.size()) {
        val entry: ReadableMap? = entries.getMap(index)
        if (entry == null) continue
        val messageId = entry.getString("messageId") ?: continue
        val subscriberId = entry.getString("subscriberId") ?: continue
        // An entry without an event type is a DELIVERED one (queued before E2EE).
        val eventType = if (entry.hasKey("eventType") && !entry.isNull("eventType")) {
          entry.getInt("eventType")
        } else {
          ReportWire.DELIVERED_EVENT_TYPE
        }
        keys.add(Triple(messageId, subscriberId, eventType))
      }
    }
    SharedReportOutbox.get(reactContext.applicationContext).remove(keys)
    promise.resolve(null)
  }

  /** Drops every queued report. */
  fun clearReportOutbox(promise: Promise) {
    SharedReportOutbox.get(reactContext.applicationContext).clear()
    promise.resolve(null)
  }

  // --- E2EE (docs/e2ee-native-contract.md section 5). None of these returns a private key. ---

  /** The Android capability is the build and the API level (`E2eeRuntime.capable`); there is no host flag. */
  fun configureE2ee(extensionConfigured: Boolean, promise: Promise) {
    promise.resolve(null)
  }

  /** iOS only (`ios.e2eeWithoutExtension`): Android has no notification service extension, so there is nothing to opt in to. */
  fun configureE2eeWithoutExtension(enabled: Boolean, promise: Promise) {
    promise.resolve(null)
  }

  fun bindE2eeIdentity(appId: String, userId: String, promise: Promise) {
    e2ee(promise, "E_E2EE_BIND") { it.keyStore.bindIdentity(appId, userId) }
  }

  fun getE2eeKey(appId: String, promise: Promise) {
    try {
      val support = E2eeRuntime.get(reactContext.applicationContext)
      val offer = support.keyStore.getKey(appId)
      if (offer is E2eeKeyOffer.None) support.endResubscribeIfIncapable()
      when (offer) {
        is E2eeKeyOffer.Key -> promise.resolve(
          Arguments.createMap().apply {
            putString("publicKey", android.util.Base64.encodeToString(offer.publicKey, android.util.Base64.NO_WRAP))
            putString("keyId", offer.keyId)
            putDouble("createdAtSeconds", offer.createdAtSeconds.toDouble())
          },
        )
        is E2eeKeyOffer.Withdraw -> promise.resolve(Arguments.createMap().apply { putBoolean("withdraw", true) })
        is E2eeKeyOffer.None -> promise.resolve(null)
      }
    } catch (t: Throwable) {
      // No key rather than a failed Subscribe: JS logs and subscribes without one.
      promise.reject("E_E2EE_KEY", t.javaClass.simpleName, t)
    }
  }

  fun confirmE2eeKey(keyId: String, promise: Promise) {
    // The Subscribe that carried the key succeeded: it also ends a pending re-send (K10).
    e2ee(promise, "E_E2EE_CONFIRM") {
      it.keyStore.confirmKey(keyId)
      it.endResubscribe()
    }
  }

  fun confirmE2eeWithdraw(promise: Promise) {
    e2ee(promise, "E_E2EE_WITHDRAW") {
      it.keyStore.confirmWithdraw()
      it.endResubscribe()
    }
  }

  fun clearE2eeKeys(promise: Promise) {
    e2ee(promise, "E_E2EE_CLEAR") { it.keyStore.clear() }
  }

  fun consumeE2eeResubscribe(promise: Promise) {
    try {
      // A read: the flag ends with the Subscribe that succeeded (`confirmE2eeKey` / `confirmE2eeWithdraw`).
      promise.resolve(E2eeRuntime.get(reactContext.applicationContext).isResubscribePending())
    } catch (t: Throwable) {
      promise.resolve(false)
    }
  }

  private fun e2ee(promise: Promise, code: String, block: (com.sinchpush.e2ee.E2eeSupport) -> Unit) {
    try {
      block(E2eeRuntime.get(reactContext.applicationContext))
      promise.resolve(null)
    } catch (t: Throwable) {
      promise.reject(code, t.javaClass.simpleName, t)
    }
  }

  /**
   * The app came to the foreground: the runtime retries the hints whose fetch failed (K10), on its own executor, never
   * on the main thread. The late result goes through the runtime's sinks: an update of a message the fallback already
   * showed (n6).
   */
  private fun retryE2eeFetches() {
    // `onHostResume` runs on the main thread, and the first `E2eeRuntime.get` builds the Keystore ciphers and reads
    // files; the retry set is read under the Keystore too. All of it goes to a background thread (A5).
    resumeExecutor.execute {
      try {
        E2eeRuntime.get(reactContext.applicationContext).onForeground()
      } catch (t: Throwable) {
        Log.w("SinchPushE2ee", "fetch retry failed: ${t.javaClass.simpleName}")
      }
    }
  }

  /** iOS only (answers a `SinchPushBackgroundWake`); Android never emits the event. */
  fun completeBackgroundWake(wakeId: String, sent: Boolean, promise: Promise) {
    promise.resolve(null)
  }

  /** iOS only (Notification Service Extension App Group); a no-op on Android. */
  fun configureSharedReports(appGroup: String?, promise: Promise) {
    promise.resolve(null)
  }

  /**
   * Mirrors `{ accessToken, reportBaseURL, userId, appId }` to app-private storage
   * so the FCM service can report a delivery with no JS runtime, or clears it
   * (`null`). A record without a token or a base URL clears too, like iOS.
   * Best-effort: a write that did not reach disk is logged, not rejected - the
   * worst outcome is a stale token, which the server answers `Unauthenticated`
   * and the outbox keeps for JS.
   */
  fun setSharedReportSession(record: ReadableMap?, promise: Promise) {
    try {
      val store = NativeReports.sessionStore(reactContext.applicationContext)
      val session = sharedReportSessionOf(record)
      val persisted = if (session == null) store.clear() else store.save(session)
      if (!persisted) Log.w(TAG, "the shared report session did not reach storage")
      promise.resolve(null)
    } catch (t: Throwable) {
      promise.reject("E_SET_REPORT_SESSION", t.message ?: t.javaClass.simpleName, t)
    }
  }

  private fun sharedReportSessionOf(record: ReadableMap?): SharedReportSession? {
    if (record == null) return null
    fun string(key: String): String =
      if (record.hasKey(key) && !record.isNull(key)) record.getString(key).orEmpty() else ""
    val token = string("accessToken")
    val base = string("reportBaseURL")
    if (token.isEmpty() || base.isEmpty()) return null
    return SharedReportSession(token, base, string("userId"), string("appId"))
  }

  private fun requestPostNotificationsPermission(activity: Activity) {
    if (ActivityCompat.checkSelfPermission(
        activity,
        Manifest.permission.POST_NOTIFICATIONS,
      ) == android.content.pm.PackageManager.PERMISSION_GRANTED
    ) {
      return
    }
    ActivityCompat.requestPermissions(
      activity,
      arrayOf(Manifest.permission.POST_NOTIFICATIONS),
      REQUEST_CODE_POST_NOTIFICATIONS,
    )
  }

  private fun tokenMap(token: String, type: String) = Arguments.createMap().apply {
    putString("token", token)
    putString("type", type)
  }

  companion object {
    const val NAME = "SinchPush"
    private const val TAG = "SinchPush"

    @Volatile
    private var legacyOtpCleaned = false

    /** One daemon thread for the foreground retry of E2EE hints: never the main thread (A5). */
    private val resumeExecutor: java.util.concurrent.Executor = java.util.concurrent.Executors.newSingleThreadExecutor { runnable ->
      Thread(runnable, "SinchPushE2eeResume").apply { isDaemon = true }
    }

    /**
     * Must outlast the JS flusher's worst case (up to five failed attempts with
     * 1-8 s jittered backoff between them, and the transport has no request
     * timeout of its own); short enough that a dead one lets go. A lease that
     * lapses mid-flush costs a duplicate report, never a lost one.
     */
    private const val JS_REPORT_LEASE_MS = 120_000L
    private const val REQUEST_CODE_POST_NOTIFICATIONS = 0x534E_434E // 'SNCN'
  }
}

/**
 * The bridge's answer to an applied relay switch.
 *
 * A value that reached storage resolves; one that did not rejects with
 * `E_SET_RELAY_ENABLED`: the switch is applied for this process, and the host
 * has to know that a restart will not see the choice.
 */
internal fun settleRelaySwitch(persisted: Boolean, promise: Promise) {
  if (persisted) {
    promise.resolve(null)
  } else {
    promise.reject("E_SET_RELAY_ENABLED", "relay switch applied but not persisted")
  }
}
