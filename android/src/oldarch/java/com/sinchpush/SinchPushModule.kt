package com.sinchpush

import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReactContextBaseJavaModule
import com.facebook.react.bridge.ReactMethod
import com.facebook.react.bridge.ReadableArray
import com.facebook.react.bridge.ReadableMap

class SinchPushModule(reactContext: ReactApplicationContext) :
  ReactContextBaseJavaModule(reactContext) {

  private val impl = SinchPushModuleImpl(reactContext)

  override fun getName(): String = SinchPushModuleImpl.NAME

  @ReactMethod
  fun getDeviceToken(promise: Promise) = impl.getDeviceToken(promise)

  @ReactMethod
  fun registerForToken(promise: Promise) = impl.registerForToken(promise)

  @ReactMethod
  fun getInstallationId(promise: Promise) = impl.getInstallationId(promise)

  @ReactMethod
  fun getDeviceInfo(promise: Promise) = impl.getDeviceInfo(promise)

  @ReactMethod
  fun setRelayEnabled(enabled: Boolean?, promise: Promise) = impl.setRelayEnabled(enabled, promise)

  @ReactMethod
  fun isRelayEnabled(promise: Promise) = impl.isRelayEnabled(promise)

  @ReactMethod
  fun startPushSocket(config: ReadableMap?, promise: Promise) =
    impl.startPushSocket(config, promise)

  @ReactMethod
  fun stopPushSocket(promise: Promise) = impl.stopPushSocket(promise)

  @ReactMethod
  fun getPushSocketState(promise: Promise) = impl.getPushSocketState(promise)

  @ReactMethod
  fun getPendingPushMessages(promise: Promise) = impl.getPendingPushMessages(promise)

  @ReactMethod
  fun clearPendingPushMessages(promise: Promise) = impl.clearPendingPushMessages(promise)

  @ReactMethod
  fun reportPushMessageStatus(messageId: String?, status: String?, promise: Promise) =
    impl.reportPushMessageStatus(messageId, status, promise)

  @ReactMethod
  fun setSocketHandlerRegistered(registered: Boolean?, promise: Promise) =
    impl.setSocketHandlerRegistered(registered, promise)

  @ReactMethod
  fun displayNotification(title: String?, body: String?, data: ReadableMap?, promise: Promise) =
    impl.displayNotification(title, body, data, promise)

  @ReactMethod
  fun getOtpTemplateCache(promise: Promise) = impl.getOtpTemplateCache(promise)

  @ReactMethod
  fun setOtpTemplateCache(json: String?, promise: Promise) =
    impl.setOtpTemplateCache(json, promise)

  @ReactMethod
  fun loadOtpMedia(url: String, requestId: String, promise: Promise) =
    impl.loadOtpMedia(url, requestId, promise)

  @ReactMethod
  fun cancelOtpMedia(requestId: String) = impl.cancelOtpMedia(requestId)

  @ReactMethod
  fun dismissOtpNotification(requestId: String?, promise: Promise) =
    impl.dismissOtpNotification(requestId, promise)

  @ReactMethod
  fun consumeLaunchOtpHint(promise: Promise) = impl.consumeLaunchOtpHint(promise)

  @ReactMethod
  fun setOtpScreenSecure(secure: Boolean, viewTag: Double, promise: Promise) =
    impl.setOtpScreenSecure(secure, viewTag, promise)

  @ReactMethod
  fun configureE2ee(extensionConfigured: Boolean, promise: Promise) =
    impl.configureE2ee(extensionConfigured, promise)

  @ReactMethod
  fun configureE2eeWithoutExtension(enabled: Boolean, promise: Promise) =
    impl.configureE2eeWithoutExtension(enabled, promise)

  @ReactMethod
  fun bindE2eeIdentity(appId: String, userId: String, promise: Promise) =
    impl.bindE2eeIdentity(appId, userId, promise)

  @ReactMethod
  fun getE2eeKey(appId: String, promise: Promise) = impl.getE2eeKey(appId, promise)

  @ReactMethod
  fun confirmE2eeKey(keyId: String, promise: Promise) = impl.confirmE2eeKey(keyId, promise)

  @ReactMethod
  fun confirmE2eeWithdraw(promise: Promise) = impl.confirmE2eeWithdraw(promise)

  @ReactMethod
  fun clearE2eeKeys(promise: Promise) = impl.clearE2eeKeys(promise)

  @ReactMethod
  fun consumeE2eeResubscribe(promise: Promise) = impl.consumeE2eeResubscribe(promise)

  @ReactMethod
  fun getReportOutbox(promise: Promise) = impl.getReportOutbox(promise)

  @ReactMethod
  fun removeReportOutboxEntries(entries: ReadableArray?, promise: Promise) =
    impl.removeReportOutboxEntries(entries, promise)

  @ReactMethod
  fun clearReportOutbox(promise: Promise) = impl.clearReportOutbox(promise)

  @ReactMethod
  fun completeBackgroundWake(wakeId: String, sent: Boolean, promise: Promise) =
    impl.completeBackgroundWake(wakeId, sent, promise)

  @ReactMethod
  fun configureSharedReports(appGroup: String?, promise: Promise) =
    impl.configureSharedReports(appGroup, promise)

  @ReactMethod
  fun setSharedReportSession(record: ReadableMap?, promise: Promise) =
    impl.setSharedReportSession(record, promise)
}
