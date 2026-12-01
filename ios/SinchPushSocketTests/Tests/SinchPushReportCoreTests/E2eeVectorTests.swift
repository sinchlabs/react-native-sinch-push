import CryptoKit
import Foundation
import XCTest

@testable import SinchPushReportCore

/// Every section of `vectors.v1.json` through the iOS opener (CryptoKit HPKE), the whole file (CONTRACT E25,
/// part 4 §2.7): keys and key ids, RFC 9180 A.2 itself (CryptoKit takes authenticating data), every `cases`
/// row to its exact content, every `negative` row to its exact code, the `info` bytes (header included) and
/// the empty AAD, the 7-point low-order deny list (F2), the proto edge and proto map rows through the
/// hand-written decoder, the budgets and the sealer-only rows.
///
/// CryptoKit HPKE needs macOS 14 / iOS 17; the SwiftPM harness stays `.macOS(.v12)`, so the suite is gated
/// and a host below macOS 14 skips it (every row is also gated by the opener itself: below iOS 17 an
/// envelope is `no_key`).
@available(iOS 17.0, macOS 14.0, *)
final class E2eeVectorTests: XCTestCase {

  private var now: Int64 { E2eeVectors.now }

  private func opener(holding names: [String], appId: String, installationId: String) -> TestOpener {
    let records = names.map { name -> E2eeKeyRecord in
      let key = E2eeVectors.key(name)
      return E2eeKeyRecord(
        kid: key.str("kid_text"), sk: key.str("sk_hex").hexBytes, state: .current, createdAtSeconds: 0,
        registeredAtSeconds: 0, appId: appId, installationId: installationId, userHash: "")
    }
    return TestOpener(keys: { .keys(records) }, nowSeconds: { [now] in now })
  }

  func testSuiteAndLimitsMatchTheConstantsThisCoreHardCodes() {
    XCTAssertEqual((E2eeVectors.root["version"] as! NSNumber).intValue, 1)
    let suite = E2eeVectors.object("suite")
    XCTAssertEqual(suite.int64("envelope_version"), Int64(E2eeEnvelope.version))
    XCTAssertEqual(suite.int64("envelope_suite"), Int64(E2eeEnvelope.suite))
    XCTAssertEqual(suite.int64("kem_id"), 0x0020)
    XCTAssertEqual(suite.int64("kdf_id"), 0x0001)
    XCTAssertEqual(suite.int64("aead_id"), 0x0003)
    XCTAssertEqual(suite.str("info_prefix"), "sinch.push.e2ee.v1")
    let limits = E2eeVectors.object("limits")
    XCTAssertEqual(limits.int64("max_envelope_age_seconds"), E2eeEnvelope.maxEnvelopeAgeSeconds)
    XCTAssertEqual(limits.int64("max_plaintext_bytes"), Int64(E2eeSealedContentReader.maxPlaintextBytes))
    XCTAssertEqual(E2eeEnvelope.maxBinaryLength, 32891)  // H6: 10 + 1 + 64 + 32 + 32768 + 16
    XCTAssertEqual(limits.int64("inline_max_envelope_chars"), 3000)
    XCTAssertEqual(limits.int64("max_app_id_bytes"), 128)
    XCTAssertEqual(limits.int64("max_sid_len"), Int64(E2eeEnvelope.maxSidLength))
  }

  func testEveryKeyDerivesItsPublicKeyAndKeyId() throws {
    XCTAssertFalse(E2eeVectors.rows("keys").isEmpty)
    for key in E2eeVectors.rows("keys") {
      let pk = try E2eeHpke.publicKey(privateKey: key.str("sk_hex").hexBytes)
      XCTAssertEqual(pk.hex, key.str("pk_hex"), key.str("name"))
      let kid = E2eeHpke.kid(publicKey: pk)
      XCTAssertEqual(kid.hex, key.str("kid_hex"), key.str("name"))
      XCTAssertEqual(E2eeBase64Url.encode(kid), key.str("kid_text"), key.str("name"))
    }
    for row in E2eeVectors.rows("kid_cases") {
      let kid = Array(SHA256.hash(data: Data(row.str("pk_hex").hexBytes)).prefix(8))
      XCTAssertEqual(kid.hex, row.str("kid_hex"))
      XCTAssertEqual(E2eeBase64Url.encode(kid), row.str("kid_text"))
    }
  }

  /// RFC 9180 appendix A.2 itself, which CryptoKit can run because its API takes authenticating data.
  ///
  /// CryptoKit's `HPKE.Recipient` keeps its own sequence counter and opens only in order, so it proves the
  /// rows whose `sequence` equals their position (0, 1, 2 in this file). It cannot be asked to open
  /// sequence 4, 255 or 256 without sealing/opening the ones before: **CryptoKit's counter beyond 2 is not
  /// proved here.** For every row, including those, the test checks the part of HPKE that is independent
  /// of the counter: `nonce = base_nonce XOR I2OSP(sequence, 12)` equals the file's `nonce_hex`, and a raw
  /// ChaCha20-Poly1305 open with the RFC's `key` and that nonce and `aad` gives the RFC's plaintext.
  func testRfc9180AppendixA2ThroughCryptoKit() throws {
    let a2 = E2eeVectors.object("rfc9180_a2")
    XCTAssertEqual(try E2eeHpke.publicKey(privateKey: a2.str("sk_rm_hex").hexBytes).hex, a2.str("pk_rm_hex"))
    XCTAssertEqual(try E2eeHpke.publicKey(privateKey: a2.str("sk_em_hex").hexBytes).hex, a2.str("pk_em_hex"))
    let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .chaChaPoly)
    let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(a2.str("sk_rm_hex").hexBytes))
    var recipient = try HPKE.Recipient(
      privateKey: key, ciphersuite: suite, info: Data(a2.str("info_hex").hexBytes),
      encapsulatedKey: Data(a2.str("enc_hex").hexBytes))
    let encryptions = a2["encryptions"] as! [[String: Any]]
    XCTAssertFalse(encryptions.isEmpty)
    let chachaKey = SymmetricKey(data: Data(a2.str("key_hex").hexBytes))
    let baseNonce = a2.str("base_nonce_hex").hexBytes
    var openedByCryptoKit = 0
    for (index, enc) in encryptions.enumerated() {
      let sequence = enc.int64("sequence")
      let ct = enc.str("ct_hex").hexBytes
      let aad = Data(enc.str("aad_hex").hexBytes)

      // CryptoKit's own HPKE open, only while its counter equals the row's sequence number.
      if sequence == Int64(index) {
        let plaintext = try recipient.open(Data(ct), authenticating: aad)
        XCTAssertEqual(Array(plaintext).hex, enc.str("pt_hex"), "A.2 encryption \(index) (HPKE open)")
        openedByCryptoKit += 1
      }

      // The counter-independent half, for every row: the nonce schedule and the AEAD itself.
      var nonce = baseNonce
      for byte in 0..<8 { nonce[11 - byte] ^= UInt8(truncatingIfNeeded: UInt64(sequence) >> UInt64(8 * byte)) }
      XCTAssertEqual(nonce.hex, enc.str("nonce_hex"), "A.2 sequence \(sequence) nonce")
      let box = try ChaChaPoly.SealedBox(
        nonce: ChaChaPoly.Nonce(data: Data(nonce)), ciphertext: Data(ct.dropLast(16)), tag: Data(ct.suffix(16)))
      let plaintext = try ChaChaPoly.open(box, using: chachaKey, authenticating: aad)
      XCTAssertEqual(Array(plaintext).hex, enc.str("pt_hex"), "A.2 sequence \(sequence) (raw AEAD)")
    }
    XCTAssertGreaterThanOrEqual(openedByCryptoKit, 3, "sequences 0, 1 and 2 are opened through CryptoKit HPKE")
    // The A.2 recipient key is the one `a2_derived` uses.
    XCTAssertEqual(a2.str("sk_rm_hex"), E2eeVectors.key("a2_rm").str("sk_hex"))
  }

  func testEveryCaseOpensToItsExactContent() throws {
    let cases = E2eeVectors.rows("cases")
    XCTAssertFalse(cases.isEmpty)
    for row in cases {
      let name = row.str("name")
      let appId = row.str("app_id")
      let installationId = row.str("installation_id")
      let recipient = E2eeVectors.key(row.str("recipient"))

      let envelope = try E2eeEnvelope.parse(row.str("envelope_text"))
      XCTAssertEqual(E2eeBase64Url.decode(row.str("envelope_text"))!.hex, row.str("envelope_hex"), "\(name) envelope bytes")
      XCTAssertEqual(envelope.enc.hex, row.str("enc_hex"), "\(name) enc")
      XCTAssertEqual(envelope.sid, row.str("sid"), "\(name) sid")
      // info (header included) byte for byte, AAD empty.
      let info = E2eeInfo.build(appId: appId, installationId: installationId, header: envelope.header)
      XCTAssertEqual(info.hex, row.str("info_hex"), "\(name) info")
      XCTAssertEqual(row.str("aad_hex"), "", "\(name) aad")

      // The plaintext is the exact proto the vector records.
      let plaintext = try E2eeHpke.open(
        privateKey: recipient.str("sk_hex").hexBytes, enc: envelope.enc, ciphertext: envelope.ciphertext,
        info: row.str("info_hex").hexBytes)
      XCTAssertEqual(plaintext.hex, row.str("content_proto_hex"), "\(name) plaintext")

      let opened = try opener(holding: [row.str("recipient")], appId: appId, installationId: installationId)
        .open(row.str("envelope_text"))
      let expected = row["content"] as! [String: Any]
      XCTAssertEqual(opened.content.title, expected.str("title"), "\(name) title")
      XCTAssertEqual(opened.content.body, expected.str("body"), "\(name) body")
      XCTAssertEqual(opened.content.imageUrl, expected.str("image_url"), "\(name) image_url")
      XCTAssertEqual(opened.content.sealedAtUnixSeconds, expected.int64("sealed_at_unix_seconds"), "\(name) sealed_at")
      XCTAssertEqual(opened.content.metadata, expected["metadata"] as! [String: String], "\(name) metadata")
      XCTAssertEqual(opened.kid, recipient.str("kid_text"), "\(name) kid")
    }
  }

  func testEveryNegativeRowGivesExactlyItsCode() {
    let rows = E2eeVectors.rows("negative")
    XCTAssertFalse(rows.isEmpty)
    for row in rows {
      let name = row.str("name")
      let opener = opener(holding: row.strings("keys_held"), appId: row.str("app_id"), installationId: row.str("installation_id"))
      var actual = "ok"
      do {
        _ = try opener.open(row.str("envelope_text"))
      } catch let error as E2eeError {
        actual = error.code.rawValue
      } catch {
        actual = "unexpected error"
      }
      XCTAssertEqual(actual, row.str("expect"), name)
    }
  }

  /// F2: the deny list is exactly the 7 points of the file, checked before `open`; every `enc_*` row is
  /// refused, and each row carries its point as `enc`.
  func testTheDenyListIsTheFilesSevenPointsAndEveryLowOrderRowIsRefusedBeforeOpen() throws {
    let points = E2eeVectors.rows("low_order_points")
    XCTAssertEqual(points.count, 7, "the deny list is the 7 points of F2")
    XCTAssertEqual(E2eeLowOrder.points.map(\.hex), points.map { $0.str("u_hex") })
    let rows = E2eeVectors.rows("negative")
    for point in points {
      let row = rows.first { $0.str("name") == "enc_" + point.str("name") }!
      XCTAssertEqual(row.str("expect"), "decrypt_failed")
      let envelope = try E2eeEnvelope.parse(row.str("envelope_text"))
      XCTAssertEqual(envelope.enc.hex, point.str("u_hex"), point.str("name"))
      XCTAssertTrue(E2eeLowOrder.isLowOrder(envelope.enc), point.str("name"))
      let key = E2eeVectors.key(row.strings("keys_held")[0])
      XCTAssertThrowsError(
        try E2eeHpke.open(
          privateKey: key.str("sk_hex").hexBytes, enc: envelope.enc, ciphertext: envelope.ciphertext,
          info: E2eeInfo.build(appId: row.str("app_id"), installationId: row.str("installation_id"), header: envelope.header))
      ) { error in XCTAssertEqual((error as? E2eeError)?.code, .decryptFailed, point.str("name")) }

      // Bit 255 is ignored by X25519 (RFC 7748), so the same point with it set is denied too.
      var highBit = envelope.enc
      highBit[31] |= 0x80
      XCTAssertTrue(E2eeLowOrder.isLowOrder(highBit), "\(point.str("name")) with bit 255 set")

      // The file's own `_hibit` row for this point (H3): bit 255 set in `enc`, refused before open.
      let hibitRow = rows.first { $0.str("name") == "enc_" + point.str("name") + "_hibit" }!
      XCTAssertEqual(hibitRow.str("expect"), "decrypt_failed")
      let hibit = try E2eeEnvelope.parse(hibitRow.str("envelope_text"))
      XCTAssertEqual(hibit.enc, highBit, "\(point.str("name")) hibit row carries the point with bit 255 set")
      XCTAssertTrue(E2eeLowOrder.isLowOrder(hibit.enc), "\(point.str("name")) hibit")
      XCTAssertThrowsError(
        try E2eeHpke.open(
          privateKey: key.str("sk_hex").hexBytes, enc: hibit.enc, ciphertext: hibit.ciphertext,
          info: E2eeInfo.build(appId: hibitRow.str("app_id"), installationId: hibitRow.str("installation_id"), header: hibit.header))
      ) { error in XCTAssertEqual((error as? E2eeError)?.code, .decryptFailed, point.str("name") + " hibit") }
    }
    // An honest key is never on the list.
    for key in E2eeVectors.rows("keys") {
      XCTAssertFalse(E2eeLowOrder.isLowOrder(key.str("pk_hex").hexBytes))
    }
    XCTAssertFalse(E2eeLowOrder.isLowOrder([UInt8](repeating: 0, count: 31)))
  }

  /// R0 evidence, not an assertion about CryptoKit: does CryptoKit refuse the forged low-order rows on its
  /// own, without our deny list? The deny list is ours either way (F2).
  func testReportWhatCryptoKitAloneDoesWithTheForgedLowOrderRows() throws {
    let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .chaChaPoly)
    var outcomes = [String]()
    for row in E2eeVectors.rows("negative") where row.str("name").hasPrefix("enc_") {
      let envelope = try E2eeEnvelope.parse(row.str("envelope_text"))
      let key = try Curve25519.KeyAgreement.PrivateKey(
        rawRepresentation: Data(E2eeVectors.key(row.strings("keys_held")[0]).str("sk_hex").hexBytes))
      let info = E2eeInfo.build(appId: row.str("app_id"), installationId: row.str("installation_id"), header: envelope.header)
      do {
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: Data(info), encapsulatedKey: Data(envelope.enc))
        _ = try recipient.open(Data(envelope.ciphertext))
        outcomes.append("\(row.str("name")): CryptoKit OPENED it")
      } catch {
        outcomes.append("\(row.str("name")): CryptoKit refused it")
      }
    }
    print("R0 CryptoKit-alone low-order outcomes:\n  " + outcomes.joined(separator: "\n  "))
    XCTAssertFalse(outcomes.isEmpty)
  }

  func testTheRequiredRowsOfE25ArePresent() {
    let negative = Set(E2eeVectors.rows("negative").map { $0.str("name") })
    let cases = Set(E2eeVectors.rows("cases").map { $0.str("name") })
    // The low-order rows come from the file's own `low_order_points`: each point has an `enc_<name>` row
    // and an `enc_<name>_hibit` row (bit 255 set, H3).
    let lowOrderNames = E2eeVectors.rows("low_order_points").map { $0.str("name") }
    XCTAssertEqual(lowOrderNames.count, 7)
    let requiredNegative =
      [
        "padded_text", "text_plus_slash", "text_newline", "truncated", "sid_len_0", "sid_len_65", "sid_bad_char",
        "text_len_mod4_1", "empty_text", "one_byte", "bad_version", "bad_suite", "no_key", "unknown_kid",
        "flipped_kid", "wrong_installation", "wrong_app", "flipped_sid", "flipped_header_in_info",
        "flipped_info_prefix", "flipped_info_separator", "malformed_content", "proto_invalid_utf8_title",
        "proto_invalid_utf8_map_value", "proto_field1_twice", "proto_field5_twice", "proto_group_start",
        "proto_group_end", "proto_length_past_end", "proto_wrong_wire_type", "stale_envelope",
        // The H3/H4 batch.
        "proto_group_balanced_unknown", "proto_invalid_utf8_map_key", "proto_field_number_too_large",
        // Batch 2 (H5, the overflow-free staleness check).
        "plaintext_32769", "stale_sealed_at_int64_min",
      ] + lowOrderNames.map { "enc_" + $0 } + lowOrderNames.map { "enc_" + $0 + "_hibit" }
    let requiredCases = [
      "empty_content", "info_longest", "uppercase_installation_id", "stale_boundary_ok", "a2_derived",
      "proto_map_entry_no_key", "proto_map_entry_no_value", "proto_map_empty_value_both_encodings",
      "proto_map_duplicate_key", "proto_map_entry_unknown_field",
      // Batch 2 (H5 boundary, future sealed_at, H7).
      "plaintext_32768", "sealed_at_future", "proto_bom_title",
    ]
    XCTAssertTrue(negative.isSuperset(of: requiredNegative), "missing: \(Set(requiredNegative).subtracting(negative))")
    XCTAssertTrue(cases.isSuperset(of: requiredCases), "missing: \(Set(requiredCases).subtracting(cases))")
  }

  func testInfoCasesBuildTheExactInfoBytes() {
    XCTAssertFalse(E2eeVectors.rows("info_cases").isEmpty)
    for row in E2eeVectors.rows("info_cases") {
      let info = E2eeInfo.build(
        appId: row.str("app_id"), installationId: row.str("installation_id"), header: row.str("header_hex").hexBytes)
      XCTAssertEqual(info.hex, row.str("info_hex"), row.str("name"))
    }
  }

  func testBudgetsMatchTheEnvelopeArithmetic() {
    XCTAssertFalse(E2eeVectors.rows("budget").isEmpty)
    for row in E2eeVectors.rows("budget") {
      let binary = 1 + 1 + 8 + 1 + row.int64("sid_len") + 32 + row.int64("plaintext_len") + 16
      if row["envelope_binary_len"] != nil { XCTAssertEqual(row.int64("envelope_binary_len"), binary, row.str("name")) }
      if row["envelope_text_len"] != nil { XCTAssertEqual(row.int64("envelope_text_len"), (binary * 4 + 2) / 3, row.str("name")) }
    }
  }

  func testTheSealOnlyAndRpcSectionsArePresentForTheSealersAndTheFetchSlice() {
    // Sealer-only rows (seal_rejects, invalid_public_keys) have nothing to run on an opener, and the
    // GetSealedMessage example belongs to the fetch slice (R2/R4); here they only have to exist.
    XCTAssertFalse(E2eeVectors.rows("seal_rejects").isEmpty)
    XCTAssertFalse(E2eeVectors.rows("invalid_public_keys").isEmpty)
    XCTAssertNotNil(E2eeVectors.object("rpc_examples")["get_sealed_message"])
  }

  func testTheStaleBoundaryIsInclusiveAndAReopenSkipsStaleness() throws {
    let boundary = E2eeVectors.rows("cases").first { $0.str("name") == "stale_boundary_ok" }!
    XCTAssertEqual(
      (boundary["content"] as! [String: Any]).int64("sealed_at_unix_seconds"), now - E2eeEnvelope.maxEnvelopeAgeSeconds)
    let stale = E2eeVectors.rows("negative").first { $0.str("name") == "stale_envelope" }!
    let opener = opener(holding: stale.strings("keys_held"), appId: stale.str("app_id"), installationId: stale.str("installation_id"))
    XCTAssertThrowsError(try opener.open(stale.str("envelope_text"))) { error in
      XCTAssertEqual((error as? E2eeError)?.code, .stale)
    }
    // A re-open of an envelope the SDK already accepted skips the staleness check (R3-7).
    let reopened = try opener.open(stale.str("envelope_text"), checkStaleness: false)
    XCTAssertEqual(reopened.content.sealedAtUnixSeconds, now - E2eeEnvelope.maxEnvelopeAgeSeconds - 1)
  }

  /// seal-then-open through the test sealer: fresh ephemeral keys, a tampered header, an unknown kid.
  func testRoundTripThroughATestSealer() throws {
    let sk = E2eeHpke.generatePrivateKey()
    let pk = try E2eeHpke.publicKey(privateKey: sk)
    let kid = E2eeBase64Url.encode(E2eeHpke.kid(publicKey: pk))
    let record = E2eeKeyRecord(
      kid: kid, sk: sk, state: .current, createdAtSeconds: 0, registeredAtSeconds: 0, appId: "app",
      installationId: "8f1a2b3c-4d5e-6f70-8192-a3b4c5d6e7f8", userHash: "")
    let opener = TestOpener(keys: { .keys([record]) }, nowSeconds: { 1000 })
    let content = Proto.content(title: "t", body: "b", metadata: ["k": "v"], sealedAt: 990)
    let text = try TestSealer.seal(publicKey: pk, appId: "app", installationId: record.installationId, sid: "sid-1", plaintext: content)
    let opened = try opener.open(text)
    XCTAssertEqual(opened.content.title, "t")
    XCTAssertEqual(opened.content.metadata, ["k": "v"])
    XCTAssertEqual(opened.sid, "sid-1")

    let wrongApp = try TestSealer.seal(publicKey: pk, appId: "other", installationId: record.installationId, sid: "sid-1", plaintext: content)
    XCTAssertThrowsError(try opener.open(wrongApp)) { XCTAssertEqual(($0 as? E2eeError)?.code, .decryptFailed) }
    let unknown = try TestSealer.seal(
      publicKey: pk, appId: "app", installationId: record.installationId, sid: "sid-1", plaintext: content,
      headerKid: [UInt8](repeating: 9, count: 8))
    XCTAssertThrowsError(try opener.open(unknown)) { XCTAssertEqual(($0 as? E2eeError)?.code, .unknownKid) }
  }
}
