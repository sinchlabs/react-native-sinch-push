//  E2eeKeys.swift — the visible data keys of CONTRACT E11 and the ones that must never come from sealed content.

import Foundation

/// The visible data keys of CONTRACT E11 the normaliser reads, and the ones it must never let through.
enum E2eeKeys {
  static let enc = "sinch.push.enc"
  static let fetch = "sinch.push.fetch"
  static let kid = "sinch.push.kid"
  static let sid = "sinch.push.sid"
  static let e2ee = "sinch.push.e2ee"
  /// Informational, set by the iOS NSE; never consulted, and a wire-supplied one is removed (S7).
  static let dec = "sinch.push.dec"
  static let messageId = "sinch.push.message_id"
  static let subscriberId = "sinch.push.subscriber_id"
  static let owner = "owner"

  /// Removed from every map that leaves native code (S8).
  static let fetchReference = "sinch.push.env.fetch_reference"
  static let deliveryGeneration = "sinch.push.env.delivery_generation"
  static let displayFields: Set<String> = ["title", "body", "imageUrl", "image_url"]
  static let stripped: Set<String> = [enc, fetch, kid, dec, fetchReference, deliveryGeneration, "sinch.push.otp.code"]

  static func isOtp(_ payload: [String: String]) -> Bool { payload["sinch.push.kind"] == "otp" }

  /// Never taken from `SealedContent.metadata`: reserved key names, the ids that must come from the
  /// visible push, and the visible text fields (H8: sealed metadata never overrides the visible
  /// `title`, `body` or `imageUrl`; the sealed ones travel as `SealedContent.title` etc.).
  static let notFromContent: Set<String> = [
    enc, fetch, kid, sid, e2ee, dec, messageId, subscriberId, owner, "title", "body", "imageUrl",
    // Merged into `userInfo` by the entry points: a sealed `aps` string would replace the APNs dictionary.
    "aps",
  ]

  /// The `sinch.push.env.` prefix is reserved for the SDK's own envelope keys (S3).
  static let reservedPrefix = "sinch.push.env."

  /// Whether a sealed metadata entry may be merged into the visible map.
  static func mergeable(_ key: String) -> Bool {
    !notFromContent.contains(key) && !key.hasPrefix(reservedPrefix)
  }
}
