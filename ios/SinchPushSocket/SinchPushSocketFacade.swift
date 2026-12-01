//  SinchPushSocketFacade.swift — the @objc surface `SinchPush.mm` talks to.
//
//  This is the whole React-facing seam, and it is deliberately the *only* place
//  that knows about the host app: the client below it takes configuration and
//  dependencies, and everything platform-shaped (UIApplication, UserNotifications,
//  Keychain, URLSession) is supplied from `iOS/` or `SystemDependencies.swift`.
//  SinchPush.mm therefore translates a promise block and an NSDictionary and
//  knows nothing about frames, timers or reports — which is what keeps the
//  behaviour testable under `swift test` and keeps the ObjC++ glue thin enough
//  to read.
//
//  Every method here maps 1:1 onto a method in `src/NativeSinchPush.ts`, which
//  is the JS↔native contract; the shapes returned are the ones
//  `src/pushSocket/types.ts` declares (`PushSocketState`, `PushSocketMessage`).

import Foundation

/// Events the facade emits. The names are the strings `SinchPush.mm` passes to
/// `sendEventWithName:` and the strings the JS facade listens on.
@objc public enum SinchPushSocketEvent: Int {
  case socketMessage = 1
  case socketState = 2
}

/// Implemented by `SinchPush.mm`. Kept as a protocol rather than a block
/// property so the emitter is one object and the event names live here next to
/// the code that raises them.
@objc public protocol SinchPushSocketFacadeDelegate: AnyObject {
  func socketFacadeDidEmitMessage(_ message: [String: Any])
  func socketFacadeDidEmitState(_ state: [String: Any])
  /// SB-48: the relay refused the credential. The host refreshes it and
  /// calls back with ``SinchPushSocketFacade/updateToken(_:)``.
  func socketFacadeRequiresTokenRefresh()
  /// An OTP hint (`sinch.push.message_id` of an OTP push or relay message): `SinchPush:onOtpHint`.
  /// Optional, so a delegate that predates OTP still compiles. May be called on any queue.
  @objc optional func socketFacadeDidEmitOtpHint(_ messageId: String)
}

/// Creates the lifecycle observer that drives a client.
///
/// Injected because the live observer needs `UIApplication` (`iOS/`, which the
/// SwiftPM harness on macOS cannot compile), and "is the observer still
/// attached?" is a fact SB-66 needs asserted after a stop and a restart. The
/// fake a test builds observes the same transitions the live one does, so what
/// is asserted is the wiring rather than a stand-in for it.
typealias SocketLifecycleObserverFactory = (SocketClient) -> AppLifecycleObserving

/// Owns one ``SocketClient`` and its dependencies.
@objc(SinchPushSocket)
public final class SinchPushSocketFacade: NSObject {

  /// The ObjC name is spelled out rather than left to Swift's export, because
  /// the bridge calls it and a name that depends on export inference is a build
  /// that breaks when the inference changes.
  @objc(sharedInstance) public static let shared = SinchPushSocketFacade()

  /// Weak, because the delegate is the RCTEventEmitter, which owns the bridge and
  /// can be torn down independently of this object.
  @objc public weak var delegate: SinchPushSocketFacadeDelegate?

  /// Raised when a provider-push report is queued; `SinchPush.mm` forwards it as `SinchPush:onReportQueued`.
  @objc public static let reportQueuedNotificationName = "SinchPushReportQueuedNotification"

  /// The client, created on first use. Exposed for a host that wants to swap a
  /// dependency; nothing outside the module needs it.
  private(set) var client: SocketClient?

  private let store: SocketStateStore
  private let tokenStore: AuthTokenStore
  private let installationIdStore: InstallationIdStore
  private let relaySwitch: RelaySwitchStore
  private let presenter: NotificationPresenting
  private let deliveredNotifications: DeliveredNotificationLookup
  /// The one dedupe set of the process: the client and the push path
  /// in `SinchPush.mm` both go through it.
  private let seenRegistry: SeenMessageRegistry
  /// The provider-push report outbox.
  private let reportOutbox: ReportOutbox
  private let pushDecider: PushPresentationDecider
  /// The ids the APNs path marked first, across launches (H19): the sweep and a tap read them.
  private let apnsMarks: AppApnsMarks
  private let logger: SocketLogger
  /// The socket seam. Held as a property rather than a literal in
  /// ``makeClient()`` because "relay off ⇒ no socket" (SB-66) is only a testable
  /// claim if opening a socket is something a test can count.
  private let transportFactory: SocketTransportFactory
  /// One serial queue by default; a manual clock in the harness, so "no socket
  /// was opened" is a settled fact when the call returns rather than a race.
  private let scheduler: Scheduler
  /// `nil` builds the `UIApplication` observer where UIKit exists and no
  /// observer anywhere else.
  private let lifecycleFactory: SocketLifecycleObserverFactory?
  private var lifecycle: AppLifecycleObserving?
  private var hasConfiguredLifecycle = false

  /// The config most recently handed to ``start(config:)``, kept so a token
  /// refresh can rebuild it (SB-48) without JS resending everything.
  private var currentConfiguration: SocketConfiguration?
  /// E2EE (R2): what the socket client and the push path open sealed pushes with. Attached once at module
  /// load (`SinchPushE2ee.install()`), before any client exists.
  private(set) var e2ee: SocketE2ee?
  // MARK: - Init

  /// The initialiser is internal on purpose: every dependency type is internal
  /// to the pod, and the only thing that has to be reachable from outside is
  /// ``shared`` plus the `@objc` methods below, whose signatures are all
  /// Foundation types the ObjC++ bridge already has.
  init(
    store: SocketStateStore = UserDefaultsSocketStateStore(),
    tokenStore: AuthTokenStore = SocketAuthTokenStore(),
    installationIdStore: InstallationIdStore = KeychainInstallationIdStore.shared,
    relaySwitch: RelaySwitchStore = UserDefaultsRelaySwitchStore(),
    presenter: NotificationPresenting = makeDefaultSocketPresenter(),
    deliveredNotifications: DeliveredNotificationLookup = makeDefaultDeliveredNotificationLookup(),
    seenRegistry: SeenMessageRegistry? = nil,
    reportOutbox: ReportOutbox? = nil,
    logger: SocketLogger = PrintSocketLogger(),
    transportFactory: SocketTransportFactory = URLSessionWebSocketTransportFactory(),
    scheduler: Scheduler = DispatchScheduler(),
    lifecycleFactory: SocketLifecycleObserverFactory? = nil,
    apnsMarks: AppApnsMarks = AppApnsMarks()
  ) {
    self.store = store
    self.tokenStore = tokenStore
    self.installationIdStore = installationIdStore
    self.relaySwitch = relaySwitch
    self.presenter = presenter
    self.deliveredNotifications = deliveredNotifications
    self.transportFactory = transportFactory
    self.scheduler = scheduler
    self.lifecycleFactory = lifecycleFactory
    let registry = seenRegistry ?? SeenMessageRegistry(store: store)
    self.seenRegistry = registry
    let clock: () -> Int64 = { [scheduler] in scheduler.nowMs() }
    let outbox = reportOutbox ?? ReportOutbox(store: store, now: clock)
    self.reportOutbox = outbox
    self.apnsMarks = apnsMarks
    self.pushDecider = PushPresentationDecider(
      registry: registry,
      outbox: outbox,
      onQueued: {
        NotificationCenter.default.post(
          name: Notification.Name(SinchPushSocketFacade.reportQueuedNotificationName),
          object: nil)
      },
      persistedMarks: apnsMarks)
    self.logger = logger
    super.init()
    LegacyOtpCleanup.runOnce()
    #if os(iOS)
    // Wire the dismiss action (RN-019) after `super.init()` rather than inside
    // the default argument: the default presenter is created *by* this facade,
    // so referring back to `shared` from there would recurse.
    if let presenter = presenter as? SocketNotificationPresenter {
      presenter.onDismissed = { [weak self] messageId in
        self?.notificationDidDismiss(messageId: messageId)
      }
    }
    #endif
  }

  private func makeClient() -> SocketClient {
    let client = SocketClient(
      transportFactory: transportFactory,
      // One serial queue for transport callbacks and timers. Two contexts would
      // let a reconnect scheduled from inside a frame handler race the handler
      // that scheduled it.
      scheduler: scheduler,
      random: SystemRandomSource(),
      store: store,
      tokenStore: tokenStore,
      presenter: presenter,
      logger: logger,
      // SB-59: read per Hello, from the same store `getInstallationId()` uses,
      // so the relay and the push API see one id.
      deviceInfo: SystemDeviceInfoProvider(
        installationId: { [installationIdStore] in try installationIdStore.installationId() },
        logger: logger,
        relaySwitch: relaySwitch),
      deliveredNotifications: deliveredNotifications,
      seenRegistry: seenRegistry,
      onOtpHint: { [weak self] messageId in
        self?.delegate?.socketFacadeDidEmitOtpHint?(messageId)
      },
      e2ee: e2ee)
    client.setCallbacks(
      SocketClient.Callbacks(
        onState: { [weak self] state in
          self?.delegate?.socketFacadeDidEmitState(state.dictionary)
        },
        onMessage: { [weak self] message in
          self?.delegate?.socketFacadeDidEmitMessage(message.dictionary)
        },
        onLog: { [weak self] line in
          self?.logger.log(line)
        },
        onAuthRequired: { [weak self] in
          self?.delegate?.socketFacadeRequiresTokenRefresh()
        }))
    return client
  }

  // MARK: - Lifecycle

  /// `startPushSocket(config:)` in the TurboModule spec.
  ///
  /// The config map is `PushSocketConfig` from `src/pushSocket/types.ts`:
  /// `url`, `authToken`, `projectId`, `appId`, `userId`, optional
  /// `pollIntervalMs`, `sdkVersion` and `displayNotifications`.
  ///
  /// Throws ``SocketStartError/relayDisabled`` (SB-66) while the relay is
  /// off, before anything is stored or opened; `SinchPush.mm` rejects the promise
  /// with `E_RELAY_DISABLED`. Seen from ObjC this is `startWithConfig:error:`.
  @objc public func start(config: NSDictionary) throws {
    guard relaySwitch.isEnabled else { throw SocketStartError.relayDisabled }
    guard let configuration = SocketConfiguration(configMap: config) else {
      logger.log("start(config:) called without a usable config map; ignoring")
      return
    }
    currentConfiguration = configuration
    let client = existingOrNewClient()
    client.updateConfiguration(configuration)
    startLifecycleObservingIfNeeded()
  }

  /// `stopPushSocket()`.
  @objc public func stop() {
    stopLifecycleObserving()
    client?.stop()
  }

  /// The relay off switch (SB-66). Persists first, so a process that dies
  /// mid-switch comes back in the state the host asked for. Off stops the socket
  /// (the same stop as ``stop()``: the client and the lifecycle observer); on
  /// starts nothing - the host calls `start`, as after any other stop.
  @objc public func setRelayEnabled(_ enabled: Bool) {
    relaySwitch.setEnabled(enabled)
    if !enabled { stop() }
  }

  /// Whether the relay is on: the persisted value, `false` when never switched on.
  @objc public func isRelayEnabled() -> Bool {
    relaySwitch.isEnabled
  }

  /// `NSError.code` of the error ``start(config:)`` throws while the relay is off.
  @objc public static var relayDisabledErrorCode: Int { SocketStartError.relayDisabledCode }

  /// `NSError.domain` of that same error.
  @objc public static var relayDisabledErrorDomain: String { SocketStartError.errorDomain }

  /// RN-008's credential rotation: a new JWT, a fresh `Hello`, no restart of the
  /// host app. Also the way back from `auth_required`.
  ///
  /// Ignore token/lifecycle reconnects while relay is disabled.
  @objc public func updateToken(_ token: String) {
    guard relaySwitch.isEnabled else {
      logger.log("updateToken: the relay is off; keeping the socket closed")
      return
    }
    guard var configuration = currentConfiguration else { return }
    configuration.authToken = token
    currentConfiguration = configuration
    client?.updateConfiguration(configuration)
  }

  /// `getInstallationId()` — the per-install id.
  ///
  /// The value identifies an *install*, so it exists with or without a socket.
  ///
  /// `nil` means there is no id to give; `SinchPush.mm` turns that into
  /// `E_INSTALLATION_ID_UNAVAILABLE`.
  @objc public func installationId() -> String? {
    do {
      return try installationIdStore.installationId()
    } catch {
      logger.log("getInstallationId: \(error)")
      return nil
    }
  }

  /// `getDeviceInfo()` — the facts `Subscribe` carries (SB-61).
  ///
  /// The same provider and the same installation-id store as `Hello`, so the
  /// push API and the relay are told the same thing. Needs no client. The
  /// `sdkVersion` is always the built-in one: the config's override is a
  /// dev/test knob for `Hello` only.
  ///
  /// `nil` when the installation id is unavailable, which `SinchPush.mm` turns
  /// into `E_INSTALLATION_ID_UNAVAILABLE` like ``installationId()``.
  @objc public func deviceInfo() -> NSDictionary? {
    guard let id = installationId() else { return nil }
    let info = SystemDeviceInfoProvider(
      installationId: { id }, logger: logger, relaySwitch: relaySwitch
    )
      .current(sdkVersionOverride: nil)
    return info.dictionary as NSDictionary
  }

  /// `getPushSocketState()`. Never fabricates a status: an unstarted client
  /// reports `idle`, which is what it is.
  @objc public func stateDictionary() -> NSDictionary {
    let state = client?.currentState ?? SocketState(status: .idle)
    return state.dictionary as NSDictionary
  }

  /// `getPendingPushMessages()`.
  @objc public func pendingMessages() -> NSArray {
    let messages = client?.currentPendingMessages ?? []
    return messages.map { $0.dictionary } as NSArray
  }

  /// The persisted pending list in its stored form (sealed entries keep their `enc`). Read from the store, not the
  /// client, so it is safe from any thread and answers before a client exists. The key store asks it which `previous`
  /// key a stored entry still needs (R3-7).
  func storedPendingMessages() -> [(id: String, metadata: [String: String])] {
    store.loadPendingMessages().map { (id: $0.id, metadata: $0.metadata) }
  }

  /// `clearPendingPushMessages()`.
  @objc public func clearPendingMessages() {
    // An identity can retire during startup, before a relay client has loaded the list.
    if let client {
      client.clearPendingMessages()
    } else {
      store.savePendingMessages([])
      e2ee?.retainFetched(only: [])
    }
  }

  /// `reportPushMessageStatus(messageId, status)` — RN-004's public API.
  ///
  /// Queued rather than sent when the socket is not connected, which is the
  /// iOS case that matters: a notification can be dismissed while the app is in
  /// the background and the report still has to reach the relay (SB-35).
  @objc public func report(messageId: String, status: String) {
    guard let parsed = SocketDeliveryStatus.hostReportable(status) else {
      logger.log("report(\(status)) is not a host-reportable status; ignoring")
      return
    }
    ensureClient()
    client?.report(messageId: messageId, status: parsed)
  }

  /// RN-031: the host app tells native whether an in-app handler is registered,
  /// which is what the `whenUnhandled` display rule keys on. Same call Android
  /// uses (`setHandlerRegistered`).
  @objc public func setHandlerRegistered(_ registered: Bool) {
    ensureClient()
    client?.setHandlerRegistered(registered)
  }

  /// RN-019: a socket notification was dismissed by the user (the
  /// `UNNotificationDismissActionIdentifier` branch of the notification
  /// category). The report is queued, so it survives a suspended socket.
  @objc public func notificationDidDismiss(messageId: String) {
    ensureClient()
    client?.report(messageId: messageId, status: .dismissed)
  }

  // MARK: - Cross-channel dedupe

  /// `willPresentNotification:` — whether this notification should be handled as
  /// today (emit the JS event, present it) or is a copy of a message another
  /// channel delivered first (no event, present nothing). Marks an unseen id.
  /// Socket-originated local notifications always answer `true`.
  @objc public func shouldPresentPush(userInfo: NSDictionary, requestIdentifier: String)
    -> Bool
  {
    pushDecider.decide(
      userInfo: userInfo as? [AnyHashable: Any] ?? [:],
      requestIdentifier: requestIdentifier) == .present
  }

  /// `+didReceiveRemoteNotification:` — marks the push's id (see
  /// ``PushPresentationDecider/decideRemoteNotification(userInfo:appIsActive:)``)
  /// and answers `true` unless it is a copy. An active app's alert push is
  /// looked up but not marked (`willPresent` marks it).
  @objc public func shouldHandleRemotePush(userInfo: NSDictionary, appIsActive: Bool) -> Bool {
    pushDecider.decideRemoteNotification(
      userInfo: userInfo as? [AnyHashable: Any] ?? [:], appIsActive: appIsActive) == .present
  }

  // MARK: - E2EE (R2, R6)

  func attachE2ee(_ e2ee: SocketE2ee) {
    self.e2ee = e2ee
    // K1: the extension's marks (channel `apns`) make the relay's copy of a shown push a duplicate.
    seenRegistry.attachApnsMarks { [weak e2ee] in e2ee?.apnsMarked(messageId: $0) ?? false }
  }

  /// A sealed push this device could not open: one type-700 report (`E2EE_DECRYPT_FAILED`) through the same
  /// outbox, after the DELIVERED that was queued first (M8). The code stays on the device. `false` when it was
  /// queued already or the push names no subscriber.
  @discardableResult
  @objc public func queueE2eeFailureReport(messageId: String, subscriberId: String) -> Bool {
    guard reportOutbox.enqueue(
      messageId: messageId, subscriberId: subscriberId, eventType: ReportEventType.e2eeDecryptFailed)
    else { return false }
    NotificationCenter.default.post(
      name: Notification.Name(SinchPushSocketFacade.reportQueuedNotificationName), object: nil)
    return true
  }

  /// Whether the DELIVERED of this message is queued in the outbox (or was, and was acknowledged): the app's half of
  /// "accounted for" before an extension failure is reported (P9).
  func isDeliveredQueued(messageId: String, subscriberId: String) -> Bool {
    reportOutbox.hasHandled(messageId: messageId, subscriberId: subscriberId, eventType: ReportEventType.delivered)
  }

  /// A lookup miss this soon after `willPresent` started the fetch may only mean the system had not listed the notification
  /// yet (F6): it is asked once more after ``e2eeLookupRetryDelayMs``.
  static let e2eeLookupRetryWindowMs: Int64 = 1_000
  static let e2eeLookupRetryDelayMs = 1_000

  /// The scheduler's clock, for the caller that starts a fetch and hands the time to ``presentE2eeUpdate``.
  func e2eeNowMs() -> Int64 { scheduler.nowMs() }

  /// A hint's fetched content replaces the fallback in the tray, silently (n6). The fallback is the system's APNs
  /// notification, whose request identifier is a UUID, or the message id when sinch-push sets the `apns-collapse-id`: it
  /// is found by the message id in its `userInfo` and replaced under ITS identifier, category and thread.
  ///
  /// - Parameter fetchStartedAtMs: when `willPresent` started the fetch (``e2eeNowMs()``). A miss within
  ///   ``e2eeLookupRetryWindowMs`` of it is asked once more (F6); `nil` asks once.
  func presentE2eeUpdate(
    messageId: String, sinchMessageId: String, title: String?, body: String?, imageUrl: String?,
    metadata: [String: String], fetchStartedAtMs: Int64? = nil
  ) {
    let event = SocketMessageEvent(
      id: messageId, sinchMessageId: sinchMessageId, ackToken: "", title: title, body: body, imageUrl: imageUrl,
      metadata: metadata, importance: 0, trigger: nil, enqueuedAt: 0, receivedAt: scheduler.nowMs(), update: true)
    replaceFallback(event, identityEpoch: e2ee?.identityEpoch, fetchStartedAtMs: fetchStartedAtMs)
  }

  /// Only while the fallback is still in the tray (I5): a notification the user dismissed does not come back. The lookup
  /// answers on the system's queue and may suspend across an identity change, which retires the result (F5, as native).
  private func replaceFallback(_ event: SocketMessageEvent, identityEpoch: Int?, fetchStartedAtMs: Int64?) {
    deliveredNotifications.deliveredNotification(forMessageId: event.id) { [weak self] delivered in
      guard let self, self.e2ee?.identityEpoch == identityEpoch else { return }
      guard let delivered else {
        if let startedAt = fetchStartedAtMs,
          self.scheduler.nowMs() - startedAt < Self.e2eeLookupRetryWindowMs
        {
          _ = self.scheduler.schedule(after: Self.e2eeLookupRetryDelayMs) {
            self.replaceFallback(event, identityEpoch: identityEpoch, fetchStartedAtMs: nil)
          }
        }
        return
      }
      if let generation = event.metadata[SocketMessageEvent.deliveryGenerationKey] {
        self.e2ee?.commitDelivery(generation: generation) {
          self.presenter.post(event, alerting: false, replacing: delivered) { _ in }
        }
      } else {
        self.presenter.post(event, alerting: false, replacing: delivered) { _ in }
      }
    }
  }

  /// `willPresent`: whether this is the silent replacement the SDK posted itself (a local notification carrying
  /// ``kSinchPushReplacementMarkKey``). It is answered with the list only: no banner, no sound, no JS event, no host delegate.
  @objc public func isE2eeReplacement(userInfo: NSDictionary, isRemote: Bool) -> Bool {
    PushMessageIdentity.isE2eeReplacement(userInfo: userInfo as? [AnyHashable: Any] ?? [:], isRemote: isRemote)
  }

  // MARK: - E2EE without an extension (H19)

  /// The decider for the sweep and for a tap: DELIVERED for a message nobody saw yet, and an id this app's own APNs path
  /// marked in an earlier process is the app's own (R1), not another channel's copy. `false`: another channel delivered it.
  func decideForE2eeSweep(userInfo: [AnyHashable: Any], requestIdentifier: String) -> Bool {
    pushDecider.decide(
      userInfo: userInfo, requestIdentifier: requestIdentifier, countsMarksOfEarlierLaunches: true) == .present
  }

  /// A tap on a push: queues its DELIVERED when no channel did, and counts what this app marked in an earlier process
  /// (R3 of H19). The result does not stop the tap: a tapped message always reaches JS.
  @objc public func noteTappedPush(userInfo: NSDictionary, requestIdentifier: String) {
    _ = decideForE2eeSweep(userInfo: userInfo as? [AnyHashable: Any] ?? [:], requestIdentifier: requestIdentifier)
  }

  /// The sweep's replacement: the decrypted content under the identifier of the fallback it replaces, silently, marked as the
  /// sweep's. Its `willPresent` is answered with the list only, so there is no second banner and no JS event.
  func presentSweptReplacement(
    identifier: String, messageId: String, categoryIdentifier: String, threadIdentifier: String,
    userInfo: [AnyHashable: Any], title: String?, body: String?, imageUrl: String?, metadata: [String: String]
  ) {
    let event = SocketMessageEvent(
      id: messageId, sinchMessageId: metadata[kSinchPushMessageIdKey] ?? "", ackToken: "", title: title, body: body,
      imageUrl: imageUrl, metadata: metadata, importance: 0, trigger: nil, enqueuedAt: 0,
      receivedAt: scheduler.nowMs(), update: true)
    let replaced = DeliveredNotification(
      identifier: identifier, categoryIdentifier: categoryIdentifier, threadIdentifier: threadIdentifier,
      userInfo: userInfo)
    presenter.post(event, alerting: false, replacing: replaced, swept: true) { _ in }
  }

  /// A wipe of the keys (another user, withdraw, logout): the marks of the previous identity go.
  @objc public func clearApnsMarks() {
    apnsMarks.removeAll()
  }

  /// `didReceiveNotificationResponse`: whether this is the sweep's replacement (a local notification carrying
  /// ``kSinchPushSweptMarkKey``): a tap on it routes its content to JS.
  @objc public func isE2eeSwept(userInfo: NSDictionary, isRemote: Bool) -> Bool {
    PushMessageIdentity.isE2eeSwept(userInfo: userInfo as? [AnyHashable: Any] ?? [:], isRemote: isRemote)
  }

  // MARK: - OTP

  /// An OTP push that reached the app outside the socket (willPresent, tap, silent wake): emits
  /// `SinchPush:onOtpHint` for its message id. No id, no hint. Not buffered, not deduplicated: JS
  /// fetches the request by id.
  @objc public func emitOtpHint(userInfo: NSDictionary) {
    guard let messageId = SinchPushOtpPolicy.messageId(of: userInfo) else { return }
    delegate?.socketFacadeDidEmitOtpHint?(messageId)
  }

  /// The opaque template blob JS keeps, in the app's own UserDefaults (same key as before).
  private static let otpTemplateCacheKey = "com.sinch.push.otp.templateCache"

  /// `getOtpTemplateCache()`.
  @objc public func otpTemplateCache() -> String? {
    UserDefaults.standard.string(forKey: Self.otpTemplateCacheKey)
  }

  /// `setOtpTemplateCache(json)`; `nil` clears.
  @objc public func setOtpTemplateCache(_ json: String?) {
    if let json {
      UserDefaults.standard.set(json, forKey: Self.otpTemplateCacheKey)
    } else {
      UserDefaults.standard.removeObject(forKey: Self.otpTemplateCacheKey)
    }
  }

  // MARK: - Provider-push report outbox

  /// `getReportOutbox()` — the queued provider-push reports, oldest first.
  @objc public func reportOutboxEntries() -> [NSDictionary] {
    reportOutbox.snapshot().map { entry in
      [
        "messageId": entry.messageId,
        "subscriberId": entry.subscriberId,
        "enqueuedAt": NSNumber(value: entry.enqueuedAtMs),
        "eventType": NSNumber(value: entry.eventType),
      ] as NSDictionary
    }
  }

  /// `removeReportOutboxEntries(entries)` — drops the reports JS flushed; entries without both keys are ignored.
  @objc public func removeReportOutboxEntries(_ entries: [NSDictionary]) {
    let keys = entries.compactMap { entry -> (messageId: String, subscriberId: String, eventType: UInt64)? in
      guard let messageId = entry["messageId"] as? String, !messageId.isEmpty,
        let subscriberId = entry["subscriberId"] as? String, !subscriberId.isEmpty
      else { return nil }
      // No type is a DELIVERED (an entry from before E2EE).
      let type = (entry["eventType"] as? NSNumber)?.uint64Value ?? ReportEventType.delivered
      return (messageId, subscriberId, type)
    }
    reportOutbox.remove(keys: keys)
  }

  /// `clearReportOutbox()` — drops every queued report.
  @objc public func clearReportOutbox() {
    reportOutbox.clear()
  }

  /// The lifecycle observer is UIApplication-driven on iOS; this seam exists so
  /// a host (or a test) can drive the transitions without a running app.
  ///
  /// Ignore token/lifecycle reconnects while relay is disabled.
  @objc public func applyLifecycleSignal(_ signal: String) {
    guard relaySwitch.isEnabled else {
      logger.log("lifecycle signal '\(signal)' ignored: the relay is off")
      return
    }
    switch signal {
    case "background": client?.suspend()
    case "foreground": client?.resume()
    default: logger.log("unknown lifecycle signal '\(signal)'")
    }
  }

  // MARK: - Internals

  @discardableResult
  private func ensureClient() -> SocketClient {
    existingOrNewClient()
  }

  private func existingOrNewClient() -> SocketClient {
    if let client { return client }
    let client = makeClient()
    self.client = client
    // A facade created after a previous process persisted a config (RN-008's
    // relaunch case) picks it up from the store + Keychain on `start()`.
    return client
  }

  private func startLifecycleObservingIfNeeded() {
    guard !hasConfiguredLifecycle else { return }
    hasConfiguredLifecycle = true
    guard let client else { return }
    if let lifecycleFactory {
      let observer = lifecycleFactory(client)
      observer.startObserving()
      lifecycle = observer
      return
    }
    #if canImport(UIKit)
    let observer = UIApplicationSocketLifecycle(client: client)
    observer.startObserving()
    lifecycle = observer
    #endif
  }

  /// Reset hasConfiguredLifecycle when detaching so the next start reattaches.
  private func stopLifecycleObserving() {
    lifecycle?.stopObserving()
    lifecycle = nil
    hasConfiguredLifecycle = false
  }
}

// MARK: - Config decoding

/// The presenter to use when the host supplies none.
///
/// On iOS that is the real thing: `UNNotificationCategoryOptionCustomDismissAction`
/// is the only route to a DISMISSED report for a notification the user swiped
/// away (RN-019), so a build that silently fell back to the no-op presenter
/// would deliver messages with no notification *and* no dismissal reporting.
func makeDefaultSocketPresenter() -> NotificationPresenting {
  #if os(iOS)
  return SocketNotificationPresenter()
  #else
  return NoopNotificationPresenter()
  #endif
}

/// The delivered-notification lookup to use when the host supplies none: the
/// real notification centre on iOS (RN-045).
func makeDefaultDeliveredNotificationLookup() -> DeliveredNotificationLookup {
  #if os(iOS)
  return SystemDeliveredNotificationLookup()
  #else
  return NoDeliveredNotifications()
  #endif
}

extension SocketConfiguration {
  /// Decode the `PushSocketConfig` map JS sends.
  ///
  /// Returns `nil` rather than throwing: the promise in `SinchPush.mm` is
  /// rejected by the JS facade before it ever gets here (`startPushSocket`
  /// requires `url`, `appId` and `userId`), and a second, native-side rejection
  /// path would only produce a worse error message than the one JS already has.
  init?(configMap: NSDictionary) {
    guard let url = configMap["url"] as? String, !url.isEmpty else { return nil }
    guard let authToken = configMap["authToken"] as? String else { return nil }
    guard let appID = configMap["appId"] as? String, !appID.isEmpty else { return nil }
    guard let userID = configMap["userId"] as? String, !userID.isEmpty else { return nil }
    self.init(
      url: url,
      authToken: authToken,
      // RN-008: project_id comes from the JWT, falling back to the config value.
      projectID: (configMap["projectId"] as? String) ?? "",
      appID: appID,
      userID: userID,
      pollIntervalMs: (configMap["pollIntervalMs"] as? NSNumber)?.intValue ?? 0,
      displayNotifications: SocketDisplayRule(
        rawValue: (configMap["displayNotifications"] as? String) ?? "") ?? .whenUnhandled,
      sdkVersion: configMap["sdkVersion"] as? String)
  }
}

// MARK: - Legacy OTP cleanup (S9)

// Removes what the previous (push-stored) OTP build left on disk. That build kept OTP requests
// (some with their code) in `<report directory>/otp/requests.json` (the App Group's `sinch-push` directory and/or the app's `Application Support/com.sinch.push`)
// and unsent results in `Application Support/sinch-push/otp/results.json`. The pull model keeps
// none of it, so those directories are deleted once per process, best effort. The template cache
// (`com.sinch.push.otp.templateCache`, UserDefaults) is still in use and is never touched; the
// old build stored no other OTP UserDefaults key.
enum LegacyOtpCleanup {
  /// UserDefaults key the report layer keeps the App Group id under.
  static let appGroupDefaultsKey = "com.sinch.push.reports.appGroup"

  /// Deletes the legacy `otp` directory under each report directory, and the legacy results
  /// directory (plus its parent when that is left empty). Never throws.
  static func run(reportDirectories: [URL], resultsParent: URL?, fileManager: FileManager = .default) {
    for directory in reportDirectories {
      try? fileManager.removeItem(at: directory.appendingPathComponent("otp", isDirectory: true))
    }
    if let parent = resultsParent {
      try? fileManager.removeItem(at: parent.appendingPathComponent("otp", isDirectory: true))
      if let rest = try? fileManager.contentsOfDirectory(atPath: parent.path), rest.isEmpty {
        try? fileManager.removeItem(at: parent)
      }
    }
  }

  private static let once: Void = {
    let fileManager = FileManager.default
    var reportDirectories: [URL] = []
    var resultsParent: URL?
    if let support = try? fileManager.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
    {
      reportDirectories.append(support.appendingPathComponent("com.sinch.push", isDirectory: true))
      resultsParent = support.appendingPathComponent("sinch-push", isDirectory: true)
    }
    if let group = UserDefaults.standard.string(forKey: appGroupDefaultsKey), !group.isEmpty,
      let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: group)
    {
      reportDirectories.append(container.appendingPathComponent("sinch-push", isDirectory: true))
    }
    run(reportDirectories: reportDirectories, resultsParent: resultsParent)
  }()

  /// Once per process, off the caller's thread.
  static func runOnce() {
    DispatchQueue.global(qos: .utility).async { _ = once }
  }
}
