import Foundation
import XCTest

@testable import SinchPushReportCore

/// `E2eeDecryptor`, ported from the native SDK (replaces RN's opener and normalizer): the order of the E17 checks, the
/// hint fetch, the `enc` set, the reopen, and the key map every caller continues with. The row-by-row crypto vectors
/// are `E2eeVectorTests`.
@available(iOS 17.0, macOS 14.0, *)
final class E2eeDecryptorTests: E2eeDirectoryTestCase {
  private var fixture: E2eeSealFixture!

  override func setUpWithError() throws {
    try super.setUpWithError()
    fixture = try E2eeSealFixture(directory: directory)
  }

  private func decryptor(
    fetcher: SealedMessageFetcher? = nil, encSet: Bool = true, installationId: String? = nil,
    log: @escaping (String) -> Void = { _ in }
  ) -> E2eeDecryptor {
    E2eeDecryptor(
      keys: E2eeKeyStore(directory: directory, installationId: { nil }), installationId: { installationId },
      fetcher: fetcher, encSet: encSet ? EncSet(container: fixture.container) : nil, nowSeconds: { [fixture] in fixture!.now },
      log: log)
  }

  private func code<T>(_ result: Result<T, E2eeError>) -> E2eeCode? {
    if case .failure(let error) = result { return error.code }
    return nil
  }

  func testAnInlineEnvelopeOpensAndTheSecondCopyIsADuplicate() throws {
    let payload = try fixture.inline(metadata: ["k": "v"])
    let first = try decryptor().open(source: .apns, payload: payload).get()
    XCTAssertEqual(first.content.title, "Sealed")
    XCTAssertFalse(first.duplicate)
    XCTAssertTrue(try decryptor().open(source: .relay, payload: payload).get().duplicate, "the same enc again (F8)")
  }

  func testAFailedOpenWritesNothingToTheEncSet() throws {
    let stale = try fixture.seal(sealedAt: fixture.now - 1_000_000)
    XCTAssertEqual(code(decryptor().open(source: .apns, payload: [E2eeKeys.enc: stale])), .stale)
    let parsed = try E2eeEnvelope.parse(stale)
    XCTAssertFalse(EncSet(container: fixture.container).contains(parsed.enc))
  }

  func testNoEncSetMeansNoWriteAndNoDuplicate() throws {
    let payload = try fixture.inline()
    let quiet = decryptor(encSet: false)
    XCTAssertFalse(try quiet.open(source: .nse, payload: payload).get().duplicate)
    XCTAssertFalse(try quiet.open(source: .nse, payload: payload).get().duplicate)
    XCTAssertFalse(EncSet(container: fixture.container).contains(try E2eeEnvelope.parse(payload[E2eeKeys.enc]!).enc))
  }

  func testAReopenSkipsStalenessAndNeverWritesTheSet() throws {
    let stale = try fixture.seal(sealedAt: fixture.now - 1_000_000)
    let reopened = try decryptor().open(source: .relay, payload: [E2eeKeys.enc: stale], reopen: true).get()
    XCTAssertEqual(reopened.content.title, "Sealed")
    XCTAssertFalse(reopened.duplicate)
    XCTAssertFalse(EncSet(container: fixture.container).contains(reopened.enc))
  }

  func testAPayloadWithNeitherEncNorFetchIsBadEnvelopeAndIsNotSealed() {
    XCTAssertFalse(E2eeDecryptor.isSealed(["sinch.push.dec": "1"]), "S7: dec alone never makes a push sealed")
    XCTAssertEqual(code(decryptor().open(source: .apns, payload: [:])), .badEnvelope)
  }

  func testAHintIsFetchedWithTheTokenAndOpened() throws {
    let text = try fixture.seal()
    let fetcher = FakeCancellableFetcher(returning: fixture.envelope(text))
    let opened = try decryptor(fetcher: fetcher).open(source: .apns, payload: fixture.hint(token: "tok-1")).get()
    XCTAssertEqual(fetcher.tokens, ["tok-1"])
    XCTAssertEqual(opened.content.body, "Secret body")
  }

  /// H6: nothing could open the result, so nothing is fetched.
  func testAHintIsNoKeyBeforeAnyFetchWhenTheDeviceHoldsNoKey() {
    let fetcher = FakeCancellableFetcher(returning: Data([1]))
    let nothing = E2eeDecryptor(keys: ClosureKeys(read: { .keys([]) }), fetcher: fetcher)
    XCTAssertEqual(code(nothing.open(source: .apns, payload: fixture.hint())), .noKey)
    XCTAssertTrue(fetcher.tokens.isEmpty)
  }

  func testAnUnreadableKeyStoreIsATransientNoKey() throws {
    let unreadable = E2eeDecryptor(keys: ClosureKeys(read: { .unavailable }), nowSeconds: { [fixture] in fixture!.now })
    guard case .failure(let error) = unreadable.open(source: .apns, payload: try fixture.inline()) else {
      return XCTFail("expected a failure")
    }
    XCTAssertEqual(error.code, .noKey)
    XCTAssertTrue(error.transient, "no evidence that the server seals to a key this device lacks (E17)")
  }

  func testAnEmptyTokenIsNeverSentAndAMissingFetcherIsFetchFailed() throws {
    let fetcher = FakeCancellableFetcher(returning: Data([1]))
    XCTAssertEqual(code(decryptor(fetcher: fetcher).open(source: .apns, payload: fixture.hint(token: ""))), .fetchFailed)
    XCTAssertTrue(fetcher.tokens.isEmpty)
    XCTAssertEqual(code(decryptor().open(source: .apns, payload: fixture.hint())), .fetchFailed)
  }

  func testAFetchedEnvelopeOverTheLargestPossibleOneIsBadEnvelopeBeforeItIsParsed() {
    let fetcher = FakeCancellableFetcher(returning: Data(repeating: 1, count: E2eeEnvelope.maxBinaryLength + 1))
    XCTAssertEqual(code(decryptor(fetcher: fetcher).open(source: .apns, payload: fixture.hint())), .badEnvelope)
  }

  func testAKeyOfAnotherInstallationIsNeverUsedByTheApp() throws {
    let payload = try fixture.inline()
    XCTAssertEqual(code(decryptor(installationId: "someone-else").open(source: .apns, payload: payload)), .noKey)
    XCTAssertNoThrow(try decryptor(installationId: fixture.installationId).open(source: .apns, payload: payload).get())
  }

  func testTheLogLineHoldsTheSourceTheOutcomeAndTheSidOnly() throws {
    let lines = LogBox()
    let text = try fixture.seal()
    _ = decryptor(log: { lines.add($0) }).open(source: .relay, payload: [E2eeKeys.enc: text])
    _ = decryptor(log: { lines.add($0) }).open(source: .apns, payload: fixture.hint(token: "tok-SECRET"))
    let all = lines.lines.joined(separator: "\n")
    XCTAssertTrue(all.contains("e2ee open relay ok sid=sid-1"))
    XCTAssertTrue(all.contains("failed code=fetch_failed sid=sid-1"))
    XCTAssertFalse(all.contains(text))
    XCTAssertFalse(all.contains("tok-SECRET"))
    XCTAssertFalse(all.contains(fixture.kid))
  }

  // MARK: Normalise

  func testNormaliseMergesTheContentAndNeverLetsMetadataOverrideTheVisibleIds() throws {
    let payload = fixture.visible([
      E2eeKeys.enc: try fixture.seal(
        metadata: [
          "k": "v", "owner": "evil", E2eeKeys.messageId: "evil", E2eeKeys.subscriberId: "evil", "title": "evil",
          "aps": "evil", "sinch.push.env.x": "evil", E2eeKeys.dec: "0",
        ]),
      E2eeKeys.kid: "wire-kid", "extra": "e",
    ])
    let opened = try decryptor().open(source: .apns, payload: payload).get()
    let map = E2eeDecryptor.normalise(payload: payload, opened: opened)

    XCTAssertEqual(map["k"], "v")
    XCTAssertEqual(map["extra"], "e")
    XCTAssertEqual(map["owner"], "sinch")
    XCTAssertEqual(map[E2eeKeys.messageId], "m-1")
    XCTAssertEqual(map[E2eeKeys.subscriberId], "s-1")
    XCTAssertEqual(map["title"], "Sealed", "only the content field sets the title (H8)")
    XCTAssertEqual(map["body"], "Secret body")
    XCTAssertNil(map["aps"])
    XCTAssertNil(map["sinch.push.env.x"], "S3: the SDK's envelope prefix is reserved")
    XCTAssertEqual(map[E2eeKeys.dec], "1")
    for key in [E2eeKeys.enc, E2eeKeys.fetch, E2eeKeys.kid] { XCTAssertNil(map[key]) }
  }

  func testNormaliseKeepsTheFallbackForAnEmptyFieldAndDropsTheOtpCodeOnRequest() throws {
    let payload = fixture.visible([
      E2eeKeys.enc: try fixture.seal(title: "", body: "", metadata: ["sinch.push.otp.code": "123456"]), "title": "Fallback",
    ])
    let opened = try decryptor().open(source: .apns, payload: payload).get()

    let kept = E2eeDecryptor.normalise(payload: payload, opened: opened)
    XCTAssertEqual(kept["title"], "Fallback", "an empty sealed title keeps the fallback text (K34)")
    XCTAssertNil(kept["body"])
    XCTAssertEqual(kept["sinch.push.otp.code"], "123456")
    XCTAssertNil(E2eeDecryptor.normalise(payload: payload, opened: opened, dropOtpCode: true)["sinch.push.otp.code"])
  }
}
