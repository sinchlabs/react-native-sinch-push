import Foundation
import XCTest

@testable import SinchPushReportCore

/// `E2eeApp`, ported from the native SDK's `E2eeRuntime` (P9, P10, P11): the app-side open, the fetch of a hint, the
/// retry drain, the extension failures drained after their DELIVERED, the relay calls, the identity-checked writes,
/// plus the RN glue that stays (the re-subscribe flag, `claimEvent`).
@available(iOS 17.0, macOS 14.0, *)
final class E2eeAppTests: E2eeDirectoryTestCase {
  private var fixture: E2eeSealFixture!
  private var defaults: UserDefaults!
  private var fetcher: ScriptedFetcher!
  private var executor: InlineExecutor!
  private var retryKeys: FixedSecretKey!
  private var pendingHintKeys: FixedSecretKey!
  private var app: E2eeApp!
  private var sunk: [String] = []
  private var accounted: Set<String> = []
  private var wipes = 0
  private var late: [E2eeLateContent] = []

  override func setUpWithError() throws {
    try super.setUpWithError()
    fixture = try E2eeSealFixture(directory: directory)
    defaults = try XCTUnwrap(UserDefaults(suiteName: "e2ee-app-\(UUID().uuidString)"))
    fetcher = ScriptedFetcher()
    executor = InlineExecutor()
    retryKeys = FixedSecretKey()
    pendingHintKeys = FixedSecretKey()
    app = makeApp()
  }

  private func makeApp(directory url: URL? = nil) -> E2eeApp {
    let dir = url ?? directory!
    let app = E2eeApp(
      defaults: defaults, directory: { (dir, true) }, installationId: { [fixture] in fixture!.installationId },
      makeFetcher: { [unowned self] _ in self.fetcher }, executor: executor, retryKeys: retryKeys, pendingHintKeys: pendingHintKeys,
      now: { [unowned self] in Date(timeIntervalSince1970: Double(self.fixture.now)) }, platformCapable: { true })
    app.extensionConfigured = true
    app.failureSink = { [unowned self] message, subscriber in self.sunk.append("\(message)|\(subscriber)") }
    app.deliveredAccounted = { [unowned self] message, subscriber in self.accounted.contains("\(message)|\(subscriber)") }
    app.onWipe = { [unowned self] in self.wipes += 1 }
    return app
  }

  private var stores: E2eeApp.Stores { app.stores()! }

  /// A push sealed to a key this device does not hold.
  private func foreignInline() throws -> [String: String] {
    let other = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee-foreign-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: other) }
    return try E2eeSealFixture(directory: other, keySeed: 50).inline()
  }

  private func userInfo(_ payload: [String: String]) -> [AnyHashable: Any] {
    var info: [AnyHashable: Any] = ["aps": ["alert": ["title": "New message", "body": "Open the app to read it"]]]
    for (key, value) in payload { info[key] = value }
    return info
  }

  // MARK: prepare

  func testAPushWithNeitherEncNorFetchIsPlain() {
    guard case .plain = app.prepare(userInfo(fixture.visible())) else { return XCTFail("expected plain") }
    XCTAssertTrue(fetcher.tokens.isEmpty)
  }

  func testAnInlineEnvelopeOpensIntoTheUserInfoWithoutTheOtpCodeAndTheSecondCopyIsADuplicate() throws {
    let payload = try fixture.inline(metadata: ["k": "v", "sinch.push.otp.code": "123456"])
    guard case .opened(let info, let duplicate, _) = app.prepare(userInfo(payload.merging([E2eeKeys.kid: "k", E2eeKeys.dec: "1"]) { $1 }))
    else { return XCTFail("expected opened") }

    XCTAssertFalse(duplicate)
    for key in [E2eeKeys.enc, E2eeKeys.fetch, E2eeKeys.kid, E2eeKeys.dec, "sinch.push.otp.code"] {
      XCTAssertNil(info[key], key)
    }
    XCTAssertEqual(info["k"] as? String, "v")
    let alert = (info["aps"] as? [AnyHashable: Any])?["alert"] as? [AnyHashable: Any]
    XCTAssertEqual(alert?["title"] as? String, "Sealed")
    XCTAssertEqual(alert?["body"] as? String, "Secret body")
    XCTAssertNil(info["title"], "the sealed text rides in aps.alert, not as data")
    XCTAssertEqual(info[E2eeKeys.messageId] as? String, "m-1")

    guard case .opened(_, let second, _) = app.prepare(userInfo(payload)) else { return XCTFail("expected opened") }
    XCTAssertTrue(second, "the NSE or the other channel opened it first (F8)")
  }

  func testAnEnvelopeSealedToAnotherKeyIsAFailureThatArmsTheResubscribeOnceAnHour() throws {
    let foreign = try foreignInline()
    guard case .failed(let info, let code) = app.prepare(userInfo(foreign)) else { return XCTFail("expected failed") }
    XCTAssertEqual(code, .unknownKid)
    XCTAssertNil(info[E2eeKeys.enc])
    XCTAssertEqual((info["aps"] as? NSDictionary), (userInfo([:])["aps"] as? NSDictionary), "the fallback text stays")
    XCTAssertTrue(app.consumeResubscribe())

    app.confirmKey("anything")  // the Subscribe that answered it succeeded
    XCTAssertFalse(app.consumeResubscribe())
    fixture.now += 600
    _ = app.prepare(userInfo(foreign))
    XCTAssertFalse(app.consumeResubscribe(), "not again within the hour")
    fixture.now += 3600
    _ = app.prepare(userInfo(foreign))
    XCTAssertTrue(app.consumeResubscribe())
  }

  /// K10 nit: consuming does not end the request; only the Subscribe that succeeded does.
  func testTheResubscribeFlagIsConsumedOnlyOnceTheSubscribeSucceeded() {
    app.noteFailure(code: .noKey, transient: false)
    XCTAssertTrue(app.consumeResubscribe())
    XCTAssertTrue(app.consumeResubscribe(), "the Subscribe may have failed: asked for again")
    app.confirmKey("k")
    XCTAssertFalse(app.consumeResubscribe())
  }

  func testAnUnreadableStoreOrADecryptFailureNeverArmsTheResubscribe() {
    app.noteFailure(code: .noKey, transient: true)
    app.noteFailure(code: .decryptFailed, transient: false)
    app.noteFailure(code: .stale, transient: false)
    app.noteFailure(code: .fetchFailed, transient: false)
    XCTAssertFalse(app.consumeResubscribe())
    app.noteFailure(code: .noKey, transient: false)
    XCTAssertTrue(app.consumeResubscribe())
  }

  func testNoResubscribeBelowTheHpkeFloor() {
    let old = E2eeApp(
      defaults: defaults, directory: { [directory] in (directory!, true) }, installationId: { "i" },
      platformCapable: { false })
    old.noteFailure(code: .noKey, transient: false)
    XCTAssertFalse(old.consumeResubscribe())
  }

  func testAHintIsRecognisedAndNothingIsFetchedByPrepare() {
    guard case .hint(let info, let token) = app.prepare(userInfo(fixture.hint(token: "tok-1"))) else {
      return XCTFail("expected a hint")
    }
    XCTAssertEqual(token, "tok-1")
    XCTAssertNil(info[E2eeKeys.fetch])
    XCTAssertTrue(fetcher.tokens.isEmpty)
  }

  // MARK: fetchHint

  func testAFetchedHintOpensAndNeverCarriesTheOtpCode() throws {
    let text = try fixture.seal(metadata: ["sinch.push.otp.code": "123456", "k": "v"])
    fetcher.script("tok-1", .envelope(fixture.envelope(text)))
    var result: E2eeHintResult?
    app.fetchHint(payload: fixture.hint(token: "tok-1")) { result = $0 }

    guard case .opened(let copy, let duplicate, _)? = result else { return XCTFail("expected opened, got \(String(describing: result))") }
    XCTAssertFalse(duplicate)
    XCTAssertEqual(copy.title, "Sealed")
    XCTAssertEqual(copy.metadata["k"], "v")
    XCTAssertNil(copy.metadata["sinch.push.otp.code"], "K4")
    XCTAssertNil(copy.metadata["title"], "the content fields are not data")
    XCTAssertTrue(stores.retry.entries().isEmpty)
  }

  func testARetryableFetchFailureIsKeptForTheRetryAndATerminalOneIsNot() {
    fetcher.script("tok-retry", .retryable)
    fetcher.script("tok-final", .terminal)
    var results: [E2eeHintResult] = []
    app.fetchHint(payload: fixture.hint(token: "tok-retry", messageId: "m-r")) { results.append($0) }
    app.fetchHint(payload: fixture.hint(token: "tok-final", messageId: "m-f")) { results.append($0) }

    for result in results {
      guard case .failed(let code) = result else { return XCTFail("expected failed") }
      XCTAssertEqual(code, .fetchFailed)
    }
    XCTAssertEqual(stores.retry.entries().map(\.messageId), ["m-r"], "R11: a final end cannot succeed later")
    XCTAssertEqual(stores.retry.entries().first?.sid, "sid-1")
    XCTAssertFalse(app.consumeResubscribe(), "a failed fetch is no evidence of a missing key")
  }

  /// I1: a hint only the app saw reports its first failure as type 700 (the extension never wrote one for it); a second
  /// failure of the same message id (the retry) adds nothing.
  func testTheFirstFailedFetchOfAHintOnlyTheAppSawQueuesOneFailureReport() {
    fetcher.script("tok-1", .retryable)
    app.fetchHint(payload: fixture.hint(token: "tok-1", messageId: "m-1")) { _ in }
    XCTAssertEqual(sunk, ["m-1|s-1"])

    app.fetchHint(payload: fixture.hint(token: "tok-1", messageId: "m-1")) { _ in }
    XCTAssertEqual(sunk, ["m-1|s-1"], "once per message id, ledger-deduped")

    fetcher.script("tok-2", .terminal)
    app.fetchHint(payload: fixture.hint(token: "tok-2", messageId: "m-2")) { _ in }
    XCTAssertEqual(sunk, ["m-1|s-1", "m-2|s-1"], "a final failure is reported too")
  }

  /// I1: a fetch that ran across a logout reports nothing for the user it no longer belongs to.
  func testAFetchCancelledByALogoutReportsNoFailure() {
    fetcher.script("tok-1", .retryable)
    executor.holds = true
    app.fetchHint(payload: fixture.hint(token: "tok-1")) { _ in }
    app.clear()
    executor.runHeld()
    XCTAssertTrue(sunk.isEmpty)
  }

  /// I2: no key to register (the extension is not configured) means a Subscribe cannot help: nothing is armed.
  func testNoteFailureArmsNothingWhileTheDeviceIsNotCapable() {
    app.extensionConfigured = false
    app.noteFailure(code: .noKey, transient: false)
    XCTAssertFalse(app.consumeResubscribe())
    app.extensionConfigured = true
    app.noteFailure(code: .noKey, transient: false)
    XCTAssertTrue(app.consumeResubscribe())
  }

  /// I2: `key` answering `.noKey` ends a pending re-send: there is no key for the Subscribe to carry.
  func testAKeyOfferOfNoKeyEndsAPendingResubscribe() {
    app.bind(appId: "app", userId: "user")
    app.noteFailure(code: .noKey, transient: false)
    XCTAssertTrue(app.consumeResubscribe())

    app.extensionConfigured = false  // not capable and never registered: `.noKey`
    guard case .noKey = app.key(appId: "app") else { return XCTFail("expected no key") }
    XCTAssertFalse(app.consumeResubscribe())
  }

  func testAHintOnADeviceWithNoKeyIsNoKeyAndIsNeverFetched() throws {
    let bare = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee-bare-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: bare) }
    let bareApp = makeApp(directory: bare)
    var result: E2eeHintResult?
    bareApp.fetchHint(payload: fixture.hint(token: "tok-1")) { result = $0 }

    guard case .failed(let code)? = result else { return XCTFail("expected failed") }
    XCTAssertEqual(code, .noKey)
    XCTAssertTrue(fetcher.tokens.isEmpty, "H6")
    XCTAssertTrue(bareApp.stores()!.retry.entries().isEmpty)
  }

  /// R3-1, S6: a fetch that ran across a user change writes nothing and answers `.cancelled`.
  func testAFetchThatRanAcrossALogoutIsCancelledAndWritesNothing() throws {
    fetcher.script("tok-1", .retryable)
    executor.holds = true
    var result: E2eeHintResult?
    app.fetchHint(payload: fixture.hint(token: "tok-1")) { result = $0 }
    app.clear()  // logout while the fetch is out
    executor.runHeld()

    guard case .cancelled? = result else { return XCTFail("expected cancelled, got \(String(describing: result))") }
    XCTAssertTrue(stores.retry.entries().isEmpty)
    XCTAssertEqual(wipes, 1)
  }

  /// R8: two copies of one hint fetch once; each opens the envelope itself and the `enc` set says which is the copy.
  func testTwoCopiesOfOneHintShareOneFetch() throws {
    fetcher.script("tok-1", .envelope(fixture.envelope(try fixture.seal())))
    executor.holds = true
    var results: [E2eeHintResult] = []
    app.fetchHint(payload: fixture.hint(token: "tok-1")) { results.append($0) }
    app.fetchHint(payload: fixture.hint(token: "tok-1")) { results.append($0) }
    XCTAssertEqual(app.inFlightWaiters(for: "tok-1"), 2)
    executor.runHeld()
    executor.runHeld()

    XCTAssertEqual(fetcher.tokens, ["tok-1"], "one request")
    XCTAssertEqual(results.count, 2)
    var duplicates: [Bool] = []
    for result in results { if case .opened(_, let duplicate, _) = result { duplicates.append(duplicate) } }
    XCTAssertEqual(duplicates.filter { $0 }.count, 1, "one open, one copy")
    XCTAssertEqual(duplicates.count, 2)
  }

  // MARK: Extension failures (P9)

  func testAnExtensionFailureWaitsForItsDeliveredAndIsReportedOnce() {
    PendingE2eeFailureStore(container: fixture.container).append(messageId: "m-1", subscriberId: "s-1", code: "fetch_failed")
    app.drainExtensionFailures()
    XCTAssertTrue(sunk.isEmpty, "the DELIVERED is neither sent nor queued yet")
    XCTAssertEqual(stores.nseFailures.take { _ in false }.count, 0)

    accounted = ["m-1|s-1"]
    app.drainExtensionFailures()
    XCTAssertEqual(sunk, ["m-1|s-1"])
    app.drainExtensionFailures()
    XCTAssertEqual(sunk.count, 1)

    // The same message failing again (a failed open writes nothing to the `enc` set) is not reported twice.
    PendingE2eeFailureStore(container: fixture.container).append(messageId: "m-1", subscriberId: "s-1", code: "decrypt_failed")
    app.drainExtensionFailures()
    XCTAssertEqual(sunk.count, 1, "persisted once-per-id set")
    XCTAssertEqual(E2eeReportedFailures(defaults: defaults).markReported("m-1"), false)
  }

  func testAnExtensionFailureIsReportedAnywayAfterTenMinutes() {
    PendingE2eeFailureStore(container: fixture.container, now: { [fixture] in Date(timeIntervalSince1970: Double(fixture!.now)) })
      .append(messageId: "m-1", subscriberId: "s-1", code: "decrypt_failed")
    fixture.now += 599
    app.drainExtensionFailures()
    XCTAssertTrue(sunk.isEmpty)
    fixture.now += 2
    app.drainExtensionFailures()
    XCTAssertEqual(sunk, ["m-1|s-1"], "the hold has a cap: the DELIVERED may never arrive")
  }

  func testAnUnknownKidOrNoKeyFromTheExtensionArmsTheResubscribe() {
    accounted = ["m-1|s-1", "m-2|s-1"]
    PendingE2eeFailureStore(container: fixture.container).append(messageId: "m-1", subscriberId: "s-1", code: "decrypt_failed")
    app.drainExtensionFailures()
    XCTAssertFalse(app.consumeResubscribe(), "a decrypt failure says nothing about the key the server holds")

    PendingE2eeFailureStore(container: fixture.container).append(messageId: "m-2", subscriberId: "s-1", code: "unknown_kid")
    app.drainExtensionFailures()
    XCTAssertTrue(app.consumeResubscribe(), "E17: the extension's unknown_kid re-sends the Subscribe too")
  }

  /// D12: a `no_key` the extension met with the key store unreadable (before first unlock) is reported, but is no
  /// evidence that the server seals to a key this device lacks.
  func testATransientNoKeyFromTheExtensionIsReportedButNeverArmsTheResubscribe() {
    accounted = ["m-1|s-1", "m-2|s-1"]
    PendingE2eeFailureStore(container: fixture.container)
      .append(messageId: "m-1", subscriberId: "s-1", code: "no_key", transient: true)
    app.drainExtensionFailures()
    XCTAssertEqual(sunk, ["m-1|s-1"])
    XCTAssertFalse(app.consumeResubscribe())

    PendingE2eeFailureStore(container: fixture.container).append(messageId: "m-2", subscriberId: "s-1", code: "no_key")
    app.drainExtensionFailures()
    XCTAssertTrue(app.consumeResubscribe())
  }

  /// A Subscribe that carried the withdraw ends the request too (its wipe clears the flag); a failed one does not.
  func testTheResubscribeFlagSurvivesAFailedSubscribeAndEndsWithTheWithdraw() {
    app.noteFailure(code: .unknownKid, transient: false)
    fixture.now += 2 * 3600  // far past the hour: nothing could re-arm it, so it must not be lost
    XCTAssertTrue(app.consumeResubscribe())
    XCTAssertTrue(app.consumeResubscribe(), "the Subscribe failed: no confirm ran")
    app.confirmWithdraw()
    XCTAssertFalse(app.consumeResubscribe())
  }

  // MARK: Keys a stored entry still needs (R3-7)

  private var heldKids: Set<String> {
    guard case .keys(let records) = stores.keyStore.heldKeys() else { return [] }
    return Set(records.map(\.kid))
  }

  /// The first key is rotated out; 15 days on it is past its 14-day grace, but a stored entry sealed to it keeps it.
  func testAStoredEntryKeepsThePreviousKeyPastItsGrace() throws {
    let sealedToOld = try fixture.inline()
    app.bind(appId: fixture.appId, userId: "user-1")
    fixture.now += 31 * 24 * 3600
    guard case .key(_, let newKid, _) = app.key(appId: fixture.appId) else { return XCTFail("expected a new key") }
    app.confirmKey(newKid)
    fixture.now += 15 * 24 * 3600

    app.storedEntries = { [] }
    XCTAssertEqual(heldKids, [newKid], "no entry needs it: gone after the grace")

    app.storedEntries = { [(id: "m-1", metadata: sealedToOld)] }
    XCTAssertEqual(heldKids, [newKid, fixture.kid], "an inline envelope names its kid")

    // A hint's fetched envelope names it through the kid index; the stored copy has no `enc` any more.
    stores.fetched.put(messageId: "m-2", envelope: fixture.envelope(try fixture.seal()))
    let hinted = fixture.visible(messageId: "m-2")
    app.storedEntries = { [(id: "m-2", metadata: hinted)] }
    XCTAssertEqual(heldKids, [newKid, fixture.kid])

    let unrelated = fixture.visible(messageId: "other")
    app.storedEntries = { [(id: "other", metadata: unrelated)] }
    XCTAssertEqual(heldKids, [newKid])
  }

  func testTheFailureOfAnAppSideOpenIsReportedOncePerMessage() throws {
    let info = userInfo(try foreignInline())
    app.reportFailure(userInfo: info)
    app.reportFailure(userInfo: info)
    XCTAssertEqual(sunk, ["m-1|s-1"])
    app.reportFailure(userInfo: ["sinch.push.message_id": "", "sinch.push.subscriber_id": "s"])
    XCTAssertEqual(sunk.count, 1)
  }

  // MARK: The retry (P10, P11)

  func testNothingIsFetchedAgainBeforeAHandlerIsWired() {
    stores.retry.add(messageId: "m-1", sid: "sid-1", token: "tok-1", source: "apns")
    app.drainRetries()
    XCTAssertTrue(fetcher.tokens.isEmpty)
    XCTAssertEqual(stores.retry.entries().count, 1, "nothing removed either")
  }

  func testAHintWhoseFetchFailedIsFetchedOnForegroundAndItsContentGoesToTheHandler() throws {
    stores.retry.add(messageId: "m-1", sid: "sid-1", token: "tok-1", source: "apns")
    fetcher.script("tok-1", .envelope(fixture.envelope(try fixture.seal(metadata: ["sinch.push.otp.code": "1"]))))
    app.onLateContent = { [unowned self] in self.late.append($0) }

    app.drainRetries()

    XCTAssertEqual(late.count, 1)
    XCTAssertEqual(late.first?.messageId, "m-1")
    XCTAssertEqual(late.first?.source, "apns")
    XCTAssertEqual(late.first?.copy.title, "Sealed")
    XCTAssertNil(late.first?.copy.metadata["sinch.push.otp.code"])
    XCTAssertTrue(stores.retry.entries().isEmpty, "removed once the handler took the content")
  }

  func testARetryableEndStaysAndATerminalEndIsDropped() {
    stores.retry.add(messageId: "m-r", sid: nil, token: "tok-r", source: "apns")
    stores.retry.add(messageId: "m-f", sid: nil, token: "tok-f", source: "apns")
    stores.fetched.putToken(messageId: "m-f", token: "tok-f")
    fetcher.script("tok-r", .retryable)
    fetcher.script("tok-f", .terminal)
    app.onLateContent = { [unowned self] in self.late.append($0) }

    app.drainRetries()

    XCTAssertTrue(late.isEmpty)
    XCTAssertEqual(stores.retry.entries().map(\.messageId), ["m-r"], "tried again on the next foreground")
    XCTAssertNil(stores.fetched.token(for: "m-f"), "a final answer ends the token's life")
  }

  func testAStoredHintWithNoEnvelopeIsFetchedAtLaunchAndItsEnvelopeKept() throws {
    let text = try fixture.seal()
    stores.fetched.putToken(messageId: "relay-1", token: "tok-relay")
    fetcher.script("tok-relay", .envelope(fixture.envelope(text)))
    app.onLateContent = { [unowned self] in self.late.append($0) }

    app.drainRetries()

    XCTAssertEqual(late.first?.source, "relay")
    XCTAssertNotNil(stores.fetched.envelope(for: "relay-1"), "R3-8: the list opens it on read")
    XCTAssertNil(stores.fetched.token(for: "relay-1"))
  }

  func testOnlyOneDrainRunsAtATime() throws {
    stores.retry.add(messageId: "m-1", sid: nil, token: "tok-1", source: "apns")
    fetcher.script("tok-1", .envelope(fixture.envelope(try fixture.seal())))
    app.onLateContent = { [unowned self] in self.late.append($0) }
    executor.holds = true

    app.drainRetries()
    app.drainRetries()
    executor.holds = false
    executor.runHeld()

    XCTAssertEqual(fetcher.tokens, ["tok-1"], "R3: a second drain would fetch the same entry twice")
    XCTAssertEqual(late.count, 1)
  }

  func testADrainThatRanAcrossALogoutHandsNothingOver() throws {
    stores.retry.add(messageId: "m-1", sid: nil, token: "tok-1", source: "apns")
    fetcher.script("tok-1", .envelope(fixture.envelope(try fixture.seal())))
    app.onLateContent = { [unowned self] in self.late.append($0) }
    executor.holds = true
    app.drainRetries()
    app.clear()
    executor.holds = false
    executor.runHeld()
    XCTAssertTrue(late.isEmpty)
    XCTAssertTrue(fetcher.tokens.isEmpty)
  }

  // MARK: Relay

  func testTheRelayOpensAnInlineEnvelopeIntoACopyAndKeepsTheFrameSealed() throws {
    let payload = try fixture.inline(metadata: ["k": "v"])
    guard case .opened(let copy, let duplicate) = app.openRelay(messageId: "m-1", metadata: payload) else {
      return XCTFail("expected opened")
    }
    XCTAssertFalse(duplicate)
    XCTAssertEqual(copy.title, "Sealed")
    XCTAssertEqual(copy.body, "Secret body")
    XCTAssertEqual(copy.metadata["k"], "v")
    XCTAssertNil(copy.metadata["title"], "the frame has fields of its own for these")
    XCTAssertNil(copy.metadata[E2eeKeys.enc])
    guard case .opened(_, let second) = app.openRelay(messageId: "m-1", metadata: payload) else { return XCTFail() }
    XCTAssertTrue(second)
  }

  func testTheRelayFallsBackToAStrippedCopyOnAFailureAndOnAHint() throws {
    guard case .failed(let copy, let code) = app.openRelay(messageId: "m-1", metadata: try foreignInline().merging([E2eeKeys.kid: "k"]) { $1 })
    else { return XCTFail("expected failed") }
    XCTAssertEqual(code, .unknownKid)
    XCTAssertNil(copy.title)
    XCTAssertNil(copy.metadata[E2eeKeys.enc])
    XCTAssertNil(copy.metadata[E2eeKeys.kid])

    guard case .hint(let hinted, let token) = app.openRelay(messageId: "m-2", metadata: fixture.hint(token: "tok-2")) else {
      return XCTFail("expected a hint")
    }
    XCTAssertEqual(token, "tok-2")
    XCTAssertNil(hinted.metadata[E2eeKeys.fetch])
    guard case .plain = app.openRelay(messageId: "m-3", metadata: fixture.visible()) else { return XCTFail("expected plain") }
  }

  func testAHintsTokenLeavesTheStoredFrameForAFile() {
    let stored = app.forStorage(messageId: "m-1", metadata: fixture.hint(token: "TOKEN-SECRET"))
    XCTAssertNil(stored[E2eeKeys.fetch])
    XCTAssertEqual(stores.fetched.token(for: "m-1"), "TOKEN-SECRET")
    let inline = ["sinch.push.enc": "ENV"]
    XCTAssertEqual(app.forStorage(messageId: "m-2", metadata: inline), inline)
    XCTAssertEqual(app.forStorage(messageId: "m-2",
      metadata: inline.merging([E2eeKeys.fetch: "mixed-token"]) { $1 }), inline)
    XCTAssertNil(stores.fetched.token(for: "m-2"), "inline ciphertext wins over the fetch hint")
  }

  func testAFetchedRelayHintKeepsItsEnvelopeAndAFailureGoesToTheRetrySet() throws {
    fetcher.script("tok-ok", .envelope(fixture.envelope(try fixture.seal())))
    fetcher.script("tok-bad", .retryable)
    var results: [E2eeRelayFetchResult] = []
    app.fetchRelayHint(messageId: "r-ok", metadata: fixture.hint(token: "tok-ok", messageId: "r-ok")) { results.append($0) }
    app.fetchRelayHint(messageId: "r-bad", metadata: fixture.hint(token: "tok-bad", messageId: "r-bad")) { results.append($0) }

    guard case .opened(let copy, _) = results[0] else { return XCTFail("expected opened") }
    XCTAssertEqual(copy.title, "Sealed")
    guard case .failed(let code) = results[1] else { return XCTFail("expected failed") }
    XCTAssertEqual(code, .fetchFailed)
    XCTAssertNotNil(stores.fetched.envelope(for: "r-ok"))
    let entry = stores.retry.entries().first
    XCTAssertEqual(entry?.messageId, "r-bad")
    XCTAssertEqual(entry?.source, "relay")
  }

  func testAFetchedRelayHintThatRanAcrossALogoutWritesNothing() throws {
    fetcher.script("tok-1", .envelope(fixture.envelope(try fixture.seal())))
    executor.holds = true
    var result: E2eeRelayFetchResult?
    app.fetchRelayHint(messageId: "r-1", metadata: fixture.hint(token: "tok-1", messageId: "r-1")) { result = $0 }
    app.clear()
    executor.runHeld()
    guard case .cancelled? = result else { return XCTFail("expected cancelled") }
    XCTAssertNil(stores.fetched.envelope(for: "r-1"))
  }

  func testThePendingListIsReadOpenedAndAnUnfetchedHintReadsAsItsFallback() throws {
    let inline = try fixture.inline(metadata: ["k": "v"])
    let hintText = try fixture.seal(title: "Fetched title")
    stores.fetched.put(messageId: "h-1", envelope: fixture.envelope(hintText))
    stores.fetched.putToken(messageId: "h-2", token: "tok")
    let items: [(id: String, metadata: [String: String])] = [
      ("a", inline), ("h-1", fixture.visible(["sinch.push.kid": "K"])), ("h-2", fixture.visible()), ("p", fixture.visible()),
    ]

    let read = app.reading(items)

    XCTAssertEqual(read[0]?.title, "Sealed")
    XCTAssertEqual(read[0]?.metadata["k"], "v")
    XCTAssertEqual(read[1]?.title, "Fetched title", "a stored hint opens from the envelope kept for it")
    XCTAssertNil(read[1]?.metadata["sinch.push.kid"])
    XCTAssertNotNil(read[2], "a hint that was never fetched is sealed all the same")
    XCTAssertNil(read[2]?.title, "its fallback")
    XCTAssertNil(read[3], "not sealed: the caller keeps it as it is")
    // A read never writes the `enc` set or reports.
    XCTAssertFalse(EncSet(container: fixture.container).contains(try E2eeEnvelope.parse(inline[E2eeKeys.enc]!).enc))
    XCTAssertTrue(sunk.isEmpty)
  }

  func testTheFetchedEnvelopesFollowThePendingList() {
    stores.fetched.put(messageId: "a", envelope: Data([1]))
    stores.fetched.put(messageId: "b", envelope: Data([2]))
    app.retainFetched(only: ["b"])
    XCTAssertEqual(stores.fetched.messageIds, ["b"])
  }

  func testTheExtensionsMarkMakesTheRelayCopyADuplicate() {
    XCTAssertFalse(app.apnsMarked(messageId: "m-1"))
    stores.sharedSeen.markSeen("m-1", channel: .apns)
    stores.sharedSeen.markSeen("m-2")
    XCTAssertTrue(app.apnsMarked(messageId: "m-1"))
    XCTAssertFalse(app.apnsMarked(messageId: "m-2"), "the app's own mark is not the extension's")
  }

  // MARK: Wipe

  func testAnotherUserWipesEverythingSealedForThePreviousOneAndMovesTheEpochFirst() throws {
    let epoch = app.identityEpoch
    app.bind(appId: fixture.appId, userId: "user-1")  // the same user: nothing happens
    XCTAssertEqual(wipes, 0)
    stores.encSet.insert([UInt8](repeating: 9, count: 32))
    stores.fetched.put(messageId: "a", envelope: Data([1]))
    stores.fetched.putToken(messageId: "b", token: "tok")
    stores.nseFailures.append(messageId: "c", subscriberId: "s", code: "stale")
    stores.retry.add(messageId: "d", sid: nil, token: "tok", source: "apns")
    stores.sharedSeen.markSeen("ext", channel: .apns)
    stores.sharedSeen.markSeen("mine")
    XCTAssertTrue(app.reportedFailures.markReported("c"))
    app.noteFailure(code: .noKey, transient: false)

    app.bind(appId: fixture.appId, userId: "someone-else")

    XCTAssertEqual(wipes, 1)
    XCTAssertGreaterThan(app.identityEpoch, epoch)
    XCTAssertFalse(stores.encSet.contains([UInt8](repeating: 9, count: 32)))
    XCTAssertTrue(stores.fetched.messageIds.isEmpty)
    XCTAssertTrue(stores.fetched.tokens().isEmpty)
    XCTAssertTrue(stores.nseFailures.take().isEmpty)
    XCTAssertTrue(stores.retry.entries().isEmpty)
    XCTAssertEqual(stores.sharedSeen.ids, ["mine"], "only the extension's marks go (F21)")
    XCTAssertTrue(app.reportedFailures.markReported("c"), "the once-per-id set is forgotten")
    XCTAssertFalse(app.consumeResubscribe())
    XCTAssertEqual(retryKeys.deletes, 1)
  }

  // MARK: Glue

  func testAtMostOneJsEventPerMessageId() {
    let a = [E2eeKeys.messageId: "m-1"]
    XCTAssertTrue(app.claimEvent(a))
    XCTAssertFalse(app.claimEvent(a))
    XCTAssertTrue(app.claimEvent([E2eeKeys.enc: "ENV"]), "an enc stands in when there is no id")
    XCTAssertFalse(app.claimEvent([E2eeKeys.enc: "ENV"]))
    XCTAssertTrue(app.claimEvent([:]))
    XCTAssertTrue(app.claimEvent([:]), "a push with neither always emits")
  }

  /// I3: a `willPresent` that sees the hint of a fetch already in flight asks for the replacement on completion; one
  /// that comes after the fetch ended records nothing.
  func testWillPresentAsksForTheReplacementOfAFetchAlreadyInFlight() {
    app.beginHintFetch(messageId: "m-1", replace: false)  // didReceiveRemoteNotification started it
    XCTAssertTrue(app.requestReplaceOnCompletion(messageId: "m-1"))
    XCTAssertTrue(app.finishHintFetch(messageId: "m-1"), "replace on completion")
    XCTAssertFalse(app.finishHintFetch(messageId: "m-1"), "the record is gone with the fetch")

    XCTAssertFalse(app.requestReplaceOnCompletion(messageId: "m-1"), "no fetch in flight: nothing recorded")
    XCTAssertFalse(app.finishHintFetch(messageId: "m-1"))

    app.beginHintFetch(messageId: "m-2", replace: false)
    XCTAssertFalse(app.finishHintFetch(messageId: "m-2"), "nobody asked: the tray keeps the fallback")
    app.beginHintFetch(messageId: "m-3", replace: true)  // willPresent started it
    XCTAssertTrue(app.finishHintFetch(messageId: "m-3"))
  }

  /// I4: the host's `identity` is kept in the retry entry, so the late `update` carries it.
  func testTheRetryEntryKeepsTheIdentityAndTheLateContentCarriesIt() throws {
    fetcher.script("tok-1", .retryable)
    var payload = fixture.hint(token: "tok-1", messageId: "m-1")
    payload["identity"] = "user-42"
    app.fetchHint(payload: payload) { _ in }
    XCTAssertEqual(stores.retry.entries().first?.identity, "user-42")

    fetcher.script("tok-1", .envelope(fixture.envelope(try fixture.seal())))
    app.onLateContent = { [unowned self] in self.late.append($0) }
    app.drainRetries()
    XCTAssertEqual(late.first?.identity, "user-42")
  }

  func testAnEntryWrittenBeforeTheIdentityExistedStillDecodes() throws {
    stores.retry.add(messageId: "m-old", sid: nil, token: "tok-old", source: "apns")
    XCTAssertNil(stores.retry.entries().first?.identity)
    let old = #"{"messageId":"m","token":"t","source":"apns","addedAt":1}"#
    let entry = try JSONDecoder().decode(E2eeFetchRetry.Entry.self, from: Data(old.utf8))
    XCTAssertNil(entry.identity)
  }

  func testChangingAppGroupsRevokesAuthorizationInTheOldGroup() throws {
    let old = try XCTUnwrap(directory)
    let new = old.appendingPathComponent("new-group")
    try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
    defaults.set("group.old", forKey: ReportCenter.appGroupDefaultsKey)
    let center = ReportCenter(
      defaults: defaults, sharedDirectory: { $0 == "group.old" ? old : new }, privateDirectory: { nil },
      makeUploader: { _, _, _ in UnusedReportUploader() })
    let runtime = E2eeApp(defaults: defaults, directory: center.e2eeDirectory, installationId: { nil },
                          platformCapable: { true })
    XCTAssertTrue(runtime.configureExtension(true))
    let oldKeys = E2eeKeyStore(directory: old, installationId: { nil })
    let lease = try XCTUnwrap(oldKeys.extensionGeneration)

    XCTAssertTrue(runtime.configureReportGroup("group.new", center: center))

    XCTAssertNil(E2eeKeyStore(directory: old, installationId: { nil }).extensionGeneration)
    XCTAssertTrue(oldKeys.retiredDeliveryGenerations.contains(lease))
    XCTAssertFalse(oldKeys.commitDelivery(generation: lease, requiresExtension: true) { XCTFail("stale NSE") })
    XCTAssertFalse(runtime.commitDelivery(generation: lease) { XCTFail("stale app handoff") })
    let newKeys = E2eeKeyStore(directory: new, installationId: { nil })
    XCTAssertNil(newKeys.extensionGeneration)
    XCTAssertTrue(runtime.configureExtension(true))
    XCTAssertNotNil(newKeys.extensionGeneration)
  }

  func testTheDeviceIsCapableOnlyWithAConfiguredExtensionAndASharedDirectory() {
    XCTAssertTrue(app.capable())
    app.extensionConfigured = false
    XCTAssertFalse(app.capable())
    let privateApp = E2eeApp(
      defaults: defaults, directory: { [directory] in (directory!, false) }, installationId: { nil }, platformCapable: { true })
    privateApp.extensionConfigured = true
    XCTAssertFalse(privateApp.capable(), "a key in an app-private directory could never be opened by the extension (K8)")
  }
}

private final class UnusedReportUploader: ReportScheduling {
  func upload(entries: [ReportEntry], session: SharedReportSession) -> Bool { false }
}
