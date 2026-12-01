//  E2eeHpke.swift — HPKE suite 1 (CONTRACT E4) on CryptoKit, and the low-order `enc` deny list (F2).
//
//  Suite 1: RFC 9180 base mode, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, ChaCha20-Poly1305, one-shot
//  open with sequence number 0. CryptoKit's `HPKE` is the only implementation: **iOS 17 / macOS 14**.
//  A device below iOS 17 registers no key (M9), so there is no fallback implementation here and none
//  is to be added (F6: no hand-written HPKE anywhere). The info is passed to CryptoKit as `info` and
//  the authenticating data stays empty, exactly what E6 needs (the header is bound through `info`).

import CryptoKit
import Foundation

/// The 7 X25519 u-coordinates a sender must never use as `enc` (F2): `0`, `1` (order 4), the two
/// order-8 points, `p-1`, `p`, `p+1`. The vector file lists the same points in `low_order_points` and
/// the tests compare this list with it at test time.
///
/// The check masks bit 255 first, as RFC 7748 requires of an X25519 implementation, so an encoding
/// that differs from a listed point only in that bit is denied too. An honest `enc` is a canonical
/// point below p, so it can never match.
enum E2eeLowOrder {
  static let points: [[UInt8]] = [
    hex("0000000000000000000000000000000000000000000000000000000000000000"),
    hex("0100000000000000000000000000000000000000000000000000000000000000"),
    hex("e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800"),
    hex("5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157"),
    hex("ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"),
    hex("edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"),
    hex("eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"),
  ]

  static func isLowOrder(_ enc: [UInt8]) -> Bool {
    guard enc.count == 32 else { return false }
    var masked = enc
    masked[31] &= 0x7F
    return points.contains(masked)
  }

  private static func hex(_ string: String) -> [UInt8] {
    var out = [UInt8]()
    var index = string.startIndex
    while index < string.endIndex {
      let next = string.index(index, offsetBy: 2)
      out.append(UInt8(string[index..<next], radix: 16)!)
      index = next
    }
    return out
  }
}

@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
enum E2eeHpke {
  private static let ciphersuite = HPKE.Ciphersuite(
    kem: .Curve25519_HKDF_SHA256,
    kdf: .HKDF_SHA256,
    aead: .chaChaPoly
  )

  /// The 32-byte X25519 public key of a raw 32-byte private key.
  static func publicKey(privateKey: [UInt8]) throws -> [UInt8] {
    let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(privateKey))
    return Array(key.publicKey.rawRepresentation)
  }

  /// `SHA-256(public_key)[0:8]` (E5).
  static func kid(publicKey: [UInt8]) -> [UInt8] {
    Array(SHA256.hash(data: Data(publicKey)).prefix(E2eeEnvelope.kidLength))
  }

  static func generatePrivateKey() -> [UInt8] {
    Array(Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
  }

  /// Opens one envelope: `enc` and `ciphertext` (ct || tag) under `info` with an empty AAD.
  ///
  /// The deny list is checked first (F2): CryptoKit is not assumed to refuse a low-order point, and
  /// the vector rows forge a `ct` that opens under the all-zero shared secret, so the check is ours.
  ///
  /// - Throws: `E2eeError(.decryptFailed)` for every failure: a low-order `enc`, a wrong key, wrong
  ///   `info`, a damaged `enc`, a bad tag.
  static func open(privateKey: [UInt8], enc: [UInt8], ciphertext: [UInt8], info: [UInt8]) throws -> [UInt8] {
    guard !E2eeLowOrder.isLowOrder(enc) else { throw E2eeError(.decryptFailed) }
    do {
      let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(privateKey))
      var recipient = try HPKE.Recipient(
        privateKey: key,
        ciphersuite: ciphersuite,
        info: Data(info),
        encapsulatedKey: Data(enc)
      )
      return Array(try recipient.open(Data(ciphertext)))
    } catch {
      // Whatever CryptoKit says, the verdict is one code; the cause could name key material.
      throw E2eeError(.decryptFailed)
    }
  }

  /// Seals one message the way the sealer does (test tooling and the round-trip test; never called by
  /// the SDK): a fresh ephemeral key, empty AAD, sequence number 0.
  static func seal(publicKey: [UInt8], plaintext: [UInt8], info: [UInt8]) throws -> (enc: [UInt8], ciphertext: [UInt8]) {
    let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(publicKey))
    var sender = try HPKE.Sender(recipientKey: key, ciphersuite: ciphersuite, info: Data(info))
    let ciphertext = try sender.seal(Data(plaintext))
    return (Array(sender.encapsulatedKey), Array(ciphertext))
  }
}
