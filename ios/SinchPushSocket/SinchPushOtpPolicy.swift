//  SinchPushOtpPolicy.swift — what native knows about an OTP push (a hint, nothing more).
//
//  An OTP push or relay message is only a hint: `sinch.push.kind = otp` plus
//  `sinch.push.message_id`. JS fetches the request from the server and answers it there, so native
//  reads no other key (no mode, code, template or expiry). The small pure decisions the ObjC glue
//  in `SinchPush.mm` needs live here, so `swift test` covers them.

import Foundation

@objc(SinchPushOtpPolicy)
public final class SinchPushOtpPolicy: NSObject {
  static let kindKey = "sinch.push.kind"
  static let kindValue = "otp"
  static let messageIdKey = "sinch.push.message_id"
  static let subscriberIdKey = "sinch.push.subscriber_id"
  static let ownerKey = "owner"
  static let ownerValue = "sinch"

  /// Whether `userInfo` is an OTP payload (`sinch.push.kind` = `otp`), with or without a message id.
  /// The one check every iOS path uses to keep such a payload out of the generic JS events and the
  /// previous delegate. Reads no other key.
  @objc public static func isOtpPayload(_ userInfo: NSDictionary) -> Bool {
    isOtp(userInfo as? [AnyHashable: Any] ?? [:])
  }

  static func isOtp(_ data: [AnyHashable: Any]) -> Bool {
    (data[kindKey] as? String) == kindValue
  }

  /// The full P1 envelope (S6): `owner` = `sinch`, a non-empty `sinch.push.subscriber_id`,
  /// `sinch.push.kind` = `otp` and a non-empty `sinch.push.message_id`. Only such a message gets OTP
  /// presentation, dedupe, banner suppression or delivery reporting; any other `kind=otp` message is
  /// at most a hint (when it has a message id).
  @objc public static func isVerifiedOtp(_ userInfo: NSDictionary) -> Bool {
    isVerifiedOtp(userInfo as? [AnyHashable: Any] ?? [:])
  }

  static func isVerifiedOtp(_ data: [AnyHashable: Any]) -> Bool {
    guard (data[ownerKey] as? String) == ownerValue,
      let subscriber = data[subscriberIdKey] as? String, !subscriber.isEmpty
    else { return false }
    return messageId(of: data) != nil
  }

  /// The hint's message id: only for an OTP payload, and only when it is a non-empty string.
  @objc(messageIdOf:)
  public static func messageId(of userInfo: NSDictionary) -> String? {
    messageId(of: userInfo as? [AnyHashable: Any] ?? [:])
  }

  static func messageId(of data: [AnyHashable: Any]) -> String? {
    guard isOtp(data), let id = data[messageIdKey] as? String, !id.isEmpty else { return nil }
    return id
  }

  /// The launch delegate (before the module takes over): whether a foreground notification goes to
  /// the previous delegate. An OTP payload never does (S2); with no previous delegate the system's
  /// own foreground behaviour stands, which is to present nothing (M2).
  @objc public static func launchDelegateForwards(
    _ userInfo: NSDictionary, hasPreviousDelegate: Bool
  ) -> Bool {
    hasPreviousDelegate && !isOtpPayload(userInfo)
  }

  /// Identifiers of the notifications to remove once a request is answered (D18): those whose payload
  /// `sinch.push.message_id` is `messageId`. Each item is `["identifier": String, "userInfo": [AnyHashable: Any]]`.
  @objc public static func identifiersToRemove(
    messageId: String, notifications: [NSDictionary]
  ) -> [String] {
    guard !messageId.isEmpty else { return [] }
    return notifications.compactMap { item in
      guard let identifier = item["identifier"] as? String,
        let userInfo = item["userInfo"] as? [AnyHashable: Any],
        (userInfo[messageIdKey] as? String) == messageId
      else { return nil }
      return identifier
    }
  }
}

/// S7: the one handoff of an OTP notification tap to JS. Under one lock a tap is either emitted to
/// JS's OTP hint listener (ready) or kept for it (one slot), so no tap falls between an emit attempt
/// and the ready signal. JS's `consumeLaunchOtpHint` is that signal: it takes the slot once. A reload
/// makes JS not ready again.
@objc(SinchPushLaunchOtpHint)
public final class SinchPushLaunchOtpHint: NSObject {
  @objc public static let shared = SinchPushLaunchOtpHint()

  private let lock = NSLock()
  struct Pending {
    let messageId: String
    let generation: String?
  }
  private var pending: Pending?
  private var ready = false

  /// A default-action OTP tap: `emit` runs (under the lock) when JS's listener is ready, else the
  /// id is kept for `consume`.
  @objc public func handOff(_ messageId: String, emit: () -> Void) {
    handOff(messageId, generation: nil, emit: emit)
  }

  func handOff(_ messageId: String, generation: String?, emit: () -> Void) {
    lock.lock()
    defer { lock.unlock() }
    if ready {
      emit()
    } else if !messageId.isEmpty {
      pending = Pending(messageId: messageId, generation: generation)
    }
  }

  /// JS's OTP hint listener is ready: the kept tap id, once.
  @objc public func consume() -> String? { takePending()?.messageId }

  func takePending() -> Pending? {
    lock.lock()
    defer { lock.unlock() }
    ready = true
    let id = pending
    pending = nil
    return id
  }

  /// The ready signal as the module takes it: completed on the main queue, so after the module's
  /// main-queue setup queued in its `init` (which installs the socket facade's event delegate). Until
  /// then a tap is still kept, never emitted to nobody (S7).
  @objc public func consumeAfterMainQueueSetup(_ completion: @escaping (String?) -> Void) {
    DispatchQueue.main.async { completion(self.consume()) }
  }

  func retire(_ generations: Set<String>) {
    lock.lock()
    defer { lock.unlock() }
    if let generation = pending?.generation, generations.contains(generation) { pending = nil }
  }

  /// The JS that was ready is gone (the bridge is invalidated).
  @objc public func jsGone() {
    lock.lock()
    defer { lock.unlock() }
    ready = false
  }
}
