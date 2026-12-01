//  E2eeLogRedaction.swift — the one redaction function (R3-10).
//
//  `sinch.push.enc`, `sinch.push.fetch` and `sinch.push.kid` (and the fetch token value) never reach a
//  logger, `callbacks.onLog` or an `NSLog` through a map, a string or an error text. Code that wants to
//  log a key id, a message id or a `sid` logs that value itself; this function is for everything that
//  might carry a payload.

import Foundation

enum E2eeLogRedaction {
  static let redacted = "<redacted>"

  /// A base64url run this long is an envelope, a token or a JWT, never an id (an id is <= 64).
  private static let longRunLength = 80

  private static let sensitiveKeys: Set<String> = [E2eeKeys.enc, E2eeKeys.fetch, E2eeKeys.kid]

  // The separator class holds a backslash (N6) so an escaped JSON string (`\"sinch.push.enc\":\"...\"`)
  // is covered too.
  private static let keyedValue = try! NSRegularExpression(
    pattern: #"(sinch\.push\.(?:enc|fetch|kid))(["'\\\s]*[:=]["'\\\s]*)([A-Za-z0-9_\-+/=.]+)"#)
  private static let longRun = try! NSRegularExpression(pattern: "[A-Za-z0-9_\\-]{\(longRunLength),}")

  /// The map with the value of every sensitive key replaced; the keys stay so a log shows what was present.
  /// Nested maps are walked too (N6), `[String: Any]` and `[String: String]` alike, and arrays of them.
  static func redact(_ map: [String: Any]) -> [String: Any] {
    var out = [String: Any]()
    for (key, value) in map { out[key] = sensitiveKeys.contains(key) ? redacted : redactNested(value) }
    return out
  }

  private static func redactNested(_ value: Any) -> Any {
    switch value {
    case let map as [String: Any]: return redact(map)
    case let map as [String: String]: return redact(map as [String: Any])
    case let list as [Any]: return list.map(redactNested)
    default: return value
    }
  }

  /// `text` with every `sinch.push.{enc,fetch,kid}` value, every literal in `secrets` (an envelope text
  /// or token the caller holds) and every long base64url run replaced.
  static func redact(_ text: String, secrets: [String] = []) -> String {
    var out = text
    for secret in secrets where !secret.isEmpty {
      out = out.replacingOccurrences(of: secret, with: redacted)
    }
    out = replace(keyedValue, in: out, template: "$1$2" + redacted)
    return replace(longRun, in: out, template: redacted)
  }

  /// An error as one loggable line: its type and its redacted description. Never the cause chain's values.
  static func redact(_ error: Error, secrets: [String] = []) -> String {
    let type = String(describing: Swift.type(of: error))
    // `String(describing:)` of an `E2eeError` is its code; of anything else it may carry a payload.
    return type + ": " + redact(String(describing: error), secrets: secrets)
  }

  private static func replace(_ regex: NSRegularExpression, in text: String, template: String) -> String {
    let range = NSRange(text.startIndex..., in: text)
    return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
  }
}
