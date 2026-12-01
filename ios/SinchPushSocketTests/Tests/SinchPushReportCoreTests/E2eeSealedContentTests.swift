import Foundation
import XCTest

@testable import SinchPushReportCore

/// The strict `SealedContent` decoder (E7, M5, F1) on bytes the vector file does not contain.
final class E2eeSealedContentTests: XCTestCase {

  private func read(_ parts: [UInt8]...) throws -> E2eeSealedContent {
    try E2eeSealedContentReader.read(parts.reduce([], +))
  }

  private func assertMalformed(_ parts: [UInt8]..., file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertThrowsError(try E2eeSealedContentReader.read(parts.reduce([], +)), file: file, line: line) { error in
      XCTAssertEqual((error as? E2eeError)?.code, .malformedContent, file: file, line: line)
    }
  }

  func testAnEmptyMessageHasEveryDefault() throws {
    let content = try read()
    XCTAssertEqual(content, E2eeSealedContent(title: "", body: "", imageUrl: "", metadata: [:], sealedAtUnixSeconds: 0))
  }

  func testUnknownFieldsOfEveryAllowedWireTypeAreSkippedAlsoInsideAMapEntry() throws {
    let unknown =
      Proto.int64(9, 300) + Proto.tag(10, 1) + [UInt8](repeating: 0, count: 8) + Proto.tag(11, 5)
      + [UInt8](repeating: 0, count: 4) + Proto.string(12, "x")
    let entryWithUnknown = Proto.len(
      4,
      Proto.string(1, "k") + Proto.int64(7, 1) + Proto.string(2, "v") + Proto.tag(8, 5)
        + [UInt8](repeating: 0, count: 4) + Proto.string(9, "u"))
    let content = try read(Proto.string(1, "T"), unknown, entryWithUnknown, Proto.int64(5, 42))
    XCTAssertEqual(content.title, "T")
    XCTAssertEqual(content.metadata, ["k": "v"])
    XCTAssertEqual(content.sealedAtUnixSeconds, 42)
  }

  func testAMissingMapKeyOrValueIsEmptyAndADuplicateKeyIsLastWins() throws {
    let content = try read(
      Proto.entry(nil, "v"), Proto.entry("k", nil), Proto.entry("d", "first"), Proto.entry("d", "second"))
    XCTAssertEqual(content.metadata, ["": "v", "k": "", "d": "second"])
    XCTAssertEqual(try read(Proto.len(4, [])).metadata, ["": ""])
  }

  func testARepeatedKeyInsideOneEntryIsLastWins() throws {
    let entry = Proto.len(4, Proto.string(1, "a") + Proto.string(1, "b") + Proto.string(2, "v"))
    XCTAssertEqual(try read(entry).metadata, ["b": "v"])
  }

  func testARepeatedSingularFieldIsMalformed() {
    assertMalformed(Proto.string(1, "a"), Proto.string(1, "b"))
    assertMalformed(Proto.string(2, "a"), Proto.string(2, "b"))
    assertMalformed(Proto.string(3, "a"), Proto.string(3, "b"))
    assertMalformed(Proto.int64(5, 1), Proto.int64(5, 2))
  }

  func testTheWrongWireTypeIsMalformed() {
    assertMalformed(Proto.int64(1, 1))  // title as varint
    assertMalformed(Proto.tag(5, 2) + Proto.varint(1) + [0])  // sealed_at as length-delimited
    assertMalformed(Proto.int64(4, 1))  // map entry as varint
    assertMalformed(Proto.len(4, Proto.int64(1, 1)))  // entry key as varint
    assertMalformed(Proto.len(4, Proto.tag(2, 5) + [UInt8](repeating: 0, count: 4)))  // entry value as fixed32
  }

  func testGroupsAndReservedWireTypesAreMalformedAnywhere() {
    assertMalformed(Proto.tag(9, 3))
    assertMalformed(Proto.tag(9, 4))
    assertMalformed(Proto.tag(9, 6))
    assertMalformed(Proto.tag(9, 7))
    assertMalformed(Proto.len(4, Proto.tag(9, 3)))
    assertMalformed(Proto.len(4, Proto.tag(1, 4)))
  }

  func testFieldNumberZeroIsMalformed() {
    assertMalformed(Proto.tag(0, 0) + Proto.varint(1))
    assertMalformed(Proto.len(4, Proto.tag(0, 2) + Proto.varint(0)))
  }

  func testALengthThatRunsPastTheEndOrABrokenVarintIsMalformed() {
    assertMalformed(Proto.tag(1, 2) + Proto.varint(5) + Array("ab".utf8))
    assertMalformed(Proto.tag(12, 2) + Proto.varint(1000))
    assertMalformed(Proto.tag(1, 2))  // no length at all
    assertMalformed([0x80])  // a varint that never ends
    assertMalformed(Proto.tag(5, 0) + [UInt8](repeating: 0x80, count: 10) + [0])  // 11 bytes
    assertMalformed(Proto.tag(5, 0) + [UInt8](repeating: 0xFF, count: 9) + [0x02])  // tenth byte over 64 bits
    assertMalformed(Proto.tag(10, 1) + [UInt8](repeating: 0, count: 7))  // fixed64 cut short
    assertMalformed(Proto.tag(11, 5) + [UInt8](repeating: 0, count: 3))  // fixed32 cut short
    // An entry whose own length is longer than what is left.
    assertMalformed(Proto.tag(4, 2) + Proto.varint(4) + Proto.string(1, "k"))
  }

  func testAStringThatIsNotStrictUtf8IsMalformedInEveryStringPosition() {
    let bad: [[UInt8]] = [
      [0xC0, 0x80],  // overlong NUL
      [0xC1, 0xBF],  // overlong
      [0xE0, 0x80, 0x80],  // overlong 3-byte
      [0xED, 0xA0, 0x80],  // a surrogate
      [0xF4, 0x90, 0x80, 0x80],  // above U+10FFFF
      [0xF5, 0x80, 0x80, 0x80],
      [0x80],  // a lone continuation byte
      [0xE2, 0x82],  // cut short
      [0xFF],
    ]
    for b in bad {
      assertMalformed(Proto.len(1, b))
      assertMalformed(Proto.len(2, b))
      assertMalformed(Proto.len(3, b))
      assertMalformed(Proto.len(4, Proto.len(1, b)))
      assertMalformed(Proto.len(4, Proto.len(2, b)))
    }
  }

  func testValidUtf8OfEveryLengthPassesAndRoundTrips() throws {
    let text = "a\u{00E9}\u{20AC}\u{1F600}\u{0000}z"
    XCTAssertEqual(try read(Proto.string(1, text)).title, text)
    XCTAssertEqual(try read(Proto.entry(text, text)).metadata[text], text)
  }

  // MARK: decision round 5

  /// K1 / H4: the field limit is 2^29 - 1, not Int32.max.
  func testAFieldNumberAboveTwoToThe29MinusOneIsMalformedAtTheTopLevelAndInAMapEntry() throws {
    let largest = 0x1FFF_FFFF
    // The largest legal number is an unknown field and is skipped.
    XCTAssertEqual(try read(Proto.tag(largest, 0) + Proto.varint(1), Proto.string(1, "T")).title, "T")
    XCTAssertEqual(try read(Proto.len(4, Proto.string(1, "k") + Proto.tag(largest, 0) + [1] + Proto.string(2, "v"))).metadata, ["k": "v"])
    for field in [largest + 1, 0x2000_0001, 0x4000_0000, Int(Int32.max), Int(Int32.max) + 1, 0x7FFF_FFFF_FFFF] {
      for wire in [0, 1, 2, 5] {
        let payload: [UInt8] = wire == 0 ? [1] : wire == 1 ? [UInt8](repeating: 0, count: 8) : wire == 2 ? [0] : [UInt8](repeating: 0, count: 4)
        assertMalformed(Proto.tag(field, wire) + payload)
        assertMalformed(Proto.len(4, Proto.tag(field, wire) + payload))
      }
    }
  }

  /// S1 / H5: more than 32 768 plaintext bytes is malformed, decided before parsing.
  func testAPlaintextOver32768BytesIsMalformedAndExactly32768IsAccepted() throws {
    // tag (1) + 3-byte length + n zero bytes of an unknown length-delimited field: 4 + n bytes in all.
    func padded(total: Int) -> [UInt8] { Proto.tag(12, 2) + Proto.varint(UInt64(total - 4)) + [UInt8](repeating: 0, count: total - 4) }
    XCTAssertEqual(padded(total: 32768).count, 32768)
    XCTAssertEqual(try E2eeSealedContentReader.read(padded(total: 32768)).title, "")
    XCTAssertEqual(padded(total: 32769).count, 32769)
    assertMalformed(padded(total: 32769))
    // Checked first: not even well-formed bytes get that far.
    assertMalformed([UInt8](repeating: 0xFF, count: 32769))
    // And a valid content that is simply too large.
    assertMalformed(Proto.string(1, String(repeating: "a", count: 32768)))
  }

  /// H7: a leading BOM is valid UTF-8 (Go `utf8.Valid`) and is kept byte for byte; the invalid forms are not.
  func testALeadingBomIsKeptAndTheInvalidFormsAreRejected() throws {
    let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
    let title = try read(Proto.len(1, bom + Array("Hi".utf8))).title
    XCTAssertEqual(Array(title.utf8), bom + Array("Hi".utf8), "the BOM is part of the title")
    XCTAssertEqual(title.unicodeScalars.first?.value, 0xFEFF)
    XCTAssertEqual(try read(Proto.len(1, bom)).title.utf8.count, 3, "a title that is only a BOM")
    let entry = try read(Proto.len(4, Proto.len(1, bom + Array("k".utf8)) + Proto.len(2, bom))).metadata
    XCTAssertEqual(entry.count, 1)
    XCTAssertEqual(entry.first.map { Array($0.key.utf8) }, bom + Array("k".utf8))
    XCTAssertEqual(entry.first.map { Array($0.value.utf8) }, bom)
    assertMalformed(Proto.len(1, [0xED, 0xA0, 0x80]))  // a lone (high) surrogate
    assertMalformed(Proto.len(1, [0xED, 0xBF, 0xBF]))  // a lone (low) surrogate
    assertMalformed(Proto.len(1, [0xC0, 0xAF]))  // overlong
    assertMalformed(Proto.len(1, [0xE0, 0x80, 0xAF]))  // overlong
    assertMalformed(Proto.len(1, [0xFF]))
    assertMalformed(Proto.len(1, [0xEF, 0xBB]))  // a BOM cut short
  }

  /// S4: plaintext never reaches a log through the default descriptions.
  func testNoDefaultDescriptionShowsThePlaintext() {
    let secret = "Top-secret-plaintext-9137"
    let content = E2eeSealedContent(
      title: secret, body: secret, imageUrl: secret, metadata: [secret: secret], sealedAtUnixSeconds: 1)
    let opened = E2eeOpened(content: content, enc: [1, 2, 3], sid: "sid-1", kid: "kid-1", duplicate: false)
    let copy = E2eeCopy(metadata: ["title": secret], title: secret, body: secret, imageUrl: secret)
    let hintToken = secret
    let results: [Any] = [
      copy,
      E2eeLateContent(messageId: "m", source: "apns", copy: copy, duplicate: false),
      E2eeRelayOpen.opened(copy: copy, duplicate: false),
      E2eeRelayOpen.failed(copy: copy, code: .decryptFailed),
      E2eeRelayOpen.hint(copy: copy, token: hintToken),
      E2eeRelayFetchResult.opened(copy: copy, duplicate: true),
      E2eeAppOpen.opened(userInfo: ["title": secret], duplicate: false, opened: opened),
      E2eeAppOpen.hint(userInfo: ["title": secret], token: hintToken),
      E2eeHintResult.opened(copy: copy, duplicate: false, opened: opened),
    ]
    var texts = [
      "\(content)", String(describing: content), String(reflecting: content), "\(opened)", String(describing: opened),
      String(reflecting: opened), "\(E2eeError(.decryptFailed))",
    ]
    for result in results { texts += ["\(result)", String(describing: result), String(reflecting: result)] }
    for text in texts { XCTAssertFalse(text.contains(secret), text) }
    XCTAssertEqual("\(opened)", "E2eeOpened(kid=kid-1, sid=sid-1)")
    XCTAssertTrue("\(E2eeRelayOpen.failed(copy: copy, code: .decryptFailed))".contains("decrypt_failed"))
  }

  func testAnEnvelopeLongerThanTheLargestPossibleOneIsBadEnvelopeBeforeParsing() {
    func code(_ run: () throws -> Any) -> E2eeCode? {
      do {
        _ = try run()
        return nil
      } catch { return (error as? E2eeError)?.code }
    }
    // 32 891 bytes pass the length gate (and fail later on ver 0); 32 892 do not get that far.
    XCTAssertEqual(E2eeEnvelope.maxBinaryLength, 32_891)
    XCTAssertEqual(code { try E2eeEnvelope.parse(bytes: [UInt8](repeating: 0, count: 32_891)) }, .unsupportedVersion)
    XCTAssertEqual(code { try E2eeEnvelope.parse(bytes: [UInt8](repeating: 1, count: 32_892)) }, .badEnvelope)
    XCTAssertEqual(code { try E2eeEnvelope.parse(bytes: [UInt8](repeating: 0, count: 32_892)) }, .badEnvelope, "bad_envelope, not unsupported_version")
    XCTAssertEqual(code { try E2eeEnvelope.parse(bytes: []) }, .badEnvelope)
    // The text form: 43 855 characters are the longest that can still be 32 891 bytes.
    XCTAssertEqual(E2eeEnvelope.maxTextLength, 43_855)
    XCTAssertEqual(code { try E2eeEnvelope.parse(String(repeating: "A", count: 43_855)) }, .unsupportedVersion)
    XCTAssertEqual(code { try E2eeEnvelope.parse(String(repeating: "A", count: 43_856)) }, .badEnvelope)
    XCTAssertEqual(code { try E2eeEnvelope.parse(String(repeating: "A", count: 100_000)) }, .badEnvelope)
  }

  func testAnInt64SealedAtKeepsAllSixtyFourBits() throws {
    XCTAssertEqual(try read(Proto.int64(5, -1)).sealedAtUnixSeconds, -1)
    XCTAssertEqual(try read(Proto.int64(5, Int64.max)).sealedAtUnixSeconds, Int64.max)
  }

  func testTheEnvelopeTextRulesOfE5AndF3() {
    func code(_ text: String) -> E2eeCode? {
      do {
        _ = try E2eeEnvelope.parse(text)
        return nil
      } catch { return (error as? E2eeError)?.code }
    }
    XCTAssertEqual(code(""), .badEnvelope)  // empty text
    XCTAssertEqual(code("A"), .badEnvelope)  // length 1 mod 4
    XCTAssertEqual(code("AAAAA"), .badEnvelope)  // length 1 mod 4
    XCTAssertEqual(code("AA"), .badEnvelope)  // valid base64url, one byte (F3)
    XCTAssertEqual(code("AAA="), .badEnvelope)  // padding
    XCTAssertEqual(code("AAA+"), .badEnvelope)  // standard alphabet
    XCTAssertEqual(code("AAA/"), .badEnvelope)
    XCTAssertEqual(code("AAAA\n"), .badEnvelope)  // whitespace
    XCTAssertEqual(code("AA\u{00E9}A"), .badEnvelope)  // non-ASCII
    XCTAssertEqual(code("AAAA"), .unsupportedVersion)  // 3 bytes of zeros: ver 0
    XCTAssertEqual(E2eeBase64Url.decode("AQE")!, [1, 1])
    XCTAssertEqual(code("AQE"), .badEnvelope)  // known ver and suite, then too short
    // Round trip of the codec for every tail length.
    for count in 0...9 {
      let bytes = (0..<count).map { UInt8(truncatingIfNeeded: $0 * 37 + 200) }
      XCTAssertEqual(E2eeBase64Url.decode(E2eeBase64Url.encode(bytes)), bytes)
    }
  }
}
