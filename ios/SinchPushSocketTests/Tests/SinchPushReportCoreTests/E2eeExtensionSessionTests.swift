import Foundation
import UserNotifications
import XCTest

@testable import SinchPushReportCore

/// `E2eeExtensionSession`: the session of one request, ported from the native SDK's
/// `E2eeNotificationExtensionTests` (P8): the once guard, winner-only writes, the fetch-in-progress flag, the
/// App Group check before a fetch.
@available(iOS 17.0, macOS 14.0, *)
final class E2eeExtensionSessionTests: E2eeDirectoryTestCase {
  private var fixture: E2eeSealFixture!
  private var container: ReportContainer { fixture.container }

  override func setUpWithError() throws {
    try super.setUpWithError()
    fixture = try E2eeSealFixture(directory: directory)
    XCTAssertTrue(E2eeKeyStore(directory: directory, installationId: { nil }).configureDelivery(extensionEnabled: true))
  }

  private func content(_ payload: [String: String], title: String = "New message", body: String = "Open the app to read it")
    -> UNNotificationContent
  {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    var info: [AnyHashable: Any] = ["aps": ["alert": ["title": title, "body": body], "mutable-content": 1]]
    for (key, value) in payload { info[key] = value }
    content.userInfo = info
    content.categoryIdentifier = "chat"
    return content
  }

  private func environment(fetcher: FakeCancellableFetcher? = nil, fires: HardStopRecorder = HardStopRecorder())
    -> E2eeExtensionEnvironment
  {
    E2eeExtensionEnvironment(
      makeFetcher: { _ in fetcher ?? FakeCancellableFetcher(returning: nil) }, run: { $0() },
      after: { _, work in fires.schedule(work) }, nowSeconds: { [fixture] in fixture!.now }, log: { _ in })
  }

  @discardableResult
  private func receive(
    _ payload: [String: String], recorder: HandlerRecorder, fetcher: FakeCancellableFetcher? = nil,
    fires: HardStopRecorder = HardStopRecorder(), container: ReportContainer? = nil
  ) -> E2eeExtensionSession {
    let session = E2eeExtensionSession(
      original: content(payload), container: container ?? self.container,
      environment: environment(fetcher: fetcher, fires: fires), contentHandler: recorder.handler)
    session.start()
    return session
  }

  // MARK: Not sealed

  func testAPushThatIsNotSealedIsHandedBackUntouched() throws {
    let recorder = HandlerRecorder()
    let session = receive(fixture.visible(), recorder: recorder)

    XCTAssertEqual(recorder.contents.count, 1)
    XCTAssertEqual(try XCTUnwrap(recorder.contents.first).title, "New message")
    XCTAssertEqual(session.outcome, .notSealed)
  }

  // MARK: Opened

  func testAnInlineEnvelopeOpensIntoTheTitleBodyAndUserInfo() throws {
    let recorder = HandlerRecorder()
    let session = receive(try fixture.inline(metadata: ["uuid": "u-1"]), recorder: recorder)

    let opened = try XCTUnwrap(recorder.contents.first)
    XCTAssertEqual(opened.title, "Sealed")
    XCTAssertEqual(opened.body, "Secret body")
    XCTAssertEqual(session.outcome, .opened)
    let info = opened.userInfo
    XCTAssertNil(info["sinch.push.enc"])
    XCTAssertNil(info["sinch.push.kid"])
    XCTAssertEqual(info["sinch.push.dec"] as? String, "1")
    XCTAssertEqual(info["uuid"] as? String, "u-1")
    let aps = try XCTUnwrap(info["aps"] as? [String: Any])
    let alert = try XCTUnwrap(aps["alert"] as? [String: String])
    XCTAssertEqual(alert, ["title": "Sealed", "body": "Secret body"], "the bridge reads the same text")
    XCTAssertEqual(aps["mutable-content"] as? Int, 1)
    XCTAssertEqual(info[E2eeKeys.deliveryGeneration] as? String,
      E2eeKeyStore(directory: directory, installationId: { nil }).deliveryGeneration)
    XCTAssertEqual(opened.categoryIdentifier, "chat")
  }

  func testAnEmptyContentFieldKeepsTheFallbackText() throws {
    let recorder = HandlerRecorder()
    receive(try fixture.inline(title: "", body: ""), recorder: recorder)

    let opened = try XCTUnwrap(recorder.contents.first)
    XCTAssertEqual(opened.title, "New message")
    XCTAssertEqual(opened.body, "Open the app to read it")
  }

  /// K4, n4: the system persists `userInfo`, so the OTP code is not in it.
  func testTheOtpCodeNeverReachesTheUserInfoTheSystemPersists() throws {
    let recorder = HandlerRecorder()
    receive(
      try fixture.inline(metadata: ["sinch.push.kind": "otp", "sinch.push.otp.code": "123456"]), recorder: recorder)

    let content = try XCTUnwrap(recorder.contents.first)
    XCTAssertEqual(content.title, "New message")
    XCTAssertEqual(content.body, "Open the app to read it")
    let info = content.userInfo
    XCTAssertNil(info["title"])
    XCTAssertNil(info["body"])
    XCTAssertNil(info["imageUrl"])
    XCTAssertEqual(info["sinch.push.kind"] as? String, "otp")
    XCTAssertNil(info["sinch.push.otp.code"])
    XCTAssertFalse("\(info)".contains("123456"))
  }

  func testFallbackStripsTopLevelCodeAndMixedFetchToken() throws {
    let recorder = HandlerRecorder()
    receive(fixture.visible([E2eeKeys.enc: "bad", E2eeKeys.fetch: "bearer", E2eeDecryptor.otpCodeKey: "123456"]),
            recorder: recorder)
    let info = try XCTUnwrap(recorder.contents.first).userInfo
    XCTAssertNil(info[E2eeKeys.fetch])
    XCTAssertNil(info[E2eeDecryptor.otpCodeKey])
  }

  func testLogoutBetweenSuccessfulOpenAndExtensionCompletionReturnsOnlyFallback() throws {
    let recorder = HandlerRecorder()
    let keys = E2eeKeyStore(directory: directory, installationId: { nil })
    let originalGeneration = try XCTUnwrap(keys.deliveryGeneration)
    let payload = try fixture.inline()
    let envelope = try E2eeEnvelope.parse(XCTUnwrap(payload[E2eeKeys.enc]))
    var environment = self.environment()
    environment.log = { line in
      if line.contains("open nse ok") { XCTAssertTrue(keys.clear()) }
    }
    let session = E2eeExtensionSession(
      original: content(payload), container: container, environment: environment, contentHandler: recorder.handler)

    session.start()
    XCTAssertEqual(recorder.contents.count, 1)
    let returned = try XCTUnwrap(recorder.contents.first)
    XCTAssertEqual(returned.title, "New message")
    XCTAssertNil(returned.userInfo[E2eeKeys.deliveryGeneration])
    XCTAssertFalse(EncSet(container: container).contains(envelope.enc))
    XCTAssertFalse(SharedSeenStore(container: container).contains("m-1"))
    XCTAssertTrue(keys.retiredDeliveryGenerations.contains(originalGeneration))
  }

  func testAfterTheOpenTheEncIsInTheSharedSetAndTheMessageIdIsMarkedWithTheApnsChannel() throws {
    let recorder = HandlerRecorder()
    let payload = try fixture.inline()
    receive(payload, recorder: recorder)

    let enc = try XCTUnwrap(E2eeBase64Url.decode(try XCTUnwrap(payload[E2eeKeys.enc])))
    // The envelope text is header + enc + ciphertext: the `enc` is what the set holds.
    let parsed = try E2eeEnvelope.parse(try XCTUnwrap(payload[E2eeKeys.enc]))
    XCTAssertFalse(enc.isEmpty)
    XCTAssertTrue(EncSet(container: container).contains(parsed.enc))
    let seen = SharedSeenStore(container: container)
    XCTAssertTrue(seen.contains("m-1"))
    XCTAssertEqual(seen.channel(of: "m-1"), .apns)
  }

  func testTheSecondCopyOfAnEnvelopeStillShowsItsContent() throws {
    let first = HandlerRecorder()
    let second = HandlerRecorder()
    let payload = try fixture.inline()
    receive(payload, recorder: first)
    receive(payload, recorder: second)

    XCTAssertEqual(try XCTUnwrap(second.contents.first).title, "Sealed", "the extension cannot drop a notification (K14)")
  }

  // MARK: Failures

  /// A fresh container and the push of one failure case. Every case gets its own directory.
  private func failureCase(_ name: String) throws -> (container: ReportContainer, now: Int64, payload: [String: String]) {
    func directory(_ label: String) throws -> URL {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee-\(label)-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      addTeardownBlock { try? FileManager.default.removeItem(at: url) }
      return url
    }
    let f = try E2eeSealFixture(directory: try directory("case"))
    switch name {
    case "no_key":
      // The same push, in a directory that holds no key.
      return (ReportContainer(appGroup: "group.test", directory: try directory("bare")), f.now, try f.inline())
    case "bad_envelope":
      return (f.container, f.now, f.visible([E2eeKeys.enc: "!!!"]))
    case "unknown_kid":
      let other = try E2eeSealFixture(directory: try directory("other"), keySeed: 50)
      return (f.container, f.now, try other.inline())
    case "decrypt_failed":
      let text = try TestSealer.seal(
        publicKey: f.publicKey, appId: f.appId, installationId: "another-installation", sid: "sid-1",
        plaintext: Proto.content(title: "x", body: "y", sealedAt: f.now))
      return (f.container, f.now, f.visible([E2eeKeys.enc: text]))
    default:  // stale
      return (f.container, f.now, f.visible([E2eeKeys.enc: try f.seal(sealedAt: f.now - 1_000_000)]))
    }
  }

  func testEachFailureKeepsTheOriginalContentAndWritesNothingToTheEncSet() throws {
    for name in ["no_key", "bad_envelope", "unknown_kid", "decrypt_failed", "stale"] {
      let (container, now, payload) = try failureCase(name)
      let keys = E2eeKeyStore(directory: try XCTUnwrap(container.directory), installationId: { nil })
      XCTAssertTrue(keys.configureDelivery(extensionEnabled: true))
      let recorder = HandlerRecorder()
      let session = E2eeExtensionSession(
        original: content(payload), container: container,
        environment: E2eeExtensionEnvironment(
          makeFetcher: { _ in FakeCancellableFetcher(returning: nil) }, run: { $0() }, after: { _, _ in {} },
          nowSeconds: { now }, log: { _ in }),
        contentHandler: recorder.handler)
      session.start()

      let opened = try XCTUnwrap(recorder.contents.first, name)
      XCTAssertEqual(opened.title, "New message", name)
      XCTAssertEqual(opened.body, "Open the app to read it", name)
      XCTAssertNotNil(opened.userInfo["sinch.push.enc"], "the original, untouched: \(name)")
      XCTAssertEqual(session.outcome, .failed(code: name), name)
      if let enc = payload[E2eeKeys.enc], let parsed = try? E2eeEnvelope.parse(enc) {
        XCTAssertFalse(EncSet(container: container).contains(parsed.enc), name)
      }
      let failures = PendingE2eeFailureStore(container: container).take()
      XCTAssertEqual(failures.map(\.code), [name], name)
      XCTAssertEqual(failures.first?.messageId, "m-1")
      XCTAssertEqual(failures.first?.subscriberId, "s-1")
    }
  }

  // MARK: Fetch

  func testAHintIsFetchedWithTheTokenAndOpened() throws {
    let text = try fixture.seal()
    let fetcher = FakeCancellableFetcher(returning: fixture.envelope(text))
    let recorder = HandlerRecorder()

    let session = receive(fixture.hint(token: "tok-1"), recorder: recorder, fetcher: fetcher)

    XCTAssertEqual(fetcher.tokens, ["tok-1"])
    XCTAssertEqual(try XCTUnwrap(recorder.contents.first).title, "Sealed")
    XCTAssertNil(try XCTUnwrap(recorder.contents.first).userInfo["sinch.push.fetch"])
    XCTAssertEqual(session.outcome, .opened)
  }

  /// M2: the token of the hint is the credential, so an expired mirrored access token no longer matters.
  func testAHintOnlyNeedsTheReportBaseUrlNotALiveToken() throws {
    XCTAssertTrue(
      SharedReportSessionStore(directory: directory).save(
        SharedReportSession(accessToken: "eyJ.expired.token", reportBaseURL: "https://push.test")))
    let fetcher = FakeCancellableFetcher(returning: fixture.envelope(try fixture.seal()))

    receive(fixture.hint(), recorder: HandlerRecorder(), fetcher: fetcher)

    XCTAssertEqual(fetcher.tokens.count, 1)
  }

  func testAHintWithoutTheMirrorIsFetchFailedAtOnce() throws {
    SharedReportSessionStore(directory: directory).clear()
    let fetcher = FakeCancellableFetcher(returning: Data([1]))
    let recorder = HandlerRecorder()

    let session = receive(fixture.hint(), recorder: recorder, fetcher: fetcher)

    XCTAssertTrue(fetcher.tokens.isEmpty)
    XCTAssertEqual(session.outcome, .failed(code: "fetch_failed"))
    XCTAssertEqual(try XCTUnwrap(recorder.contents.first).title, "New message")
  }

  /// P8: no App Group, no shared mirror: nothing is fetched.
  func testAHintWithoutAnAppGroupIsNoKeyWithoutAFetch() throws {
    let fetcher = FakeCancellableFetcher(returning: fixture.envelope(try fixture.seal()))
    let privateContainer = ReportContainer(appGroup: nil, directory: directory)

    let session = receive(fixture.hint(), recorder: HandlerRecorder(), fetcher: fetcher, container: privateContainer)

    XCTAssertTrue(fetcher.tokens.isEmpty)
    XCTAssertEqual(session.outcome, .failed(code: "no_key"))
  }

  func testAFailedFetchLeavesTheFallbackAndKeepsTheFailureForTheApp() throws {
    let session = receive(fixture.hint(), recorder: HandlerRecorder(), fetcher: FakeCancellableFetcher(returning: nil))

    XCTAssertEqual(session.outcome, .failed(code: "fetch_failed"))
    XCTAssertEqual(PendingE2eeFailureStore(container: container).take().map(\.code), ["fetch_failed"])
  }

  func testFailedFetchReturnsAProtectedReferenceTheAppCanRecover() throws {
    let recorder = HandlerRecorder()
    let payload = fixture.hint(token: "live-bearer")
    receive(payload, recorder: recorder)

    let info = try XCTUnwrap(recorder.contents.first?.userInfo)
    XCTAssertNil(info[E2eeKeys.fetch])
    XCTAssertNotNil(info[E2eeKeys.fetchReference])

    let suite = "e2ee-reference-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let app = E2eeApp(
      defaults: defaults, directory: { [directory] in (directory!, true) }, installationId: { nil },
      now: { [fixture] in Date(timeIntervalSince1970: Double(fixture!.now)) }, platformCapable: { true })
    XCTAssertTrue(app.configureExtension(true))
    guard case .hint(let stripped, let token) = app.prepare(info) else { return XCTFail("expected recoverable hint") }
    XCTAssertEqual(token, "live-bearer")
    XCTAssertNil(stripped[E2eeKeys.fetchReference])

    var wrongSubscriber = info
    wrongSubscriber[E2eeKeys.subscriberId] = "different-subscriber"
    guard case .failed = app.prepare(wrongSubscriber) else { return XCTFail("reference must be bound to the push") }

    XCTAssertTrue(app.configureExtension(false))
    XCTAssertTrue(app.configureWithoutExtension(true))
    guard case .failed = app.prepare(info) else { return XCTFail("retired reference must be unusable") }
  }

  func testExtensionRequiresAppAuthorizationEvenWithAReadableKey() throws {
    let keys = E2eeKeyStore(directory: directory, installationId: { nil })
    XCTAssertTrue(keys.configureDelivery(extensionEnabled: false))
    let recorder = HandlerRecorder()
    let session = receive(try fixture.inline(), recorder: recorder)

    XCTAssertNil(keys.extensionGeneration)
    XCTAssertEqual(session.outcome, .failed(code: "no_key"))
    XCTAssertEqual(recorder.contents.first?.title, "New message")
    XCTAssertTrue(PendingE2eeFailureStore(container: container).take().isEmpty)
  }

  /// H6: nothing could open the result, so nothing is fetched.
  func testAHintToADeviceWithNoKeyIsNoKeyBeforeAnyFetch() throws {
    let bare = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee-bare-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: bare) }
    XCTAssertTrue(
      SharedReportSessionStore(directory: bare).save(
        SharedReportSession(accessToken: "jwt", reportBaseURL: "https://push.test")))
    let fetcher = FakeCancellableFetcher(returning: Data([1]))

    let session = receive(
      fixture.hint(), recorder: HandlerRecorder(), fetcher: fetcher,
      container: ReportContainer(appGroup: "group.test", directory: bare))

    XCTAssertTrue(fetcher.tokens.isEmpty)
    XCTAssertEqual(session.outcome, .failed(code: "no_key"))
  }

  // MARK: The once guard and the budget

  func testTimeWillExpireHandsBackTheFallbackAndCancelsTheFetch() throws {
    let fetcher = FakeCancellableFetcher(returning: Data([1]), gated: true)
    let recorder = HandlerRecorder()
    let started = expectation(description: "fetch started")
    let blocking = BlockingRunner(started: started)
    let session = E2eeExtensionSession(
      original: content(fixture.hint()), container: container,
      environment: E2eeExtensionEnvironment(
        makeFetcher: { _ in fetcher }, run: { blocking.run($0) }, after: { _, _ in {} },
        nowSeconds: { [fixture] in fixture!.now }, log: { _ in }),
      contentHandler: recorder.handler)
    session.start()
    wait(for: [started], timeout: 5)
    waitForFetchToStart(fetcher)

    session.timeWillExpire()
    blocking.waitUntilDone()

    XCTAssertEqual(recorder.contents.count, 1)
    XCTAssertEqual(try XCTUnwrap(recorder.contents.first).title, "New message")
    XCTAssertTrue(fetcher.cancelled)
    XCTAssertEqual(session.outcome, .failed(code: "fetch_failed"))
  }

  /// P8, K7: the hard stop wins; the open that finishes later (the fetch answers after all) records nothing: no `enc`,
  /// no `apns` mark, no second failure. The app then treats the push as unseen and shows the content itself.
  func testTheHardStopHandsBackTheFallbackOnceAndALateOpenWritesNothing() throws {
    let fires = HardStopRecorder()
    let text = try fixture.seal()
    let fetcher = FakeCancellableFetcher(returning: fixture.envelope(text), gated: true)
    let recorder = HandlerRecorder()
    let started = expectation(description: "fetch started")
    let blocking = BlockingRunner(started: started)
    let session = E2eeExtensionSession(
      original: content(fixture.hint()), container: container,
      environment: E2eeExtensionEnvironment(
        makeFetcher: { _ in fetcher }, run: { blocking.run($0) }, after: { _, work in fires.schedule(work) },
        nowSeconds: { [fixture] in fixture!.now }, log: { _ in }),
      contentHandler: recorder.handler)
    session.start()
    wait(for: [started], timeout: 5)
    waitForFetchToStart(fetcher)

    // The hard stop does not cancel the answer: it comes after the content handler ran.
    fires.fire()
    fetcher.release()
    blocking.waitUntilDone()

    XCTAssertEqual(recorder.contents.count, 1, "exactly once under the race")
    XCTAssertEqual(try XCTUnwrap(recorder.contents.first).title, "New message")
    XCTAssertEqual(session.outcome, .failed(code: "fetch_failed"), "an expiry that interrupted a fetch")
    let parsed = try E2eeEnvelope.parse(text)
    XCTAssertFalse(EncSet(container: container).contains(parsed.enc), "a late open records no `enc`")
    XCTAssertFalse(SharedSeenStore(container: container).contains("m-1"), "and no shown-message mark")
    XCTAssertEqual(PendingE2eeFailureStore(container: container).take().map(\.code), ["fetch_failed"], "one failure, the clock's")
  }

  /// R12: an expiry that interrupts a fetch is `fetch_failed`; one that finds no fetch running is `decrypt_failed`.
  func testAnExpiryWithNoFetchInProgressIsDecryptFailed() throws {
    let recorder = HandlerRecorder()
    let held = HeldWork()
    let session = E2eeExtensionSession(
      original: content(try fixture.inline()), container: container,
      environment: E2eeExtensionEnvironment(
        makeFetcher: { _ in FakeCancellableFetcher(returning: nil) }, run: { held.hold($0) }, after: { _, _ in {} },
        nowSeconds: { [fixture] in fixture!.now }, log: { _ in }),
      contentHandler: recorder.handler)
    session.start()

    session.timeWillExpire()

    XCTAssertEqual(session.outcome, .failed(code: "decrypt_failed"), "the open itself did not finish in time")
    XCTAssertEqual(PendingE2eeFailureStore(container: container).take().map(\.code), ["decrypt_failed"])
    XCTAssertEqual(try XCTUnwrap(recorder.contents.first).title, "New message")

    // The held open runs after the expiry: it records nothing and calls nothing (K7).
    held.runAll()
    XCTAssertEqual(recorder.contents.count, 1)
    XCTAssertTrue(PendingE2eeFailureStore(container: container).take().isEmpty)
    XCTAssertFalse(SharedSeenStore(container: container).contains("m-1"))
  }

  func testTheHardStopWithNoFetchInProgressIsDecryptFailedToo() throws {
    let fires = HardStopRecorder()
    let held = HeldWork()
    let session = E2eeExtensionSession(
      original: content(try fixture.inline()), container: container,
      environment: E2eeExtensionEnvironment(
        makeFetcher: { _ in FakeCancellableFetcher(returning: nil) }, run: { held.hold($0) },
        after: { _, work in fires.schedule(work) }, nowSeconds: { [fixture] in fixture!.now }, log: { _ in }),
      contentHandler: { _ in })
    session.start()

    fires.fire()

    XCTAssertEqual(session.outcome, .failed(code: "decrypt_failed"))
  }

  func testTheHandlerRunsExactlyOnceWhenTimeWillExpireComesAfterAnOpen() throws {
    let recorder = HandlerRecorder()
    let session = receive(try fixture.inline(), recorder: recorder)

    session.timeWillExpire()
    session.timeWillExpire()

    XCTAssertEqual(recorder.contents.count, 1)
    XCTAssertEqual(session.outcome, .opened)
  }

  func testTwoSessionsAtOnceShareNothing() throws {
    let a = HandlerRecorder()
    let b = HandlerRecorder()
    let sessionA = receive(try fixture.inline(), recorder: a)
    let sessionB = receive(fixture.visible(), recorder: b)

    XCTAssertEqual(sessionA.outcome, .opened)
    XCTAssertEqual(sessionB.outcome, .notSealed)
    XCTAssertEqual(a.contents.count, 1)
    XCTAssertEqual(b.contents.count, 1)
    XCTAssertEqual(try XCTUnwrap(b.contents.first).title, "New message")
  }

  func testNothingTheExtensionLogsHoldsAnEnvelopeAKeyOrAToken() throws {
    let logged = LogBox()
    let text = try fixture.seal()
    let fetcher = FakeCancellableFetcher(returning: fixture.envelope(text))
    let env = E2eeExtensionEnvironment(
      makeFetcher: { _ in fetcher }, run: { $0() }, after: { _, _ in {} }, nowSeconds: { [fixture] in fixture!.now },
      log: { logged.add($0) })

    E2eeExtensionSession(original: content(try fixture.inline()), container: container, environment: env, contentHandler: { _ in })
      .start()
    E2eeExtensionSession(
      original: content(fixture.hint(token: "tok-SECRET", messageId: "m-2")), container: container, environment: env,
      contentHandler: { _ in }
    ).start()

    let all = logged.lines.joined(separator: "\n")
    XCTAssertFalse(logged.lines.isEmpty)
    XCTAssertFalse(all.contains(text))
    XCTAssertFalse(all.contains("tok-SECRET"))
    XCTAssertFalse(all.contains(fixture.kid))
  }

  private func waitForFetchToStart(_ fetcher: FakeCancellableFetcher) {
    let deadline = Date().addingTimeInterval(5)
    while fetcher.tokens.isEmpty, Date() < deadline { usleep(1_000) }
  }
}
