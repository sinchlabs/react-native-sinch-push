import type { TurboModule } from 'react-native';
import { TurboModuleRegistry } from 'react-native';

export interface Spec extends TurboModule {
  getDeviceToken(): Promise<Object>;

  registerForToken(): Promise<void>;

  /** Returns the persisted installation UUID; see `getInstallationId`. */
  getInstallationId(): Promise<string>;

  /** Returns the device facts `Subscribe` and `Hello` carry; see `getDeviceInfo`. */
  getDeviceInfo(): Promise<Object>;

  /** Applies and persists the relay switch; see `setRelayEnabled`. */
  setRelayEnabled(enabled: boolean): Promise<void>;

  /** Whether the relay is on for this install; see `isRelayEnabled`. */
  isRelayEnabled(): Promise<boolean>;

  // --- Persistent WebSocket delivery channel -------------------------------
  // See docs/push-socket-protocol.md. `config` is a PushSocketConfig-shaped
  // object; on Android this starts a foreground service that owns the socket.

  startPushSocket(config: Object): Promise<void>;

  stopPushSocket(): Promise<void>;

  getPushSocketState(): Promise<Object>;

  getPendingPushMessages(): Promise<Object[]>;

  clearPendingPushMessages(): Promise<void>;

  displayNotification(title: string, body: string, data: Object): Promise<void>;

  /**
   * Report DISPLAYED / DISMISSED for a message the host surfaced itself. The
   * native client owns the socket on both platforms, so this is what the public
   * `reportPushMessageStatus` reaches: iOS queues it in the persisted outbox
   * when the socket is suspended, Android forwards it to the socket owner
   * (outbox too while disconnected).
   *
   * Rejects with `E_INVALID_STATUS` for anything but 'displayed' / 'dismissed'
   * and with `E_NOT_RUNNING` when no socket owner exists.
   */
  reportPushMessageStatus(messageId: string, status: string): Promise<void>;

  /**
   * Tell native whether the host registered an in-app handler. It is what the
   * `whenUnhandled` display rule keys on: with a handler registered the native
   * client emits the event and stays quiet, so the app renders its own UI.
   */
  setSocketHandlerRegistered(registered: boolean): Promise<void>;

  // --- Provider-push delivery reports ---------------------------------------
  // A provider push the relay had not delivered is queued natively; JS reads the
  // queue back, reports it and drops the entries it reported.

  /**
   * The queued delivery reports, oldest first. `enqueuedAt` is the epoch
   * milliseconds the entry was queued at.
   */
  getReportOutbox(): Promise<
    ReadonlyArray<{
      messageId: string;
      subscriberId: string;
      enqueuedAt: number;
      /**
       * The `PushEventType` to report: 300 (DELIVERED) when absent (an entry queued before E2EE),
       * 700 (E2EE_DECRYPT_FAILED) for a sealed push the device could not open.
       */
      eventType?: number;
    }>
  >;

  /**
   * Drops the named entries from the queue; the rest keep their place. An entry is named by
   * message id, subscriber id and event type (absent = 300): the DELIVERED and the type-700
   * report of one message are two entries.
   */
  removeReportOutboxEntries(
    entries: ReadonlyArray<{ messageId: string; subscriberId: string; eventType?: number }>,
  ): Promise<void>;

  /** Drops every queued entry. */
  clearReportOutbox(): Promise<void>;

  /**
   * iOS only. Answers a `SinchPushBackgroundWake` event: JS has run the report
   * outbox flush for the wake, and native may call the system completion handler of the
   * `didReceiveRemoteNotification` that queued the report. `sent` means "the
   * outbox is empty now" (so also true when there was nothing to send), not that
   * this wake's report was acknowledged by the server. Native calls it
   * itself after 25 s when JS never answers. A no-op on Android, which never
   * emits the event.
   */
  completeBackgroundWake(wakeId: string, sent: boolean): Promise<void>;

  /**
   * iOS only. Sets the App Group shared with the Notification Service Extension
   * (`ios.appGroup` of `initialize`), or `null` for none; persisted natively. A
   * no-op on Android.
   */
  configureSharedReports(appGroup: string | null): Promise<void>;

  /**
   * Mirrors the minimal report credential
   * `{ accessToken, reportBaseURL, userId, appId }` to native storage; `null`
   * clears it. Never the HMAC secret. On iOS it goes to the App Group container
   * when one is configured, for the Notification Service Extension and for
   * background uploads; on Android it goes to app-private storage, so the
   * messaging service can upload a ReportEvents DELIVERED report with the
   * process dead. JS calls it after every JWT store, and clears it on
   * `removeIdentity` and when `initialize` finds no stored JWT for its account.
   * Nothing re-mints the JWT: once its `exp` has passed, native uploads stop
   * until the next `setIdentity`.
   */
  setSharedReportSession(record: Object | null): Promise<void>;

  /**
   * Removes the delivered notification(s) of an OTP message id (docs/otp-native-contract.md).
   * An unknown id resolves.
   */
  dismissOtpNotification(requestId: string): Promise<void>;

  /**
   * Once: the OTP message id of the notification tap that cold-started the app,
   * else `null` (docs/otp-native-contract.md).
   */
  consumeLaunchOtpHint(): Promise<string | null>;

  /**
   * The opaque OTP template cache blob JS stored with `setOtpTemplateCache`,
   * or `null`. Native never parses it.
   */
  getOtpTemplateCache(): Promise<string | null>;

  /** Stores the OTP template cache blob; `null` clears it. */
  setOtpTemplateCache(json: string | null): Promise<void>;

  /** Loads a public HTTPS image as a bounded local data URI, or null on failure. */
  loadOtpMedia(url: string, requestId: string): Promise<string | null>;

  cancelOtpMedia(requestId: string): void;

  /**
   * Blocks screenshots and recording while the OTP screen is shown (CONTRACT D31). Android:
   * FLAG_SECURE on the activity window and on the Modal's dialog window (`viewTag` is the react
   * tag of a view inside the Modal, -1 when unknown). iOS: covers the app-switcher snapshot and
   * emits `SinchPush:onOtpScreenCaptured`. Resolves with "the screen is being captured right
   * now" (iOS `UIScreen.isCaptured`, always false on Android). Never rejects for a missing
   * activity or view.
   */
  setOtpScreenSecure(secure: boolean, viewTag: number): Promise<boolean>;

  // --- E2EE (docs/e2ee-native-contract.md section 5). Decryption is native only. None of these
  // returns a private key, an envelope or a fetch token. ---

  /**
   * iOS: whether the host's Notification Service Extension can open a sealed push
   * (`ios.e2eeExtension` of `initialize`). K8 (capability to decrypt in the background): without
   * it this install registers no key. Persisted natively. A no-op on Android, where the capability
   * is the build (`SinchPush_firebaseMessaging` is not `none`) and the API level (23+).
   */
  configureE2ee(extensionConfigured: boolean): Promise<void>;

  /**
   * iOS: the host opts in to E2EE **without** a Notification Service Extension (`ios.e2eeWithoutExtension` of
   * `initialize`). The install registers a key that lives in the app's own container (no App Group, no extension), and the
   * app opens a sealed push itself: on a tap, in the background wakes it gets and at every foreground, when it also
   * replaces the fallback notifications still in the notification centre with the real text. Persisted natively; the
   * extension mode (`configureE2ee`) wins when both are set. A no-op on Android, which has no notification service
   * extension: its capability is the build and the API level.
   */
  configureE2eeWithoutExtension(enabled: boolean): Promise<void>;

  /**
   * `setIdentity` / app start: binds the JWT `appId` claim (byte-exact) and the user. A different
   * user than the stored keys belong to wipes every key, the seen set, the fetch ledger and the
   * pending sealed copies, and bumps the identity epoch.
   */
  bindE2eeIdentity(appId: string, userId: string): Promise<void>;

  /**
   * The key to put in `Subscribe`: `{ publicKey, keyId, createdAtSeconds }` (`publicKey` is base64
   * of the 32 key bytes; the pending key if one exists, else the current key, rotated after 30 days from its
   * registration), `{ withdraw: true }` (the install lost the capability after it registered a key:
   * send an empty `public_key`), or `null` (this install registers no key). Never the private key.
   */
  getE2eeKey(appId: string): Promise<Object | null>;

  /**
   * After the Subscribe that carried `keyId` succeeded: pending becomes current. It also ends a pending
   * re-send request (`consumeE2eeResubscribe`).
   */
  confirmE2eeKey(keyId: string): Promise<void>;

  /**
   * After the withdraw Subscribe succeeded: wipes the keys, the seen set and the ledger, and ends a pending
   * re-send request. A withdraw native owes is offered by `getE2eeKey` until this is called, even if the
   * capability came back meanwhile.
   */
  confirmE2eeWithdraw(): Promise<void>;

  /** Logout (`removeIdentity`): wipes everything E2EE holds. Never arms or sends a withdraw. */
  clearE2eeKeys(): Promise<void>;

  /**
   * A read: whether native met an envelope it holds no key for (`unknown_kid` / `no_key`, armed at most once
   * an hour) and no Subscribe has answered it yet. JS re-sends the Subscribe with the current key then. It does
   * not clear the request: `confirmE2eeKey` / `confirmE2eeWithdraw` do, once their Subscribe succeeded, so a
   * Subscribe that fails is asked for again. (The name predates this: it used to take the flag.)
   */
  consumeE2eeResubscribe(): Promise<boolean>;

  addListener(eventName: string): void;

  removeListeners(count: number): void;
}

export default TurboModuleRegistry.getEnforcing<Spec>('SinchPush');
