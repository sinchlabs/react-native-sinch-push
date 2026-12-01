//  E2eeSealedContent.swift — the strict `SealedContent` decoder (CONTRACT E7, M5, F1).
//
//  Hand-written because the extension pod has no SwiftProtobuf (`ReportWire.swift`) and because every
//  platform must agree on what is malformed. This decoder is the only hand-written parser of
//  untrusted bytes in the E2EE path.
//
//      message SealedContent {
//        string title = 1; string body = 2; string image_url = 3;
//        map<string, string> metadata = 4; int64 sealed_at_unix_seconds = 5;
//      }
//
//  `malformed_content` (the only failure here): a string that is not valid UTF-8 (fields 1-3, map keys,
//  map values); field 1, 2, 3 or 5 occurring twice; a field with the wrong wire type; wire types 3 and 4
//  (groups) anywhere, and the never-valid 6 and 7; a length that runs past the end; a varint that does
//  not end or runs past 10 bytes; field number 0.
//
//  Not malformed (F1): unknown fields with wire types 0, 1, 2 and 5 are skipped, inside a map entry too;
//  a map entry with no key or no value decodes the missing part as "" (proto3); a duplicate map key is
//  last-wins.
//
//  Also malformed (decision round 5): a field number above 2^29 - 1 (H4), a plaintext above 32 768 bytes (H5).
//  A leading BOM in a string is valid UTF-8 and is kept (H7: Go `utf8.Valid`).
//
//  Accepted difference (N5): a Swift `String` key compares by canonical equivalence, so two metadata keys
//  that differ only in Unicode normalisation (`é` as U+00E9 and as `e` + U+0301) are one key here (last wins)
//  and two on Android. The merge is by name into a string map, so the effect is one entry fewer.

import Foundation

/// The plaintext of an envelope. Empty strings mean "absent": an empty `title` or `body` keeps the
/// fallback text for that field (K34), an empty `imageUrl` means no image, and a missing
/// `sealedAtUnixSeconds` is 0, which is stale (E17 step 8).
///
/// It is plaintext: it prints as a fixed label with no field (S4), so it cannot reach a log by
/// `print`, interpolation, `String(describing:)` or `String(reflecting:)`.
struct E2eeSealedContent: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
  var title: String
  var body: String
  var imageUrl: String
  var metadata: [String: String]
  var sealedAtUnixSeconds: Int64

  var description: String { "E2eeSealedContent(<redacted>)" }
  var debugDescription: String { description }
}

private func malformed() -> E2eeError { E2eeError(.malformedContent) }

private let wireVarint = 0
private let wireFixed64 = 1
private let wireLength = 2
private let wireFixed32 = 5

/// The protobuf limit on a field number, 2^29 - 1 (H4); a larger one is malformed, not skipped.
private let maxFieldNumber: UInt64 = 0x1FFF_FFFF

enum E2eeSealedContentReader {
  /// The largest plaintext a sealer may produce (E7, H5); anything longer is malformed, checked first.
  static let maxPlaintextBytes = 32_768

  static func read(_ bytes: [UInt8]) throws -> E2eeSealedContent {
    guard bytes.count <= maxPlaintextBytes else { throw malformed() }  // H5
    var reader = Cursor(bytes: bytes, position: 0, end: bytes.count)
    var title: String?
    var body: String?
    var imageUrl: String?
    var sealedAt: Int64?
    var metadata: [String: String] = [:]
    while reader.hasRemaining {
      let tag = try reader.varint()
      let field = tag >> 3
      let wireType = Int(tag & 7)
      guard field != 0, field <= maxFieldNumber else { throw malformed() }
      switch field {
      case 1:
        try requireWire(wireType, wireLength)
        guard title == nil else { throw malformed() }
        title = try reader.string()
      case 2:
        try requireWire(wireType, wireLength)
        guard body == nil else { throw malformed() }
        body = try reader.string()
      case 3:
        try requireWire(wireType, wireLength)
        guard imageUrl == nil else { throw malformed() }
        imageUrl = try reader.string()
      case 4:
        try requireWire(wireType, wireLength)
        var entry = try reader.lengthDelimited()
        let (key, value) = try readEntry(&entry)
        metadata[key] = value  // last wins (F1)
      case 5:
        try requireWire(wireType, wireVarint)
        guard sealedAt == nil else { throw malformed() }
        sealedAt = Int64(bitPattern: try reader.varint())
      default:
        try reader.skip(wireType)
      }
    }
    return E2eeSealedContent(
      title: title ?? "",
      body: body ?? "",
      imageUrl: imageUrl ?? "",
      metadata: metadata,
      sealedAtUnixSeconds: sealedAt ?? 0
    )
  }

  /// One map entry: key = 1, value = 2, both strings; a missing one is "".
  private static func readEntry(_ entry: inout Cursor) throws -> (String, String) {
    var key = ""
    var value = ""
    while entry.hasRemaining {
      let tag = try entry.varint()
      let field = tag >> 3
      let wireType = Int(tag & 7)
      guard field != 0, field <= maxFieldNumber else { throw malformed() }
      switch field {
      case 1:
        try requireWire(wireType, wireLength)
        key = try entry.string()
      case 2:
        try requireWire(wireType, wireLength)
        value = try entry.string()
      default:
        try entry.skip(wireType)
      }
    }
    return (key, value)
  }

  private static func requireWire(_ actual: Int, _ expected: Int) throws {
    if actual != expected { throw malformed() }
  }

  /// A bounds-checked window over `bytes`. Every overrun is `malformed_content`.
  private struct Cursor {
    let bytes: [UInt8]
    var position: Int
    let end: Int

    var hasRemaining: Bool { position < end }

    /// A varint of at most 10 bytes, as an unsigned 64-bit value.
    mutating func varint() throws -> UInt64 {
      var result: UInt64 = 0
      var shift: UInt64 = 0
      while shift < 70 {
        guard position < end else { throw malformed() }
        let byte = bytes[position]
        position += 1
        // The tenth byte may carry only the top bit of a 64-bit value.
        if shift == 63 && (byte & 0x7E) != 0 { throw malformed() }
        result |= UInt64(byte & 0x7F) << shift
        if byte & 0x80 == 0 { return result }
        shift += 7
      }
      throw malformed()
    }

    /// A length prefix followed by that many bytes, as a sub-window.
    mutating func lengthDelimited() throws -> Cursor {
      let length = try varint()
      guard length <= UInt64(end - position) else { throw malformed() }
      let window = Cursor(bytes: bytes, position: position, end: position + Int(length))
      position += Int(length)
      return window
    }

    mutating func string() throws -> String {
      let window = try lengthDelimited()
      return try decodeStrictUtf8(bytes, from: window.position, to: window.end)
    }

    /// Skips a field of an unknown number; groups and reserved wire types are malformed.
    mutating func skip(_ wireType: Int) throws {
      switch wireType {
      case wireVarint: _ = try varint()
      case wireFixed64: try advance(8)
      case wireLength: _ = try lengthDelimited()
      case wireFixed32: try advance(4)
      default: throw malformed()  // 3 and 4 are groups, 6 and 7 do not exist
      }
    }

    private mutating func advance(_ count: Int) throws {
      guard count <= end - position else { throw malformed() }
      position += count
    }
  }

  /// UTF-8 as RFC 3629 defines it: shortest form only, no surrogates (U+D800..U+DFFF), nothing above
  /// U+10FFFF. Hand-written so the verdict does not depend on a platform decoder (which would repair
  /// instead of refusing).
  static func decodeStrictUtf8(_ bytes: [UInt8], from: Int, to: Int) throws -> String {
    var index = from
    while index < to {
      let b0 = Int(bytes[index])
      let extra: Int
      switch b0 {
      case 0..<0x80:
        index += 1
        continue
      case 0xC2...0xDF: extra = 1
      case 0xE0...0xEF: extra = 2
      case 0xF0...0xF4: extra = 3
      default: throw malformed()  // a continuation byte, C0, C1, F5...FF
      }
      guard index + extra < to else { throw malformed() }  // the sequence runs past the string
      let b1 = Int(bytes[index + 1])
      let lower = b0 == 0xE0 ? 0xA0 : (b0 == 0xF0 ? 0x90 : 0x80)
      let upper = b0 == 0xED ? 0x9F : (b0 == 0xF4 ? 0x8F : 0xBF)
      guard b1 >= lower, b1 <= upper else { throw malformed() }
      if extra >= 2 {
        for k in 2...extra {
          let b = Int(bytes[index + k])
          guard b >= 0x80, b <= 0xBF else { throw malformed() }
        }
      }
      index += extra + 1
    }
    // `String(decoding:as:)` keeps a leading BOM (U+FEFF); `String(bytes:encoding: .utf8)` would strip it (H7).
    // The round trip proves nothing was repaired or dropped on the way.
    let text = String(decoding: bytes[from..<to], as: UTF8.self)
    guard text.utf8.elementsEqual(bytes[from..<to]) else { throw malformed() }
    return text
  }
}
