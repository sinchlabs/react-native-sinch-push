//  E2eeEnvelope.swift — the envelope of CONTRACT E5 and the HPKE `info` of E6.
//
//  Foundation only: this file compiles into the app pod and into the Notification Service
//  Extension pod, on every OS the pods declare. Nothing here touches CryptoKit.

import Foundation

/// The failure codes of CONTRACT E17 (an open set, lowercase) plus `fetch_failed`.
///
/// The raw value goes into `FAILED` reasons as `e2ee:<code>`, into logs and metrics, and nowhere
/// else: a failure never carries key, plaintext, envelope or token text.
enum E2eeCode: String {
  case badEnvelope = "bad_envelope"
  case unsupportedVersion = "unsupported_version"
  case unknownKid = "unknown_kid"
  case noKey = "no_key"
  case decryptFailed = "decrypt_failed"
  case malformedContent = "malformed_content"
  case stale = "stale"
  case fetchFailed = "fetch_failed"
}

/// A failed open. It prints as its code and nothing else, so an error that reaches a logger cannot
/// leak what it was opening.
///
/// `transient` is set when the cause is "the key store cannot be read right now" (before first
/// unlock): the fallback text stays, but that is no evidence that the server seals to a key this
/// device lacks, so it must not arm the re-subscribe (E17).
struct E2eeError: Error, Equatable, CustomStringConvertible {
  let code: E2eeCode
  let transient: Bool

  init(_ code: E2eeCode, transient: Bool = false) {
    self.code = code
    self.transient = transient
  }

  var description: String { code.rawValue }
}

/// base64url, RFC 4648 section 5, no padding (the E5 text form).
enum E2eeBase64Url {
  private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
  private static let reverse: [Int8] = {
    var table = [Int8](repeating: -1, count: 256)
    for (index, byte) in alphabet.enumerated() { table[Int(byte)] = Int8(index) }
    return table
  }()

  static func encode(_ bytes: [UInt8]) -> String {
    var out = [UInt8]()
    out.reserveCapacity((bytes.count * 4 + 2) / 3)
    var index = 0
    while index + 2 < bytes.count {
      let n = Int(bytes[index]) << 16 | Int(bytes[index + 1]) << 8 | Int(bytes[index + 2])
      out.append(alphabet[n >> 18 & 63])
      out.append(alphabet[n >> 12 & 63])
      out.append(alphabet[n >> 6 & 63])
      out.append(alphabet[n & 63])
      index += 3
    }
    switch bytes.count - index {
    case 1:
      let n = Int(bytes[index]) << 16
      out.append(alphabet[n >> 18 & 63])
      out.append(alphabet[n >> 12 & 63])
    case 2:
      let n = Int(bytes[index]) << 16 | Int(bytes[index + 1]) << 8
      out.append(alphabet[n >> 18 & 63])
      out.append(alphabet[n >> 12 & 63])
      out.append(alphabet[n >> 6 & 63])
    default:
      break
    }
    return String(decoding: out, as: UTF8.self)
  }

  /// The bytes of `text`, or `nil` for anything E5 rejects: a character outside the alphabet
  /// (padding `=`, whitespace, `+`, `/` and every non-ASCII character included) or a length that is
  /// 1 mod 4. Trailing bits are not checked (M5: the AEAD covers the bytes). Empty text decodes to no
  /// bytes; the envelope parser rejects that.
  static func decode(_ text: String) -> [UInt8]? {
    let input = Array(text.utf8)
    if input.count % 4 == 1 { return nil }
    var out = [UInt8]()
    out.reserveCapacity(input.count * 3 / 4)
    var accumulator = 0
    var bits = 0
    for byte in input {
      let value = reverse[Int(byte)]
      if value < 0 { return nil }
      accumulator = accumulator << 6 | Int(value)
      bits += 6
      if bits >= 8 {
        bits -= 8
        out.append(UInt8(truncatingIfNeeded: accumulator >> bits))
        accumulator &= (1 << bits) - 1
      }
    }
    return out
  }
}

/// The binary envelope of CONTRACT E5: `ver(1) suite(1) kid(8) lp8(sid) enc(32) ct(m+16)`.
/// The header is everything up to the end of `sid`, and is what HPKE `info` binds (E6).
struct E2eeEnvelope {
  static let version: UInt8 = 1
  static let suite: UInt8 = 1
  static let kidLength = 8
  static let encLength = 32
  static let tagLength = 16
  static let maxSidLength = 64

  /// `ver, suite, kid, lp8(sid)` exactly as read.
  let header: [UInt8]
  let kid: [UInt8]
  let sid: String
  let enc: [UInt8]
  /// AEAD ciphertext followed by its 16-byte tag.
  let ciphertext: [UInt8]

  var kidText: String { E2eeBase64Url.encode(kid) }

  /// The largest binary envelope: `ver suite kid` (10) + `lp8` (1) + a 64-byte `sid` + `enc` (32) + a
  /// 32 768-byte plaintext + the tag (16) = 32 891 (H5, H6). More is `bad_envelope`, before any parsing.
  static let maxBinaryLength = 2 + kidLength + 1 + maxSidLength + encLength + 32_768 + tagLength

  /// The text form of `maxBinaryLength` bytes: 4 characters per 3 bytes, a partial group as 2 or 3.
  static let maxTextLength = (maxBinaryLength * 4 + 2) / 3

  /// Steps 1-4 of the opener (E17): text, `ver`, `suite`, length / `sid`.
  static func parse(_ text: String) throws -> E2eeEnvelope {
    // 1 text: alphabet, not empty, length not 1 mod 4 (decode), at least 2 decoded bytes (F3). A text
    // longer than the largest envelope is refused before it is decoded (H6).
    guard text.utf8.count <= maxTextLength, let bytes = E2eeBase64Url.decode(text) else {
      throw E2eeError(.badEnvelope)
    }
    return try parse(bytes: bytes)
  }

  /// The same steps for an envelope that is already bytes (a fetched one). More than `maxBinaryLength`
  /// is `bad_envelope` before anything is read (H6).
  static func parse(bytes: [UInt8]) throws -> E2eeEnvelope {
    guard bytes.count <= maxBinaryLength, bytes.count >= 2 else { throw E2eeError(.badEnvelope) }
    // 2 ver, 3 suite.
    guard bytes[0] == version else { throw E2eeError(.unsupportedVersion) }
    guard bytes[1] == suite else { throw E2eeError(.unsupportedVersion) }
    // 4 length / sid.
    let sidLengthOffset = 2 + kidLength
    guard bytes.count > sidLengthOffset else { throw E2eeError(.badEnvelope) }
    let sidLength = Int(bytes[sidLengthOffset])
    guard sidLength >= 1, sidLength <= maxSidLength else { throw E2eeError(.badEnvelope) }
    let headerEnd = sidLengthOffset + 1 + sidLength
    guard bytes.count >= headerEnd + encLength + tagLength else { throw E2eeError(.badEnvelope) }
    let sidBytes = bytes[(sidLengthOffset + 1)..<headerEnd]
    guard sidBytes.allSatisfy(isSidByte) else { throw E2eeError(.badEnvelope) }
    return E2eeEnvelope(
      header: Array(bytes[0..<headerEnd]),
      kid: Array(bytes[2..<(2 + kidLength)]),
      sid: String(decoding: sidBytes, as: UTF8.self),
      enc: Array(bytes[headerEnd..<(headerEnd + encLength)]),
      ciphertext: Array(bytes[(headerEnd + encLength)...])
    )
  }

  /// `[A-Za-z0-9_.~-]`, the `sid` alphabet of E5.
  private static func isSidByte(_ byte: UInt8) -> Bool {
    switch byte {
    case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x5F, 0x2E, 0x7E, 0x2D: return true
    default: return false
    }
  }
}

/// The HPKE `info` of CONTRACT E6.
enum E2eeInfo {
  private static let prefix = Array("sinch.push.e2ee.v1".utf8)

  /// `"sinch.push.e2ee.v1" || 0x00 || lp16(app_id) || lp16(installation_id) || header`.
  ///
  /// Built from the receiver's own stored ids and the header bytes read from the envelope, never
  /// from the push, and never normalised (an upper-case installation id stays upper case).
  static func build(appId: String, installationId: String, header: [UInt8]) -> [UInt8] {
    let app = Array(appId.utf8)
    let installation = Array(installationId.utf8)
    var out = prefix
    out.append(0)
    out.append(UInt8(truncatingIfNeeded: app.count >> 8))
    out.append(UInt8(truncatingIfNeeded: app.count))
    out.append(contentsOf: app)
    out.append(UInt8(truncatingIfNeeded: installation.count >> 8))
    out.append(UInt8(truncatingIfNeeded: installation.count))
    out.append(contentsOf: installation)
    out.append(contentsOf: header)
    return out
  }
}
