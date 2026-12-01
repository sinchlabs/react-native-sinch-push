//  ReportModels.swift — the value types the report path shares between the app
//  and the Notification Service Extension.
//
//  This directory is compiled into BOTH pods (react-native-sinch-push and
//  SinchPushNotificationExtension), so it must stay Foundation-only: no React,
//  no UIKit, no UserNotifications, and only APIs that are extension-safe.

import Foundation

/// A report that has to reach the push API: a provider push's DELIVERED (300), or the type-700
/// `E2EE_DECRYPT_FAILED` of a sealed push this device could not open (CONTRACT E17, E24). An entry
/// written before E2EE has no type and reads as DELIVERED.
struct ReportEntry: Codable, Hashable, Sendable {
  var messageId: String
  var subscriberId: String
  /// Epoch milliseconds the push was seen at.
  var enqueuedAtMs: Int64
  /// The `PushEventType` to report: `ReportWire.deliveredEventType` or `ReportWire.e2eeDecryptFailedEventType`.
  var eventType: UInt64 = ReportWire.deliveredEventType

  init(
    messageId: String, subscriberId: String, enqueuedAtMs: Int64,
    eventType: UInt64 = ReportWire.deliveredEventType
  ) {
    self.messageId = messageId
    self.subscriberId = subscriberId
    self.enqueuedAtMs = enqueuedAtMs
    self.eventType = eventType
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    messageId = try c.decode(String.self, forKey: .messageId)
    subscriberId = try c.decode(String.self, forKey: .subscriberId)
    enqueuedAtMs = try c.decode(Int64.self, forKey: .enqueuedAtMs)
    eventType = try c.decodeIfPresent(UInt64.self, forKey: .eventType) ?? ReportWire.deliveredEventType
  }

  var key: ReportKey { ReportKey(messageId: messageId, subscriberId: subscriberId, eventType: eventType) }

  static func == (lhs: ReportEntry, rhs: ReportEntry) -> Bool { lhs.key == rhs.key }
  func hash(into hasher: inout Hasher) { hasher.combine(key) }
}

/// What a report names. The DELIVERED and the type-700 report of one message are two reports.
struct ReportKey: Codable, Hashable, Sendable {
  var messageId: String
  var subscriberId: String
  var eventType: UInt64 = ReportWire.deliveredEventType

  init(messageId: String, subscriberId: String, eventType: UInt64 = ReportWire.deliveredEventType) {
    self.messageId = messageId
    self.subscriberId = subscriberId
    self.eventType = eventType
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    messageId = try c.decode(String.self, forKey: .messageId)
    subscriberId = try c.decode(String.self, forKey: .subscriberId)
    eventType = try c.decodeIfPresent(UInt64.self, forKey: .eventType) ?? ReportWire.deliveredEventType
  }
}

/// How a Sinch push names its message (the same keys `PushMessageIdentity` reads in the app).
enum ProviderPush {
  static let messageIdKey = "sinch.push.message_id"
  static let subscriberIdKey = "sinch.push.subscriber_id"

  /// The report a push asks for: both keys, non-empty. Anything else is not a Sinch provider push.
  static func entry(from userInfo: [AnyHashable: Any], nowMs: Int64) -> ReportEntry? {
    guard let messageId = userInfo[messageIdKey] as? String, !messageId.isEmpty,
      let subscriberId = userInfo[subscriberIdKey] as? String, !subscriberId.isEmpty
    else { return nil }
    return ReportEntry(messageId: messageId, subscriberId: subscriberId, enqueuedAtMs: nowMs)
  }
}

/// The minimal credential the app mirrors for native / extension uploads.
/// Never carries the HMAC secret: only the JWT the push API already accepts.
struct SharedReportSession: Codable, Equatable, Sendable {
  var accessToken: String
  /// The push API base URL, e.g. `https://grpc.sinch-push.prod.sinch.com`.
  var reportBaseURL: String
  var userId: String
  var appId: String

  init(accessToken: String, reportBaseURL: String, userId: String = "", appId: String = "") {
    self.accessToken = accessToken
    self.reportBaseURL = reportBaseURL
    self.userId = userId
    self.appId = appId
  }

  /// `nil` unless both the token and the base URL are present strings.
  init?(dictionary: [AnyHashable: Any]) {
    guard let token = dictionary["accessToken"] as? String, !token.isEmpty,
      let base = dictionary["reportBaseURL"] as? String, !base.isEmpty
    else { return nil }
    self.init(
      accessToken: token, reportBaseURL: base,
      userId: dictionary["userId"] as? String ?? "",
      appId: dictionary["appId"] as? String ?? "")
  }

  /// A token whose `exp` has passed (or is about to) is not worth an upload: the
  /// push API would answer Unauthenticated. No `exp` claim: usable.
  func isUsable(nowMs: Int64, leewayMs: Int64 = 30_000) -> Bool {
    guard ReportWire.endpoint(baseURL: reportBaseURL) != nil else { return false }
    guard let expiresAtMs = JWTExpiry.expiresAtMs(accessToken) else { return true }
    return expiresAtMs - leewayMs > nowMs
  }
}

enum JWTExpiry {
  /// The `exp` claim in epoch milliseconds, or `nil` when the token has none / is not a JWT.
  static func expiresAtMs(_ token: String) -> Int64? {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    guard let data = Data(base64Encoded: base64),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let exp = (object["exp"] as? NSNumber)?.doubleValue
    else { return nil }
    return Int64(exp * 1000)
  }
}

func currentTimeMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
