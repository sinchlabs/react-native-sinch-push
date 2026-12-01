//  SocketE2eeAdapter.swift — the app's E2EE: `SocketE2ee` for the socket client over `E2eeApp`, and the @objc
//  face `SinchPush.mm` calls (bridge methods and the two APNs entry points).
//
//  The logic lives in `Core/E2ee/E2eeApp.swift` (ported from the native SDK's `E2eeRuntime`, tested under
//  SwiftPM). This file is RN glue: it maps types for the socket seam, routes the results of the app-side
//  entry points to the JS events (`update`, once per message id: `claimEvent`) and to the OTP hint path, and
//  replaces the notification only from `willPresent`, as the native SDK does.

import Foundation
#if canImport(UIKit)
import UIKit
import UserNotifications
#endif

final class SocketE2eeAdapter: SocketE2ee {
  let app: E2eeApp
  init(app: E2eeApp) { self.app = app }

  func isSealed(_ metadata: [String: String]) -> Bool { E2eeDecryptor.isSealed(metadata) }

  func openRelay(messageId: String, metadata: [String: String], generation: String?) -> SocketE2eeOpen {
    switch app.openRelay(messageId: messageId, metadata: metadata, generation: generation) {
    case .plain: return .plain
    case .opened(let copy, let duplicate): return .opened(copy: Self.map(copy), duplicate: duplicate)
    case .failed(let copy, let code): return .failed(copy: Self.map(copy), code: code.rawValue)
    case .hint(let copy, let token): return .hint(copy: Self.map(copy), token: token)
    }
  }

  func fetchRelayHint(
    messageId: String, metadata: [String: String], generation: String?,
    completion: @escaping (SocketE2eeFetchResult) -> Void
  ) {
    app.fetchRelayHint(messageId: messageId, metadata: metadata, generation: generation) { result in
      switch result {
      case .opened(let copy, let duplicate): completion(.opened(copy: Self.map(copy), duplicate: duplicate))
      case .failed(let code): completion(.failed(code: code.rawValue))
      case .cancelled: completion(.cancelled)
      }
    }
  }

  func forStorage(messageId: String, metadata: [String: String], generation: String?) -> [String: String] {
    app.forStorage(messageId: messageId, metadata: metadata, generation: generation)
  }

  func reading(_ items: [(id: String, metadata: [String: String])]) -> [SocketE2eeCopy?] {
    app.reading(items).map { $0.map(Self.map) }
  }

  var identityEpoch: Int { app.identityEpoch }
  var deliveryGeneration: String? { app.deliveryGeneration }

  func commitDelivery(generation: String?, _ publish: () -> Void) {
    app.commitDelivery(generation: generation, publish)
  }

  func retainFetched(only ids: Set<String>) { app.retainFetched(only: ids) }

  func apnsMarked(messageId: String) -> Bool { app.apnsMarked(messageId: messageId) }

  static func map(_ copy: E2eeCopy) -> SocketE2eeCopy {
    SocketE2eeCopy(metadata: copy.metadata, title: copy.title, body: copy.body, imageUrl: copy.imageUrl)
  }
}

#if canImport(UIKit)
/// The notification centre the foreground sweep lists and edits (H19).
final class SystemDeliveredNotificationCentre: E2eeDeliveredNotificationCentre {
  func allDelivered(completion: @escaping ([E2eeDeliveredEntry]) -> Void) {
    UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
      completion(
        delivered.map { notification in
          let info = notification.request.content.userInfo
          return E2eeDeliveredEntry(
            identifier: notification.request.identifier, userInfo: info,
            categoryIdentifier: notification.request.content.categoryIdentifier,
            threadIdentifier: notification.request.content.threadIdentifier, date: notification.date,
            // The relay's own local notification, or a replacement this SDK posted: never a sealed APNs push.
            isOwnLocalPost: PushMessageIdentity.isSocketOriginated(userInfo: info)
              || (info[kSinchPushReplacementMarkKey] as? String) == "1")
        })
    }
  }

  func removeDelivered(identifiers: [String]) {
    guard !identifiers.isEmpty else { return }
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
  }
}
#endif

/// The ObjC face of E2EE: `getE2eeKey` and friends, and the app-side push entry points.
@objc(SinchPushE2ee)
public final class SinchPushE2ee: NSObject {
  static let app: E2eeApp = {
    let app = E2eeApp(
      directory: { ReportCenter.live.e2eeDirectory() },
      privateDirectory: { ReportCenter.live.e2eePrivateDirectory() },
      installationId: { try? KeychainInstallationIdStore.shared.installationId() })
    // Another user, a withdraw or a logout: the pending sealed copies go with the keys, and so do the APNs marks of the
    // previous identity (H19).
    app.onWipe = {
      SinchPushSocketFacade.shared.clearPendingMessages()
      SinchPushSocketFacade.shared.clearApnsMarks()
    }
    app.onDeliveryRetired = { retired in
      SinchPushLaunchTaps.shared.clear()
      SinchPushLaunchOtpHint.shared.retire(retired)
      removeRetiredNotifications(retired)
    }
    // A stored entry keeps the `previous` key it is sealed to past the grace (R3-7).
    app.storedEntries = { SinchPushSocketFacade.shared.storedPendingMessages() }
    // The extension's background session finished: its DELIVERED are marked, so what the extension could not open is
    // reported now rather than at the next launch or foreground (native `onExtensionSessionFinished`).
    ReportUploader.onExtensionSessionFinished = { [weak app] in app?.drainExtensionFailures() }
    // An extension failure waits for the DELIVERED of its message: the extension's upload (sent, in flight or left
    // to the app as a retry), or the app's own outbox (P9).
    app.deliveredAccounted = { messageId, subscriberId in
      ReportCenter.live.deliveryAccounted(messageId: messageId, subscriberId: subscriberId)
        || SinchPushSocketFacade.shared.isDeliveredQueued(messageId: messageId, subscriberId: subscriberId)
    }
    // One type-700 report per message, after the DELIVERED that was queued first (M8).
    app.failureSink = { messageId, subscriberId in
      SinchPushSocketFacade.shared.queueE2eeFailureReport(messageId: messageId, subscriberId: subscriberId)
    }
    // A hint fetched on a later foreground feeds JS and the OTP path only; the tray keeps the fallback (K10).
    app.onLateContent = { late in SinchPushE2ee.routeLate(late) }
    return app
  }()
  static let adapter = SocketE2eeAdapter(app: app)

  #if canImport(UIKit)
  /// The foreground sweep of the mode without an extension (H19): replaces the fallbacks in the notification centre with
  /// their content, silently. It runs off the main thread; only the protected-data check is read on it.
  static let sweeper = E2eeDeliveredSweeper(
    app: app, centre: { SystemDeliveredNotificationCentre() },
    // The sweep also looks at pushes an earlier process marked: those are the app's own, not another channel's.
    decide: { SinchPushSocketFacade.shared.decideForE2eeSweep(userInfo: $0, requestIdentifier: $1) },
    routeOtp: { routeOtp($0) },
    post: { replacement in
      let copy = replacement.copy
      SinchPushSocketFacade.shared.presentSweptReplacement(
        identifier: replacement.identifier, messageId: replacement.messageId,
        categoryIdentifier: replacement.categoryIdentifier, threadIdentifier: replacement.threadIdentifier,
        userInfo: replacement.userInfo, title: copy.title, body: copy.body, imageUrl: copy.imageUrl,
        metadata: copy.metadata)
    },
    isProtectedDataAvailable: {
      if Thread.isMainThread { return UIApplication.shared.isProtectedDataAvailable }
      return DispatchQueue.main.sync { UIApplication.shared.isProtectedDataAvailable }
    })
  #endif

  private static let installLock = NSLock()
  private static var foregroundObserver: NSObjectProtocol?

  /// Module load: hands the socket client its opener. Before any client exists. Also arms the foreground retry
  /// (P10): every return to the foreground reports the extension's failures and fetches the hints that failed, and (H19, in
  /// the mode without an extension) sweeps the notification centre.
  @objc public static func install() {
    SinchPushSocketFacade.shared.attachE2ee(adapter)
    #if canImport(UIKit)
    app.onDeliveredSweep = { sweeper.sweep() }
    installLock.lock()
    defer { installLock.unlock() }
    guard foregroundObserver == nil else { return }
    foregroundObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
    ) { _ in
      // Reads the App Group and the retry file and may fetch: never on the main queue.
      DispatchQueue.global(qos: .utility).async { replayExtensionFailures() }
      // The sweep decides for itself whether its mode is on; it runs off the main queue as well.
      app.sweepDeliveredNotifications()
    }
    #endif
  }

  // MARK: Bridge (part 4 §2.2)

  @objc public static func configure(extensionConfigured: Bool) { _ = applyExtensionConfiguration(extensionConfigured) }

  @objc public static func applyExtensionConfiguration(_ enabled: Bool) -> Bool {
    app.configureExtension(enabled)
  }

  /// `ios.e2eeWithoutExtension` (H19): persisted, then the mode is applied: a switch keeps the key (it moves between the
  /// App Group and the app's own directory), the extension's failures and the retried hints are looked at, and the
  /// notification centre is swept, unless the app was started in the background (there the user has not opened it: the lock
  /// screen keeps the fallback text until the app is next opened, when the foreground observer sweeps, R2).
  @objc public static func configureWithoutExtension(_ enabled: Bool) { _ = applyWithoutExtensionConfiguration(enabled) }

  @objc public static func applyWithoutExtensionConfiguration(_ enabled: Bool) -> Bool {
    guard app.withConfiguration({
      guard app.configureWithoutExtension(enabled) else { return false }
      app.moveKeysToPreferred()
      return true
    }) else { return false }
    DispatchQueue.global(qos: .utility).async {
      replayExtensionFailures()
      sweepAtLaunch()
    }
    return true
  }

  /// Not in a launch the system started in the background (a content-available wake): `applicationState` is read on the
  /// main thread.
  private static func sweepAtLaunch() {
    #if canImport(UIKit)
    DispatchQueue.main.async {
      guard UIApplication.shared.applicationState != .background else { return }
      app.sweepDeliveredNotifications()
    }
    #endif
  }

  @objc public static func bind(appId: String, userId: String) { _ = bindIdentity(appId: appId, userId: userId) }

  @objc public static func bindIdentity(appId: String, userId: String) -> Bool {
    let success = app.bind(appId: appId, userId: userId)
    removeRetiredNotifications(app.retiredDeliveryGenerations)
    return success
  }

  /// `{publicKey (base64), keyId, createdAtSeconds}`, `{withdraw: true}` or `nil`. Never the private key.
  @objc public static func key(appId: String) -> NSDictionary? {
    switch app.key(appId: appId) {
    case .key(let publicKey, let keyId, let createdAt):
      return [
        "publicKey": Data(publicKey).base64EncodedString(), "keyId": keyId,
        "createdAtSeconds": NSNumber(value: createdAt),
      ]
    case .withdraw: return ["withdraw": true]
    case .noKey: return nil
    }
  }

  @objc public static func confirmKey(_ keyId: String) { app.confirmKey(keyId) }

  @objc public static func confirmWithdraw() { _ = retireKeys(withdrawing: true) }

  @objc public static func clearKeys() { _ = retireKeys(withdrawing: false) }

  @objc(retireKeysWithdrawing:) public static func retireKeys(withdrawing: Bool) -> Bool {
    withdrawing ? app.confirmWithdraw() : app.clear()
  }

  static func removeRetiredNotifications(_ retired: Set<String>) {
    #if canImport(UIKit)
    guard !retired.isEmpty else { return }
    let centre = UNUserNotificationCenter.current()
    func retiredIdentifier(_ request: UNNotificationRequest) -> String? {
      let info = request.content.userInfo
      guard let generation = info[E2eeKeys.deliveryGeneration] as? String, retired.contains(generation),
        isSdkDelivery(info, isRemote: request.trigger is UNPushNotificationTrigger)
      else { return nil }
      return request.identifier
    }
    centre.getDeliveredNotifications { notifications in
      centre.removeDeliveredNotifications(withIdentifiers: notifications.compactMap { retiredIdentifier($0.request) })
    }
    centre.getPendingNotificationRequests { requests in
      centre.removePendingNotificationRequests(withIdentifiers: requests.compactMap(retiredIdentifier))
    }
    #endif
  }

  @objc public static func isRetiredDelivery(_ userInfo: NSDictionary, isRemote: Bool) -> Bool {
    let info = userInfo as? [AnyHashable: Any] ?? [:]
    return isSdkDelivery(info, isRemote: isRemote) && !app.isCurrentDelivery(info)
  }

  private static func isSdkDelivery(_ info: [AnyHashable: Any], isRemote: Bool) -> Bool {
    isRemote
      ? isNseDelivery(info)
      : PushMessageIdentity.isE2eeSwept(userInfo: info, isRemote: false)
        || (info[E2eeKeys.deliveryGeneration] != nil
          && (PushMessageIdentity.isSocketOriginated(userInfo: info)
            || PushMessageIdentity.isE2eeReplacement(userInfo: info, isRemote: false)))
  }

  @objc public static func withCurrentDelivery(_ userInfo: NSDictionary, perform: () -> Void) {
    let info = userInfo as? [AnyHashable: Any] ?? [:]
    _ = withCurrentDelivery(userInfo, isRemote: isNseDelivery(info), perform: perform)
  }

  @objc @discardableResult public static func withCurrentDelivery(
    _ userInfo: NSDictionary, isRemote: Bool, perform: () -> Void
  ) -> Bool {
    let info = userInfo as? [AnyHashable: Any] ?? [:]
    guard isSdkDelivery(info, isRemote: isRemote) else {
      perform()
      return true
    }
    return app.commitDelivery(generation: info[E2eeKeys.deliveryGeneration] as? String, perform)
  }

  /// Keep host delegates inside the app's configuration transaction without holding the file lock
  /// while their synchronous completion or delegate chain calls back into the SDK.
  @objc public static func withCurrentNotification(_ userInfo: NSDictionary, isRemote: Bool, perform: () -> Void) -> Bool {
    let info = userInfo as? [AnyHashable: Any] ?? [:]
    guard isSdkDelivery(info, isRemote: isRemote) else {
      perform()
      return true
    }
    return app.withConfiguration {
      guard app.isCurrentDelivery(info) else { return false }
      perform()
      return true
    }
  }

  @objc @discardableResult public static func withDeliveryGeneration(_ generation: String?, perform: () -> Void) -> Bool {
    guard let generation else {
      perform()
      return true
    }
    return app.commitDelivery(generation: generation, perform)
  }

  private static func isNseDelivery(_ info: [AnyHashable: Any]) -> Bool {
    (info[E2eeKeys.owner] as? String) == "sinch" && (info[E2eeKeys.dec] as? String) == "1"
      && info[E2eeKeys.enc] == nil && info[E2eeKeys.fetch] == nil && info[E2eeKeys.fetchReference] == nil
      && info[E2eeKeys.deliveryGeneration] != nil
  }

  @objc public static func handOffOtpTap(_ userInfo: NSDictionary, isRemote: Bool, emit: () -> Void) {
    let info = userInfo as? [AnyHashable: Any] ?? [:]
    guard let messageId = SinchPushOtpPolicy.messageId(of: userInfo) else { return }
    withCurrentDelivery(userInfo, isRemote: isRemote) {
      let generation = isSdkDelivery(info, isRemote: isRemote) ? info[E2eeKeys.deliveryGeneration] as? String : nil
      SinchPushLaunchOtpHint.shared.handOff(messageId, generation: generation, emit: emit)
    }
  }

  @objc public static func handOffOpenedOtpTap(_ userInfo: NSDictionary, generation: String?, emit: () -> Void) {
    guard let messageId = SinchPushOtpPolicy.messageId(of: userInfo) else { return }
    withDeliveryGeneration(generation) {
      SinchPushLaunchOtpHint.shared.handOff(messageId, generation: generation, emit: emit)
    }
  }

  @objc public static func consumeLaunchOtpHint(_ completion: @escaping (String?) -> Void) {
    DispatchQueue.main.async {
      app.withConfiguration {
        guard let pending = SinchPushLaunchOtpHint.shared.takePending() else { return completion(nil) }
        if !withDeliveryGeneration(pending.generation, perform: { completion(pending.messageId) }) {
          completion(nil)
        }
      }
    }
  }

  @objc public static func handOffOpenedTap(_ message: NSDictionary, generation: String?, emit: (() -> Void)?) {
    withDeliveryGeneration(generation) {
      SinchPushLaunchTaps.shared.handOff(message, generation: generation, emit: emit)
    }
  }

  @objc public static func withPendingMessages(_ publish: (NSArray) -> Void) {
    app.withConfiguration { publish(SinchPushSocketFacade.shared.pendingMessages()) }
  }

  @objc public static func markLaunchTapsReady(_ emit: @escaping (NSDictionary) -> Void) {
    SinchPushLaunchTaps.shared.markReadyAfterMainQueueSetup(emitPending: emit, serialize: { app.withConfiguration($0) }) {
      message, generation in
      withDeliveryGeneration(generation) { emit(message) }
    }
  }

  /// `true` while a re-send of the Subscribe is wanted; the flag ends with the Subscribe that succeeded (`confirmKey`).
  @objc public static func consumeResubscribe() -> Bool { app.consumeResubscribe() }

  // MARK: Reports (K13) and the retry of hints (P10)

  /// The sealed pushes the extension could not open become type-700 reports of the app's outbox, once the DELIVERED of
  /// their message is accounted for (P9); the hints whose fetch failed are fetched again (P10). Run at launch and
  /// whenever JS reads the outbox (every foreground flush).
  @objc public static func replayExtensionFailures() {
    app.retryRetiredKeyDeletion()
    removeRetiredNotifications(app.retiredDeliveryGenerations)
    app.drainExtensionFailures()
    app.drainRetries()
  }

  // MARK: App-side push (entry points 5, 6)

  /// Call **after** `shouldPresentPush` / `shouldHandleRemotePush` queued the DELIVERED on the visible map.
  /// Returns `{userInfo, sealed, duplicate, emit}` (`duplicate` stops only a banner or a second local post, `emit`
  /// is the once-per-message JS event): `userInfo` has `enc`, `fetch`, `kid` and `dec` removed and, when the envelope
  /// opened, the sealed content (never `sinch.push.otp.code`, K4); a failure is queued as one type-700 report; a hint
  /// starts its fetch in the background and its result arrives as an update (n6). `fromWillPresent`: only then does
  /// a fetched hint also replace the notification in the tray, silently, under the same identifier (as native).
  @objc public static func resolve(_ userInfo: NSDictionary, fromWillPresent: Bool) -> NSDictionary {
    resolve(userInfo, fromWillPresent: fromWillPresent, isRemote: true)
  }

  @objc public static func resolve(_ userInfo: NSDictionary, fromWillPresent: Bool, isRemote: Bool) -> NSDictionary {
    let info = userInfo as? [AnyHashable: Any] ?? [:]
    let strings = E2eeApp.stringPayload(info)
    var result: [String: Any] = [
      "userInfo": E2eeApp.stripped(info) as NSDictionary, "sealed": false, "duplicate": false, "emit": true,
    ]
    guard isRemote else { return result as NSDictionary }
    if isNseDelivery(info) {
      let generation = info[E2eeKeys.deliveryGeneration] as? String
      result["sealed"] = true
      result["generation"] = generation
      result["emit"] = false
      app.commitDelivery(generation: generation) {
        result["emit"] = !E2eeKeys.isOtp(strings) && app.mode() == .notificationExtension && app.claimEvent(strings)
      }
      return result as NSDictionary
    }
    guard E2eeApp.isSealedApns(strings) else { return result as NSDictionary }
    let generation = app.deliveryGeneration
    result["sealed"] = true
    result["generation"] = generation
    result["emit"] = false
    switch app.prepare(info, generation: generation) {
    case .plain:
      result["sealed"] = false
    case .opened(let merged, let duplicate, _):
      withDeliveryGeneration(generation) {
        result["userInfo"] = merged as NSDictionary
        result["duplicate"] = duplicate
        result["emit"] = app.claimEvent(strings)
      }
    case .failed(let stripped, _):
      withDeliveryGeneration(generation) {
        result["userInfo"] = stripped as NSDictionary
        result["emit"] = app.claimEvent(strings)
        if generation != nil { app.reportFailure(userInfo: info) }
      }
    case .hint(let stripped, _):
      var fetch = false
      app.commitDelivery(generation: generation) {
        result["userInfo"] = stripped as NSDictionary
        fetch = app.claimEvent(strings)
        result["emit"] = fetch
        if !fetch, fromWillPresent, let messageId = info[E2eeKeys.messageId] as? String {
          app.requestReplaceOnCompletion(messageId: messageId, generation: generation)
        }
      }
      if fetch { startFetch(info, generation: generation, replacing: fromWillPresent) }
    }
    return result as NSDictionary
  }

  /// A tap on a notification of the mode without an extension (H19): the content always reaches JS, even when its `enc` was
  /// shown or opened already (a launch sweep or a wake that ran first marked it, R3). `nil` when this is not such a tap
  /// (another mode, a plain push, not the default action): the host's own handling stands. Otherwise
  /// `{userInfo, title?, body?}`, the map JS gets as `message` (with `enc`, `fetch`, `kid` and `dec` out, and the opened
  /// content in when the envelope opened, never `sinch.push.otp.code`):
  ///  - a sealed fallback: its DELIVERED is queued when no channel did, then an inline envelope opens, a failure is reported
  ///    once, and a hint shows its fallback now and starts its fetch, whose content arrives as an `update` (n6) and is
  ///    never held back by a copy another path saw (`tapped`);
  ///  - a replacement the foreground sweep made (a local notification): nothing was routed to JS when it was posted, so its
  ///    content (the notification's own title and body, `title` / `body`) is routed now (R14).
  @objc public static func resolveTap(
    _ userInfo: NSDictionary, isRemote: Bool, requestIdentifier: String, title: String?, body: String?
  ) -> NSDictionary? {
    let info = userInfo as? [AnyHashable: Any] ?? [:]
    let isSwept = SinchPushSocketFacade.shared.isE2eeSwept(userInfo: userInfo, isRemote: isRemote)
    let isOpenedByNse = isRemote && isNseDelivery(info)
    if isSwept || isOpenedByNse {
      guard app.mode() == (isSwept ? .appOnly : .notificationExtension), app.isCurrentDelivery(info) else { return nil }
      let clean = E2eeApp.stripped(isSwept ? PushMessageIdentity.sweptTapUserInfo(info) : info)
      var result: [String: Any] = ["userInfo": clean as NSDictionary,
                                   "generation": info[E2eeKeys.deliveryGeneration] as? String ?? ""]
      if E2eeKeys.isOtp(E2eeApp.stringPayload(clean)) { return result as NSDictionary }
      if let title, !title.isEmpty { result["title"] = title }
      if let body, !body.isEmpty { result["body"] = body }
      return result as NSDictionary
    }
    guard app.mode() == .appOnly, isRemote, E2eeApp.isSealedApns(E2eeApp.stringPayload(info)),
      let generation = app.deliveryGeneration else { return nil }
    // DELIVERED first, when no channel queued it (M8); a tap is never stopped by the answer.
    SinchPushSocketFacade.shared.noteTappedPush(userInfo: userInfo, requestIdentifier: requestIdentifier)
    switch app.prepare(info, generation: generation) {
    case .plain:
      return nil
    case .opened(let merged, _, _):
      return ["userInfo": merged as NSDictionary, "generation": generation]
    case .failed(let stripped, _):
      app.commitDelivery(generation: generation) { app.reportFailure(userInfo: info) }
      return ["userInfo": stripped as NSDictionary, "generation": generation]
    case .hint(let stripped, _):
      startFetch(info, generation: generation, replacing: false, tapped: true)
      return ["userInfo": stripped as NSDictionary, "generation": generation]
    }
  }

  private static func startFetch(
    _ info: [AnyHashable: Any], generation: String?, replacing: Bool, tapped: Bool = false
  ) {
    guard let generation, let messageId = info[E2eeKeys.messageId] as? String,
      app.commitDelivery(generation: generation, {
        app.beginHintFetch(messageId: messageId, replace: replacing, generation: generation)
      }) else { return }
    let payload = E2eeApp.stringPayload(info)
    let startedAtMs = SinchPushSocketFacade.shared.e2eeNowMs()
    app.fetchHint(payload: payload, tapped: tapped, generation: generation) { result in
      let replacing = app.finishHintFetch(messageId: messageId, generation: generation)
      guard case .opened(let copy, let duplicate, _) = result else { return }
      let data = copy.metadata
      var replace = false
      app.commitDelivery(generation: generation) {
        if !tapped, routeOtp(data) { return }
        var message: [String: Any] = ["data": data, "source": "apns", "update": true]
        if let title = copy.title { message["title"] = title }
        if let body = copy.body { message["body"] = body }
        if let identity = info["identity"] as? String { message["identity"] = identity }
        if tapped {
          SinchPushTappedContent.deliver(message: message, data: data, generation: generation) {
            SinchPushSocketFacade.shared.emitOtpHint(userInfo: $0)
          }
          return
        }
        NotificationCenter.default.post(
          name: Notification.Name("SinchPushMessageNotification"), object: nil, userInfo: message)
        replace = replacing && !duplicate
      }
      if replace {
        SinchPushSocketFacade.shared.presentE2eeUpdate(
          messageId: messageId, sinchMessageId: data[E2eeKeys.messageId] ?? "", title: copy.title, body: copy.body,
          imageUrl: copy.imageUrl, metadata: data.merging([E2eeKeys.deliveryGeneration: generation]) { _, new in new },
          fetchStartedAtMs: startedAtMs)
      }
    }
  }

  /// A hint that opened to `kind=otp` takes the OTP path only: the message id of a verified one, never the generic
  /// event or a local notification, and never the code (K4). `true` when it was OTP.
  private static func routeOtp(_ data: [String: String]) -> Bool {
    guard SinchPushOtpPolicy.isOtp(data) else { return false }
    if SinchPushOtpPolicy.isVerifiedOtp(data), let messageId = SinchPushOtpPolicy.messageId(of: data) {
      SinchPushSocketFacade.shared.emitOtpHint(userInfo: ["sinch.push.kind": "otp", "sinch.push.message_id": messageId])
    }
    return true
  }

  /// The late result of a retried hint: the OTP path, else one `update` JS event for the message id (K10: the tray
  /// is not rewritten). `claimEvent` is not asked: an update carries the content the first event lacked, and JS replaces
  /// by id.
  private static func routeLate(_ late: E2eeLateContent) {
    var message: [String: Any] = ["data": late.copy.metadata, "source": late.source, "update": true]
    if let title = late.copy.title { message["title"] = title }
    if let body = late.copy.body { message["body"] = body }
    // I4: the retry entry kept the host's `identity`, so the late update matches the message JS holds.
    if let identity = late.identity { message["identity"] = identity }
    if late.tapped {
      // A tapped hint retried later (H19): the retry at launch runs before JS has a listener, and the entry is removed
      // once handled, so a plain post would lose it for good. Same hand-off as the tap's own fetch (OTP included).
      SinchPushTappedContent.deliver(message: message, data: late.copy.metadata, generation: late.generation) {
        SinchPushSocketFacade.shared.emitOtpHint(userInfo: $0)
      }
      return
    }
    if routeOtp(late.copy.metadata) { return }
    NotificationCenter.default.post(
      name: Notification.Name("SinchPushMessageNotification"), object: nil, userInfo: message)
  }
}
