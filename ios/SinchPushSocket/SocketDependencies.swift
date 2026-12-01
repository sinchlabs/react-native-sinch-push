//  SocketDependencies.swift — the seams the client is tested through (RN-032).
//
//  A handful of protocols, no concrete behaviour: time, randomness, the
//  WebSocket, the app lifecycle, notifications and where state lives.
//  Everything the state machine does that is not protocol logic goes through
//  one of them, which is what lets the conformance suite in
//  ios/SinchPushSocketTests drive a whole connection lifecycle — including a
//  1000-sample backoff distribution and a restart with a persisted outbox —
//  with no clock, no network and no UserDefaults.
//
//  Foundation only, and that is a constraint rather than a preference: this file
//  is compiled by CocoaPods in a host app *and* by `swift test` on macOS. See
//  `SystemDependencies.swift` for the live implementations and `iOS/` for the
//  ones that need UIKit, Security or UserNotifications.

import Foundation

// MARK: - Time

/// A cancellable one-shot timer.
protocol ScheduledTask: AnyObject {
  func cancel()
}

/// Serialises work onto one execution context and provides time.
///
/// ``perform(_:)`` is not decoration. Every entry point into
/// ``SocketClient`` — a transport callback, a poll tick, a reconnect, a
/// lifecycle notification — is routed through it, so the client's mutable state
/// is only ever touched from one place and a reconnect scheduled from inside a
/// frame handler can never interleave with a frame handler. The live
/// implementation is a serial `DispatchQueue`; the test implementation runs the
/// work inline, which makes every assertion in the suite deterministic.
protocol Scheduler: AnyObject {
  /// Wall-clock milliseconds since the Unix epoch. Used for
  /// `reported_at_unix_millis` (SB-15, so this must stay an integer) and for
  /// `rate_limited` deferral deadlines.
  func nowMs() -> Int64

  /// Run `work` on the scheduler's context, immediately if already there.
  func perform(_ work: @escaping () -> Void)

  /// Run `work` once after `delayMs`. `delayMs == 0` still goes through the
  /// scheduler rather than running inline, so "scheduled" and "running" stay
  /// distinguishable — which is exactly what SB-43 (no redial in the same tick
  /// after a shed) is about.
  func schedule(after delayMs: Int, _ work: @escaping () -> Void) -> ScheduledTask
}

// MARK: - Randomness

/// The only source of randomness the backoff uses.
///
/// SB-42 needs a *controllable* source: the distribution test needs 1000 real
/// samples, and the cap test needs the jitter pinned at its ceiling so a
/// scheduled delay can be observed to have *not* fired yet.
protocol RandomSource: AnyObject {
  /// A value in `[0, 1)`, matching `Math.random()` on which the reference
  /// formula was written.
  func nextUnitDouble() -> Double
}

// MARK: - Transport

/// Why a socket went away, as the transport sees it.
///
/// A `Close` protocol frame arrives *before* this on a relay-initiated close;
/// it is only the fallback for a socket that simply stopped.
struct SocketTransportClose {
  /// WebSocket close code. 1000 is a normal closure — the iOS background path
  /// uses it deliberately (SB-56).
  var code: Int
  var reason: String?
}

/// One WebSocket connection.
///
/// The protocol is a binary-message protocol (SB-01), so this exposes only
/// binary messages: a text frame is not part of it and the live transport drops
/// it rather than handing it over.
protocol SocketTransport: AnyObject {
  /// Open. Called once per attempt.
  func connect(to url: URL)

  /// Send one binary frame. Ignored when the socket is not open.
  func send(_ data: Data)

  /// Close with a code (SB-56 uses 1000 for "the app backgrounded").
  func close(code: Int, reason: String?)

  var isOpen: Bool { get }

  /// Cleared by the client before every ``close(code:reason:)`` so a replaced
  /// socket cannot deliver a second close (SB-51).
  var onOpen: (() -> Void)? { get set }
  var onBinary: ((Data) -> Void)? { get set }
  var onClose: ((SocketTransportClose) -> Void)? { get set }
}

/// Creates a socket per attempt.
///
/// A factory rather than a single injected socket because SB-47 (reconnect on
/// `STALE` with no timer at all) and SB-45 (escalate across denials) both need
/// a *new* socket at arbitrary points, and because a test asserting "no second
/// socket was created" has to be able to count them.
protocol SocketTransportFactory: AnyObject {
  func makeTransport() -> SocketTransport
}

// MARK: - Lifecycle

/// Foreground/background transitions.
///
/// SB-56: iOS is foreground-only. `didEnterBackground` closes with 1000, keeps
/// the config, cancels the backoff and flushes nothing; `willEnterForeground`
/// (and `didBecomeActive`) reconnects, and the reconnect's `HelloAck` then
/// produces the immediate `Poll` and outbox flush of SB-23.
///
/// The protocol is in the core so the client can be driven by a fake in tests;
/// the live implementation observes `UIApplication` and lives in `iOS/`.
protocol AppLifecycleObserving: AnyObject {
  var onBackground: (() -> Void)? { get set }
  var onForeground: (() -> Void)? { get set }
  func startObserving()
  func stopObserving()
}

// MARK: - Notifications

/// Posts the local notification for a socket message (RN-031, RN-019).
///
/// Injected because posting is the trigger for DISPLAYED (SB-30) and posting is
/// the one part of the display rule that cannot be exercised off-device: the
/// live implementation needs `UNUserNotificationCenter`.
protocol NotificationPresenting: AnyObject {
  /// Post a notification for `message`. The completion reports whether it was
  /// accepted; DISPLAYED is queued only on success, because a rejected post
  /// means nothing was shown.
  ///
  /// `alerting == false` is the silent post of the replay-burst rule (SB-63):
  /// the notification is still posted, with no sound and the quietest
  /// interruption level the platform has. The thread is the message's
  /// `trigger` when it has one, else ``kSinchPushNotificationThread``,
  /// whatever `alerting` says (see ``SocketNotificationStyle``).
  ///
  /// `replacing` is the system's own notification of the message (an APNs one,
  /// whose request identifier is a system UUID, or the message id when sinch-push
  /// sets the `apns-collapse-id`): the post then goes under THAT identifier, with
  /// its category and thread, so it replaces it in place, silently and marked
  /// (``kSinchPushReplacementMarkKey``). `nil` posts under the message id, as the
  /// socket's own notifications do.
  ///
  /// `swept` is the foreground sweep's replacement (H19): it also carries ``kSinchPushSweptMarkKey``, so a tap on it
  /// routes its content to JS. Only meaningful with `replacing`.
  func post(
    _ message: SocketMessageEvent,
    alerting: Bool,
    replacing: DeliveredNotification?,
    swept: Bool,
    completion: @escaping (Bool) -> Void)

  /// Whether the host app has registered an in-app handler, which is what
  /// `whenUnhandled` keys on (RN-031). Set from JS.
  var handlerRegistered: Bool { get set }
}

extension NotificationPresenting {
  func post(_ message: SocketMessageEvent, alerting: Bool, completion: @escaping (Bool) -> Void) {
    post(message, alerting: alerting, replacing: nil, swept: false, completion: completion)
  }

  func post(
    _ message: SocketMessageEvent, alerting: Bool, replacing: DeliveredNotification?,
    completion: @escaping (Bool) -> Void
  ) {
    post(message, alerting: alerting, replacing: replacing, swept: false, completion: completion)
  }
}

/// A notification in the notification centre, as far as the SDK needs to know it.
struct DeliveredNotification {
  var identifier: String
  var categoryIdentifier: String
  var threadIdentifier: String
  var userInfo: [AnyHashable: Any]

  /// The relay's own notification (`source == "socket"` in its `userInfo`). Anything else is an APNs copy, whatever its
  /// identifier is: with the `apns-collapse-id` it is the message id, the same as the relay's own.
  var isSocketPosted: Bool { PushMessageIdentity.isSocketOriginated(userInfo: userInfo) }

  init(
    identifier: String, categoryIdentifier: String = "", threadIdentifier: String = "",
    userInfo: [AnyHashable: Any] = [:]
  ) {
    self.identifier = identifier
    self.categoryIdentifier = categoryIdentifier
    self.threadIdentifier = threadIdentifier
    self.userInfo = userInfo
  }
}

/// The notification of a message already in the notification centre (RN-045,
/// SB-65).
///
/// A message APNs delivered while the app was in the background is on screen
/// but was never seen in-process, so the seen set does not know it. When the
/// socket later receives the same message it asks here before posting its own
/// copy, so a hit means the user already has it.
///
/// The request identifier is the message id for a notification the SDK posted
/// itself. The system's own APNs notification has the `apns-collapse-id` as its
/// identifier when sinch-push sets one (it does for installation subscribers: the
/// tracking id, which is the message id), else a system UUID, and carries the
/// message id in `userInfo["sinch.push.message_id"]` either way. So the lookup
/// finds the notification of a message by that key first, and by the request
/// identifier next, and ``DeliveredNotification/isSocketPosted`` says who posted
/// it: an identifier equal to the message id cannot tell the two apart.
///
/// A seam rather than a `UNUserNotificationCenter` call so the rule is
/// testable. The live implementation answers from
/// `getDeliveredNotifications`, on an arbitrary queue.
protocol DeliveredNotificationLookup: AnyObject {
  /// The delivered notification of `messageId`, `nil` when none is in the notification centre.
  func deliveredNotification(
    forMessageId messageId: String, completion: @escaping (DeliveredNotification?) -> Void)
}

extension DeliveredNotificationLookup {
  /// The rule of ``deliveredNotification(forMessageId:completion:)`` over a list of delivered notifications.
  static func notification(
    forMessageId messageId: String, among delivered: [DeliveredNotification]
  ) -> DeliveredNotification? {
    delivered.first { ($0.userInfo[kSinchPushMessageIdKey] as? String) == messageId }
      ?? delivered.first { $0.identifier == messageId }
  }
}

/// `userInfo` key of the message id on an APNs push from sinch-push.
let kSinchPushMessageIdKey = "sinch.push.message_id"

/// The `UNNotificationContent.threadIdentifier` a socket notification falls
/// back to when its message has no `trigger` (SB-63).
let kSinchPushNotificationThread = "sinchpush"

/// How a socket notification is styled (SB-63): the pure half of the
/// `UNNotificationContent` mapping, so it is testable without UserNotifications.
struct SocketNotificationStyle: Equatable {
  /// The message's `trigger` when present (non-empty), else
  /// ``kSinchPushNotificationThread``.
  let threadIdentifier: String
  /// `false` for the silent post of a replay burst.
  let playsSound: Bool
  /// `true` for the silent post: `.passive` interruption level where available.
  let passive: Bool

  init(alerting: Bool, trigger: String?) {
    if let trigger, !trigger.isEmpty {
      threadIdentifier = trigger
    } else {
      threadIdentifier = kSinchPushNotificationThread
    }
    playsSound = alerting
    passive = !alerting
  }
}

/// `userInfo` key of the silent replacement this SDK posts over an APNs notification in the tray. Posting one in the
/// foreground makes the system ask `willPresent` about it again: a non-remote request carrying the mark is answered with
/// the list only (no banner, no sound, no JS event, no host delegate). Private to the SDK.
let kSinchPushReplacementMarkKey = "sinch.push.e2ee.replacement"

/// `userInfo` key of a replacement the foreground sweep of the mode without an extension made (H19), besides
/// ``kSinchPushReplacementMarkKey``. Nothing was routed to JS when it was posted, so a tap on it routes its content, as a tap
/// on the fallback does. Private to the SDK.
let kSinchPushSweptMarkKey = "sinch.push.e2ee.swept"

/// The category id for socket notifications. `SinchPush.mm` and the Swift presenter must agree on it, and it is part of
/// the notification, so a dismiss action can be traced back to a pooled message.
let kSinchPushSocketNotificationCategory = "sinchpush.socket"

/// The `userInfo` keys a socket notification carries (RN-019).
enum SocketNotificationUserInfoKey {
  static let messageId = "messageId"
  static let sinchMessageId = "sinchMessageId"
  static let source = "source"
  static let socketSource = "socket"
}

extension PushMessageIdentity {
  /// The silent replacement this SDK posted itself (``kSinchPushReplacementMarkKey``), seen again by `willPresent`: a
  /// local notification only. A remote payload that carries the key is an ordinary push.
  static func isE2eeReplacement(userInfo: [AnyHashable: Any], isRemote: Bool) -> Bool {
    !isRemote && (userInfo[kSinchPushReplacementMarkKey] as? String) == "1"
  }

  /// A replacement the foreground sweep made (``kSinchPushSweptMarkKey``): a local notification only.
  static func isE2eeSwept(userInfo: [AnyHashable: Any], isRemote: Bool) -> Bool {
    !isRemote && (userInfo[kSinchPushSweptMarkKey] as? String) == "1"
  }

  /// The `userInfo` JS gets for a tap on a sweep replacement (R7): the private marks are out, and so is `aps.alert`. The
  /// replacement keeps the fallback's payload, and its `aps.alert` is the generic fallback text: next to the real title and
  /// body (the notification's own, passed apart) JS would otherwise read the fallback as the message's title or body.
  static func sweptTapUserInfo(_ userInfo: [AnyHashable: Any]) -> [AnyHashable: Any] {
    var cleaned = userInfo
    cleaned.removeValue(forKey: kSinchPushReplacementMarkKey)
    cleaned.removeValue(forKey: kSinchPushSweptMarkKey)
    if var aps = cleaned["aps"] as? [AnyHashable: Any] {
      aps.removeValue(forKey: "alert")
      cleaned["aps"] = aps
    }
    return cleaned
  }
}

/// What the notification of a socket message is, before it becomes a `UNNotificationRequest`: the pure half of the
/// presenter, so identifier, category, thread, `userInfo`, sound and interruption level are testable without
/// UserNotifications.
struct SocketNotificationSpec {
  var identifier: String
  var title: String?
  var body: String?
  var categoryIdentifier: String
  var threadIdentifier: String
  var userInfo: [AnyHashable: Any]
  var playsSound: Bool
  /// `.passive` where the platform has it.
  var passive: Bool

  /// - Parameters:
  ///   - replacing: the system's own APNs notification of the message: the spec then keeps its identifier,
  ///     category and thread and stays an APNs notification (no socket keys), with the sealed keys out, the content's
  ///     metadata on top and the replacement mark (``kSinchPushReplacementMarkKey``) set. `nil` is the socket's own
  ///     notification under the message id.
  ///   - swept: the replacement is the foreground sweep's (H19): it also carries ``kSinchPushSweptMarkKey``.
  init(for message: SocketMessageEvent, alerting: Bool, replacing: DeliveredNotification?, swept: Bool = false) {
    let style = SocketNotificationStyle(alerting: alerting, trigger: message.trigger)
    title = message.title
    body = message.body
    playsSound = style.playsSound
    passive = style.passive
    if let replacing {
      identifier = replacing.identifier
      categoryIdentifier = replacing.categoryIdentifier
      threadIdentifier = replacing.threadIdentifier.isEmpty ? style.threadIdentifier : replacing.threadIdentifier
      var info = replacing.userInfo.filter {
        guard let key = $0.key as? String else { return true }
        return !SocketMessageEvent.sealedKeys.contains(key)
          && key != SocketNotificationUserInfoKey.source && key != SocketNotificationUserInfoKey.messageId
          && key != SocketNotificationUserInfoKey.sinchMessageId
      }
      for (key, value) in message.metadata
      where key != SocketNotificationUserInfoKey.source && key != SocketNotificationUserInfoKey.messageId
        && key != SocketNotificationUserInfoKey.sinchMessageId
      {
        info[key] = value
      }
      info[kSinchPushReplacementMarkKey] = "1"
      if swept { info[kSinchPushSweptMarkKey] = "1" }
      userInfo = info
    } else {
      identifier = socketNotificationIdentifier(messageId: message.id)
      categoryIdentifier = kSinchPushSocketNotificationCategory
      threadIdentifier = style.threadIdentifier
      var info: [AnyHashable: Any] = message.metadata
      info[SocketNotificationUserInfoKey.messageId] = message.id
      info[SocketNotificationUserInfoKey.sinchMessageId] = message.sinchMessageId
      info[SocketNotificationUserInfoKey.source] = SocketNotificationUserInfoKey.socketSource
      userInfo = info
    }
  }
}

// MARK: - Persistence

/// Everything the client keeps across a restart.
///
/// Deliberately not one blob: SB-28 wants the seen set persisted so dedupe
/// survives a restart, SB-35 wants the outbox persisted because a report
/// refused with `rate_limited` is otherwise lost, and the auth token must not
/// land in a plist at all — it has its own store, ``AuthTokenStore``.
protocol SocketStateStore: AnyObject {
  // Seen set, oldest first — the order the LRU evicts in (SB-28).
  func loadSeenMessageIDs() -> [String]
  func saveSeenMessageIDs(_ ids: [String])

  // "id:statusNumber" keys already reported (SB-30).
  func loadReportedKeys() -> [String]
  func saveReportedKeys(_ keys: [String])

  // Newest *received* `message_id`, echoed in `Hello` (SB-29), and that
  // message's `enqueued_at_unix_millis` (0 = unknown), which is what keeps an
  // older replayed message from moving it back.
  func loadLastSeenMessageID() -> String
  func saveLastSeenMessageID(_ id: String)
  func loadLastSeenEnqueuedAtMs() -> Int64
  func saveLastSeenEnqueuedAtMs(_ ms: Int64)
  /// Both halves of the cursor in one call (SB-29).
  func saveLastSeen(id: String, enqueuedAtMs: Int64)

  // The outbox (SB-35).
  func loadOutbox() -> [PendingReport]
  func saveOutbox(_ reports: [PendingReport])

  // Provider-push reports waiting for JS to flush them.
  func loadReportOutbox() -> [ReportOutboxEntry]
  func saveReportOutbox(_ entries: [ReportOutboxEntry])

  // Messages surfaced to JS and recoverable after a background (RN-020).
  func loadPendingMessages() -> [SocketMessageEvent]
  func savePendingMessages(_ messages: [SocketMessageEvent])

  // Config for a relaunch, without the credential.
  func loadConfiguration() -> PersistedSocketConfiguration?
  func saveConfiguration(_ configuration: PersistedSocketConfiguration)
  func clearConfiguration()
}

extension SocketStateStore {
  /// Two `UserDefaults` writes are cheap and each is atomic; a store with a
  /// real transaction can override this.
  func saveLastSeen(id: String, enqueuedAtMs: Int64) {
    saveLastSeenMessageID(id)
    saveLastSeenEnqueuedAtMs(enqueuedAtMs)
  }
}

/// The credential. Split from ``SocketStateStore`` so the Keychain
/// implementation is the only thing that ever holds a JWT (SB-18).
protocol AuthTokenStore: AnyObject {
  func loadToken() -> String?
  func saveToken(_ token: String)
  func clearToken()
}

// MARK: - Logging

/// Where the client's diagnostics go.
///
/// SB-16 requires an unknown tag and a malformed envelope to be logged
/// *separately*, and SB-39 requires `AuthChallenge` to be logged at all, so
/// the log sink is part of the contract rather than a debug convenience.
protocol SocketLogger: AnyObject {
  func log(_ line: String)
}