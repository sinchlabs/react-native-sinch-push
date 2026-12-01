//  SocketNotificationPresenter.swift — the local notification for a socket
//  message, and the category that turns a dismissal into DISMISSED
//  (RN-019, SB-30).
//
//  Two things happen here that the client cannot do for itself:
//
//    * Posting reports DISPLAYED (SB-30). The completion handler is what makes
//      that honest: a request the notification centre refuses is not a
//      notification the user saw, so nothing is reported.
//    * `sinchpush.socket` is registered with
//      `UNNotificationCategoryOptionCustomDismissAction`, which is what delivers
//      `UNNotificationDismissActionIdentifier` when the user swipes the banner
//      away. That is the iOS equivalent of Android's `deleteIntent` (RN-013) and
//      it is the only way DISMISSED can be reported for a notification the app
//      never saw again.
//
//  The category is *merged* with whatever the host already registered rather
//  than replacing the set, and `willPresent` is answered for socket messages
//  only, so this does not change how a host's own APNs notifications behave.
//
//  `#if os(iOS)` throughout. `UserNotifications` *does* exist on macOS, with a
//  different (synchronous) category API, so `canImport` is not the right guard —
//  the file is iOS-only and its rules are exercised in the conformance suite
//  through the ``NotificationPresenting`` seam instead.

import Foundation

#if os(iOS)
import UserNotifications

/// Posts socket notifications and turns dismissal into DISMISSED.
final class SocketNotificationPresenter: NSObject, NotificationPresenting {
  var handlerRegistered: Bool = false

  /// Called for a dismissed socket notification (RN-019).
  var onDismissed: ((String) -> Void)?
  /// Called when a socket notification is opened (RN-019). The default action is
  /// the host's business — this only routes it, because only the dismiss action
  /// produces a report.
  var onOpened: ((String) -> Void)?

  private let center: UNUserNotificationCenter

  init(center: UNUserNotificationCenter = .current()) {
    self.center = center
    super.init()
  }

  // MARK: - Posting

  func post(
    _ message: SocketMessageEvent, alerting: Bool, replacing: DeliveredNotification?, swept: Bool,
    completion: @escaping (Bool) -> Void
  ) {
    registerCategory()
    let request = SocketNotificationPresenter.makeRequest(
      for: message, alerting: alerting, replacing: replacing, swept: swept)
    center.add(request) { error in
      let info = request.content.userInfo as NSDictionary
      if error == nil, SinchPushE2ee.isRetiredDelivery(info, isRemote: false) {
        if let generation = info[SocketMessageEvent.deliveryGenerationKey] as? String {
          SinchPushE2ee.removeRetiredNotifications([generation])
        }
        completion(false)
        return
      }
      // Only an accepted request counts as shown: DISPLAYED claims the user saw
      // something (SB-30), and a refused request shows nothing.
      completion(error == nil)
    }
  }

  /// The request of ``post(_:alerting:replacing:completion:)``: ``SocketNotificationSpec`` applied to a
  /// `UNMutableNotificationContent`. Exposed so the request an APNs replacement posts can be inspected.
  static func makeRequest(
    for message: SocketMessageEvent, alerting: Bool, replacing: DeliveredNotification?, swept: Bool = false
  ) -> UNNotificationRequest {
    let spec = SocketNotificationSpec(for: message, alerting: alerting, replacing: replacing, swept: swept)
    let content = UNMutableNotificationContent()
    // SB-36: an absent title is not an empty title. iOS renders the app name in
    // that case, which is what the Android background service does with the same
    // message, so the two transports agree.
    if let title = spec.title { content.title = title }
    if let body = spec.body { content.body = body }
    content.threadIdentifier = spec.threadIdentifier
    content.categoryIdentifier = spec.categoryIdentifier
    content.sound = spec.playsSound ? .default : nil
    if spec.passive, #available(iOS 15.0, *) {
      // `.passive` where the system has it, so it does not light the screen.
      content.interruptionLevel = .passive
    }
    content.userInfo = spec.userInfo
    return UNNotificationRequest(identifier: spec.identifier, content: content, trigger: nil)
  }

  // MARK: - Category

  /// Register `sinchpush.socket`, keeping every category the host already has.
  ///
  /// `getNotificationCategoriesWithCompletionHandler:` then `setNotificationCategories:`
  /// rather than a bare set, because a host that registered its own categories
  /// before this ran would otherwise find them all gone — a silent, app-wide
  /// regression from a push SDK.
  func registerCategory() {
    center.getNotificationCategories { [weak self] existing in
      guard let self else { return }
      let category = UNNotificationCategory(
        identifier: kSinchPushSocketNotificationCategory,
        actions: [],
        intentIdentifiers: [],
        // The whole point of the category: without this the system never calls
        // the response delegate for a swipe, and DISMISSED is unreportable.
        options: [.customDismissAction])
      var merged = existing.filter { $0.identifier != kSinchPushSocketNotificationCategory }
      merged.insert(category)
      self.center.setNotificationCategories(merged)
    }
  }

  // MARK: - Response handling

  /// RN-019: a dismiss action becomes DISMISSED (queued in the outbox when the
  /// socket is suspended), and the default action becomes an open.
  func handle(response: UNNotificationResponse) {
    let info = response.notification.request.content.userInfo
    let messageId = info[SocketNotificationUserInfoKey.messageId] as? String
    let source = info[SocketNotificationUserInfoKey.source] as? String
    guard source == SocketNotificationUserInfoKey.socketSource else {
      // Not ours: the host's own notification. Left alone on purpose — this
      // presenter is not the notification centre's delegate.
      return
    }
    switch response.actionIdentifier {
    case UNNotificationDismissActionIdentifier:
      guard let messageId else { return }
      onDismissed?(messageId)
    case UNNotificationDefaultActionIdentifier:
      guard let messageId else { return }
      onOpened?(messageId)
    default:
      break
    }
  }

  /// RN-031: show the banner for a socket notification while the app is in the
  /// foreground. Everything else is `[]`, so the host's own behaviour for its
  /// own notifications is untouched.
  func willPresent(options: UNNotificationPresentationOptions) -> UNNotificationPresentationOptions {
    if #available(iOS 14.0, *) {
      return [.banner, .list, .sound]
    }
    return [.alert, .sound]
  }
}

/// Finds the notification of a message in the notification centre from
/// `getDeliveredNotifications` (SB-65): by `sinch.push.message_id` in its
/// `userInfo` (the system's APNs notification, whose identifier is a UUID), else
/// by its request identifier (one the SDK posted).
final class SystemDeliveredNotificationLookup: DeliveredNotificationLookup {
  private let center: UNUserNotificationCenter

  init(center: UNUserNotificationCenter = .current()) {
    self.center = center
  }

  func deliveredNotification(
    forMessageId messageId: String, completion: @escaping (DeliveredNotification?) -> Void
  ) {
    center.getDeliveredNotifications { delivered in
      let notifications = delivered.map {
        DeliveredNotification(
          identifier: $0.request.identifier,
          categoryIdentifier: $0.request.content.categoryIdentifier,
          threadIdentifier: $0.request.content.threadIdentifier,
          userInfo: $0.request.content.userInfo)
      }
      completion(Self.notification(forMessageId: messageId, among: notifications))
    }
  }
}
#endif