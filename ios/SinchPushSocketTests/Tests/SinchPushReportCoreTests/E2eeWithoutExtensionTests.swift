import CryptoKit
import Foundation
import XCTest

@testable import SinchPushReportCore

// H19, E2EE without a notification service extension: ported from the native SDK's `E2eeWithoutExtensionModeTests` and
// `E2eeDeliveredSweepTests`. What is not here: the parts of those suites that test native-only objects (the push object's
// tap handler, the OTP coordinator, the SwiftUI lab); RN's glue is tested through its seams
// (`PushPresentationDecider`, `SocketNotificationSpec`, the sweeper's closures).

/// The notification centre the sweep lists and edits.
private final class FakeCentre: E2eeDeliveredNotificationCentre {
  private let lock = NSLock()
  private var stored: [E2eeDeliveredEntry] = []
  private var listed = 0
  private var removedIds: [String] = []
  /// Runs before the n-th listing is answered (1-based): where a test dismisses or logs out "meanwhile".
  var beforeListing: (Int) -> Void = { _ in }

  var entries: [E2eeDeliveredEntry] {
    get { lock.e2eeLocked { stored } }
    set { lock.e2eeLocked { stored = newValue } }
  }
  var listings: Int { lock.e2eeLocked { listed } }
  var removed: [String] { lock.e2eeLocked { removedIds } }

  func allDelivered(completion: @escaping ([E2eeDeliveredEntry]) -> Void) {
    let number = lock.e2eeLocked { () -> Int in
      listed += 1
      return listed
    }
    // Like the system: the answer arrives on another queue.
    DispatchQueue.global().async { [self] in
      beforeListing(number)
      completion(entries)
    }
  }

  func removeDelivered(identifiers: [String]) {
    lock.e2eeLocked {
      removedIds += identifiers
      stored.removeAll { identifiers.contains($0.identifier) }
    }
  }

  func dismiss(_ identifier: String) {
    lock.e2eeLocked { stored.removeAll { $0.identifier == identifier } }
  }
}

/// An executor that runs fetches together, so the sweep's own bound is what limits them.
private final class ConcurrentExecutor: E2eeFetchExecuting {
  private let queue = DispatchQueue(label: "test.fetch", attributes: .concurrent)
  func submit(_ work: @escaping () -> Void) { queue.async(execute: work) }
}

@available(iOS 17.0, macOS 14.0, *)
final class E2eeWithoutExtensionTests: E2eeDirectoryTestCase {
  fileprivate var fixture: E2eeSealFixture!
  private var privateDirectory: URL!
  private var defaults: UserDefaults!
  private var fetcher: ScriptedFetcher!
  private var executor: E2eeFetchExecuting!
  private var retryKeys: FixedSecretKey!
  private var app: E2eeApp!
  private var centre: FakeCentre!
  private var sweeper: E2eeDeliveredSweeper!
  private var sunk: [String] = []
  private var late: [E2eeLateContent] = []
  private let lock = NSLock()
  private var decided: [String] = []
  private var posted: [E2eeSweepReplacement] = []
  private var otpMetadata: [[String: String]] = []
  /// Ids another channel delivered already (the decider answers `false`).
  private var copies: Set<String> = []
  private var otpIds: Set<String> = []
  private var protectedData = true
  private var subscriber: String?

  override func setUpWithError() throws {
    try super.setUpWithError()
    privateDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee-private-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: privateDirectory, withIntermediateDirectories: true)
    fixture = try E2eeSealFixture(directory: directory)
    defaults = try XCTUnwrap(UserDefaults(suiteName: "e2ee-sweep-\(UUID().uuidString)"))
    fetcher = ScriptedFetcher()
    executor = InlineExecutor()
    retryKeys = FixedSecretKey()
    centre = FakeCentre()
    app = makeApp(defaults: defaults)
    sweeper = makeSweeper(app)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: privateDirectory)
    try super.tearDownWithError()
  }

  /// `shared: false`: no App Group, so the extension mode is out of reach and the opt-in decides.
  private func makeApp(
    shared: Bool = false, extensionConfigured: Bool = false, withoutExtension: Bool = true, platformCapable: Bool = true,
    defaults suite: UserDefaults? = nil
  ) -> E2eeApp {
    // Every app has its own flags unless the test shares a suite: the flags are persisted in it.
    let defaults = suite ?? UserDefaults(suiteName: "e2ee-sweep-\(UUID().uuidString)")!
    let app = E2eeApp(
      defaults: defaults, directory: { [directory] in (directory!, shared) }, privateDirectory: { [privateDirectory] in privateDirectory },
      installationId: { [fixture] in fixture!.installationId }, makeFetcher: { [unowned self] _ in self.fetcher },
      executor: executor, retryKeys: retryKeys, now: { [unowned self] in Date(timeIntervalSince1970: Double(self.fixture.now)) },
      platformCapable: { platformCapable })
    app.extensionConfigured = extensionConfigured
    app.withoutExtensionConfigured = withoutExtension
    app.failureSink = { [unowned self] message, subscriber in self.lock.e2eeLocked { self.sunk.append("\(message)|\(subscriber)") } }
    app.onLateContent = { [unowned self] in self.late.append($0) }
    return app
  }

  private func makeSweeper(_ app: E2eeApp) -> E2eeDeliveredSweeper {
    E2eeDeliveredSweeper(
      app: app, centre: { [unowned self] in self.centre },
      decide: { [unowned self] _, identifier in
        self.lock.e2eeLocked { self.decided.append(identifier) }
        return !self.copies.contains(identifier)
      },
      routeOtp: { [unowned self] metadata in
        guard let id = metadata[E2eeKeys.messageId], self.otpIds.contains(id) else { return false }
        self.lock.e2eeLocked { self.otpMetadata.append(metadata) }
        return true
      },
      currentSubscriberId: { [unowned self] in self.subscriber },
      post: { [unowned self] replacement in self.lock.e2eeLocked { self.posted.append(replacement) } },
      isProtectedDataAvailable: { [unowned self] in self.protectedData })
  }

  private var stores: E2eeApp.Stores { app.stores()! }

  private func runSweep() {
    let done = expectation(description: "sweep ended")
    sweeper.sweep { done.fulfill() }
    wait(for: [done], timeout: 10)
  }

  private func fallback(
    _ payload: [String: String], identifier: String = UUID().uuidString, category: String = "chat", thread: String = "t",
    date: Date? = nil
  ) -> E2eeDeliveredEntry {
    var info: [AnyHashable: Any] = ["aps": ["alert": ["title": "New message", "body": "Open the app to read it"]]]
    for (key, value) in payload { info[key] = value }
    return E2eeDeliveredEntry(
      identifier: identifier, userInfo: info, categoryIdentifier: category, threadIdentifier: thread, date: date)
  }

  private func hintEnvelope(token: String, messageId: String, title: String = "Sealed") throws {
    fetcher.script(token, .envelope(fixture.envelope(try fixture.seal(title: title))))
    _ = messageId
  }

  // MARK: The mode

  func testTheModeForEveryCombinationOfTheFlagsTheAppGroupAndThePlatform() {
    // (extension flag, without-extension flag, App Group, iOS 17) -> mode
    let table: [(Bool, Bool, Bool, Bool, E2eeMode)] = [
      (false, false, false, true, .off),
      (false, false, true, true, .off),
      (true, false, true, true, .notificationExtension),
      (true, false, false, true, .off),  // the extension flag needs an App Group
      (false, true, false, true, .appOnly),
      (false, true, true, true, .appOnly),  // a host with an App Group for its reports, and no extension
      (true, true, true, true, .notificationExtension),  // the extension wins
      (true, true, false, true, .appOnly),  // no App Group: the extension flag cannot work, the opt-in decides
      (false, true, false, false, .off),  // below iOS 17: no HPKE, no key
      (true, true, true, false, .off),
    ]
    for (extensionFlag, optIn, group, platform, expected) in table {
      let app = makeApp(shared: group, extensionConfigured: extensionFlag, withoutExtension: optIn, platformCapable: platform)
      XCTAssertEqual(app.mode(), expected, "ext=\(extensionFlag) optIn=\(optIn) group=\(group) ios17=\(platform)")
      XCTAssertEqual(app.capable(), expected != .off)
    }
  }

  func testTheOptInIsOffByDefaultAndPersisted() throws {
    let defaults = try XCTUnwrap(UserDefaults(suiteName: "e2ee-flags-\(UUID().uuidString)"))
    let fresh = E2eeApp(
      defaults: defaults, directory: { [directory] in (directory!, false) }, installationId: { nil }, platformCapable: { true })
    XCTAssertFalse(fresh.withoutExtensionConfigured)
    XCTAssertEqual(fresh.mode(), .off)
    fresh.withoutExtensionConfigured = true
    let again = E2eeApp(
      defaults: defaults, directory: { [directory] in (directory!, false) }, installationId: { nil }, platformCapable: { true })
    XCTAssertEqual(again.mode(), .appOnly, "a background relaunch knows it before JS configures anything")
  }

  func testAKeyIsRegisteredInTheOptInModeWithoutAnExtensionOrAnAppGroup() {
    app.bind(appId: fixture.appId, userId: "user-9")
    guard case .key = app.key(appId: fixture.appId) else { return XCTFail("expected a key") }
    app.withoutExtensionConfigured = false
    app.stores()?.keyStore.clear()
    app.bind(appId: fixture.appId, userId: "user-9")
    guard case .noKey = app.key(appId: fixture.appId) else { return XCTFail("no flag, no key") }
  }

  func testDroppingTheOptInOfARegisteredDeviceSendsTheWithdraw() {
    app.bind(appId: fixture.appId, userId: "user-1")
    guard case .key(_, let kid, _) = app.key(appId: fixture.appId) else { return XCTFail("expected a key") }
    app.confirmKey(kid)
    app.withoutExtensionConfigured = false
    guard case .withdraw = app.key(appId: fixture.appId) else { return XCTFail("F9: a dropped flag is a withdraw") }
  }

  // MARK: Where the key lives

  func testTheKeyOfTheOptInModeLivesInThePrivateDirectoryOnlyAfterTheMove() throws {
    let group = directory.appendingPathComponent("e2ee-keys.json")
    let own = privateDirectory.appendingPathComponent("e2ee-keys.json")
    XCTAssertTrue(FileManager.default.fileExists(atPath: group.path), "the fixture registered it in the group, as the extension mode would")

    // Readable before it moved: a read looks in the other place too.
    guard case .keys(let before) = stores.keyStore.heldKeys() else { return XCTFail("expected keys") }
    XCTAssertEqual(before.map(\.kid), [fixture.kid])

    app.moveKeysToPreferred()
    XCTAssertTrue(FileManager.default.fileExists(atPath: own.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: group.path), "the old home goes")
    guard case .keys(let after) = stores.keyStore.heldKeys() else { return XCTFail("expected keys") }
    XCTAssertEqual(after.map(\.kid), [fixture.kid], "the key the server holds stays the one the device opens with")
  }

  func testTheExtensionsOwnStoreNeverLooksInThePrivateDirectory() {
    app.moveKeysToPreferred()
    let extensionStore = E2eeKeyStore(directory: directory, installationId: { [fixture] in fixture!.installationId }, capable: { true })
    guard case .keys(let held) = extensionStore.heldKeys() else { return XCTFail("expected keys") }
    XCTAssertTrue(held.isEmpty, "the extension finds no key in the opt-in mode: its no_key is dropped by the app")
  }

  func testSwitchingBackToTheExtensionModeMovesTheKeyBack() {
    app.moveKeysToPreferred()
    let extensionApp = makeApp(shared: true, extensionConfigured: true, withoutExtension: false)
    extensionApp.moveKeysToPreferred()
    XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("e2ee-keys.json").path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: privateDirectory.appendingPathComponent("e2ee-keys.json").path))
    guard case .keys(let held) = extensionApp.stores()!.keyStore.heldKeys() else { return XCTFail("expected keys") }
    XCTAssertEqual(held.map(\.kid), [fixture.kid])
  }

  func testMovingWithKeysInBothPlacesKeepsThePreferredOneAndDropsTheStaleCopy() throws {
    app.moveKeysToPreferred()
    let own = privateDirectory.appendingPathComponent("e2ee-keys.json")
    let group = directory.appendingPathComponent("e2ee-keys.json")
    try FileManager.default.copyItem(at: own, to: group)  // a crash between the copy and the removal
    app.moveKeysToPreferred()
    XCTAssertTrue(FileManager.default.fileExists(atPath: own.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: group.path))
  }

  func testMovingWithNoKeysDoesNothingAndAMoveBelowTheHpkeFloorTouchesNothing() {
    let empty = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee-empty-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: empty) }
    let bare = E2eeApp(
      defaults: defaults, directory: { (empty, false) }, privateDirectory: { [privateDirectory] in privateDirectory },
      installationId: { nil }, platformCapable: { true })
    bare.withoutExtensionConfigured = true
    bare.moveKeysToPreferred()
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: empty.path).filter { $0.hasPrefix("e2ee-keys") }, [])

    let old = makeApp(platformCapable: false)
    old.moveKeysToPreferred()
    XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("e2ee-keys.json").path))
  }

  func testALogoutWipesTheKeyFromBothPlaces() {
    app.moveKeysToPreferred()
    app.clear()
    XCTAssertFalse(FileManager.default.fileExists(atPath: privateDirectory.appendingPathComponent("e2ee-keys.json").path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("e2ee-keys.json").path))
  }

  func testWithoutAnAppGroupThereIsOnlyOnePlaceAndNothingMoves() throws {
    let both = directory!
    let single = E2eeKeyStore(
      directory: both, installationId: { [fixture] in fixture!.installationId }, capable: { true }, privateDirectory: both,
      location: { .appPrivate }, readsAlternate: true)
    single.moveToPreferred()
    guard case .keys(let held) = single.heldKeys() else { return XCTFail("expected keys") }
    XCTAssertEqual(held.map(\.kid), [fixture.kid])
    XCTAssertTrue(FileManager.default.fileExists(atPath: both.appendingPathComponent("e2ee-keys.json").path))
  }

  // MARK: Extension failures (R8)

  func testInTheOptInModeTheNoKeyFailuresOfAStaleExtensionAreDroppedNotReportedAndNeverArmTheResend() {
    let failures = PendingE2eeFailureStore(container: fixture.container)
    failures.append(messageId: "m-1", subscriberId: "s-1", code: "no_key")
    failures.append(messageId: "m-2", subscriberId: "s-1", code: "decrypt_failed")
    app.deliveredAccounted = { _, _ in true }
    app.drainExtensionFailures()
    XCTAssertEqual(sunk, ["m-2|s-1"], "only the failure that says something about the push is reported")
    XCTAssertFalse(app.consumeResubscribe())
    XCTAssertTrue(stores.nseFailures.take { _ in true }.isEmpty, "the dropped entry is gone, not kept for later")
  }

  func testWithTheExtensionAnExtensionNoKeyFailureIsStillReported() {
    let extensionApp = makeApp(shared: true, extensionConfigured: true, withoutExtension: false)
    extensionApp.deliveredAccounted = { _, _ in true }
    PendingE2eeFailureStore(container: fixture.container).append(messageId: "m-1", subscriberId: "s-1", code: "no_key")
    extensionApp.drainExtensionFailures()
    XCTAssertEqual(sunk, ["m-1|s-1"])
    XCTAssertTrue(extensionApp.consumeResubscribe())
  }

  // MARK: The sweep

  func testTheSweepReplacesAnInlineFallbackUnderItsOwnIdentifierKeepingCategoryAndThread() throws {
    let id = UUID().uuidString
    centre.entries = [fallback(try fixture.inline(metadata: ["k": "v"]), identifier: id, category: "chat", thread: "thread-1")]
    runSweep()

    XCTAssertEqual(decided, [id], "DELIVERED is decided first, from the visible keys")
    XCTAssertEqual(posted.count, 1)
    let post = try XCTUnwrap(posted.first)
    XCTAssertEqual(post.identifier, id)
    XCTAssertEqual(post.messageId, "m-1")
    XCTAssertEqual(post.categoryIdentifier, "chat")
    XCTAssertEqual(post.threadIdentifier, "thread-1")
    XCTAssertEqual(post.copy.title, "Sealed")
    XCTAssertEqual(post.copy.body, "Secret body")
    XCTAssertEqual(post.copy.metadata["k"], "v")
    for key in [E2eeKeys.enc, E2eeKeys.fetch, E2eeKeys.kid, E2eeKeys.dec] {
      XCTAssertNil(post.copy.metadata[key], key)
    }
    XCTAssertEqual(centre.listings, 2, "one listing opens the batch and one more closes it (I5)")
  }

  func testTheSweepFindsAnEntryWhoseIdentifierIsTheMessageId() throws {
    var payload = try fixture.inline()
    payload.removeValue(forKey: E2eeKeys.messageId)
    payload["sinch.push.other"] = "x"
    centre.entries = [fallback(payload, identifier: "m-collapse")]
    runSweep()
    XCTAssertEqual(posted.first?.identifier, "m-collapse")
    XCTAssertEqual(posted.first?.messageId, "m-collapse", "the apns-collapse-id names the message when no id is in the payload")
  }

  func testTheSweepNeverTouchesTheRelaysOwnNotificationsItsOwnReplacementsOrPlainPushes() throws {
    var own = fallback(try fixture.inline(messageId: "m-own"), identifier: "m-own")
    own.isOwnLocalPost = true
    centre.entries = [own, fallback(fixture.visible(messageId: "m-plain"))]
    runSweep()
    XCTAssertTrue(decided.isEmpty)
    XCTAssertTrue(posted.isEmpty)
    XCTAssertEqual(centre.listings, 1)
  }

  func testTheSweepFetchesAHintAndReplacesItsEntryAndClearsItsRetryEntry() throws {
    try hintEnvelope(token: "tok-1", messageId: "m-1", title: "Fetched")
    stores.retry.add(messageId: "m-1", sid: "sid-1", token: "tok-1", source: "apns")
    let id = UUID().uuidString
    centre.entries = [fallback(fixture.hint(token: "tok-1"), identifier: id)]
    runSweep()

    XCTAssertEqual(fetcher.tokens, ["tok-1"])
    XCTAssertEqual(posted.first?.copy.title, "Fetched")
    XCTAssertEqual(posted.first?.identifier, id)
    XCTAssertTrue(stores.retry.entries().isEmpty, "R4: the hint is done, the foreground retry must not fetch it again")
  }

  func testADuplicateEnvelopeIsStillReplaced() throws {
    let payload = try fixture.inline()
    _ = app.prepare(payload)  // another path opened it first: its `enc` is in the set
    centre.entries = [fallback(payload)]
    runSweep()
    XCTAssertEqual(posted.count, 1, "H12: a silent update of the one entry is not a second banner")
  }

  func testAMessageAnotherChannelDeliveredAlreadyIsLeftToThatChannelAndItsFallbackGoes() throws {
    let id = UUID().uuidString
    copies = [id]
    centre.entries = [fallback(try fixture.inline(), identifier: id)]
    runSweep()
    XCTAssertEqual(centre.removed, [id], "R13: the relay's copy has the real text")
    XCTAssertTrue(posted.isEmpty)
    XCTAssertTrue(sunk.isEmpty)
    XCTAssertEqual(centre.listings, 1, "nothing was opened, so there is nothing to close the batch for")
  }

  func testNothingSweepsOutsideTheOptInMode() throws {
    for other in [
      makeApp(shared: true, extensionConfigured: true, withoutExtension: false),
      makeApp(withoutExtension: false),
      makeApp(platformCapable: false),
    ] {
      centre.entries = [fallback(try fixture.inline())]
      let sweeper = makeSweeper(other)
      let done = expectation(description: "ended")
      sweeper.sweep { done.fulfill() }
      wait(for: [done], timeout: 5)
    }
    XCTAssertEqual(centre.listings, 0)
    XCTAssertTrue(posted.isEmpty)
  }

  func testNothingSweepsWhileTheProtectedDataIsUnavailableAndTheNextSweepDoesIt() throws {
    centre.entries = [fallback(try fixture.inline())]
    protectedData = false
    runSweep()
    XCTAssertEqual(centre.listings, 0, "R6: every open would fail as no_key before the first unlock")
    protectedData = true
    runSweep()
    XCTAssertEqual(posted.count, 1)
  }

  func testTheForegroundAskReachesTheHandlerTheHostWired() {
    var asked = 0
    app.onDeliveredSweep = { asked += 1 }
    app.sweepDeliveredNotifications()
    XCTAssertEqual(asked, 1)
    app.onDeliveredSweep = nil
    app.sweepDeliveredNotifications()
    XCTAssertEqual(asked, 1, "no handler wired: nothing happens")
  }

  func testASecondSweepWhileOneRunsIsSkipped() throws {
    centre.entries = [fallback(try fixture.inline())]
    let gate = DispatchSemaphore(value: 0)
    let entered = expectation(description: "first sweep is listing")
    centre.beforeListing = { number in
      guard number == 1 else { return }
      entered.fulfill()
      gate.wait()
    }
    let first = expectation(description: "first ended")
    sweeper.sweep { first.fulfill() }
    wait(for: [entered], timeout: 5)

    let second = expectation(description: "second returned at once")
    sweeper.sweep { second.fulfill() }
    wait(for: [second], timeout: 5)
    XCTAssertEqual(centre.listings, 1, "the second sweep did not list")
    gate.signal()
    wait(for: [first], timeout: 5)
    XCTAssertEqual(posted.count, 1)
  }

  func testAnInlineFailureLeavesTheFallbackAndReportsOnceAfterDelivered() throws {
    let other = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee-foreign-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: other) }
    var foreign = try E2eeSealFixture(directory: other, keySeed: 50).inline()
    foreign[E2eeKeys.messageId] = "m-bad"
    centre.entries = [fallback(foreign, identifier: "m-bad")]
    runSweep()
    runSweep()
    XCTAssertEqual(decided.first, "m-bad")
    XCTAssertTrue(posted.isEmpty, "the fallback text stays")
    XCTAssertEqual(sunk, ["m-bad|s-1"], "once per message id")
  }

  func testAnEntryThatFailedForGoodIsNotOpenedAgainButATransientNoKeyIs() throws {
    let other = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee-foreign-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: other) }
    var foreign = try E2eeSealFixture(directory: other, keySeed: 50).inline()
    foreign[E2eeKeys.messageId] = "m-final"
    centre.entries = [fallback(foreign, identifier: "m-final")]
    runSweep()
    XCTAssertEqual(decided, ["m-final"])
    XCTAssertEqual(app.terminalFailures(among: ["m-final"]), ["m-final"], "an unknown_kid from a readable store is definitive")
    runSweep()
    XCTAssertEqual(decided, ["m-final"], "not looked at again, nothing raised: R6")
    XCTAssertEqual(centre.listings, 2, "it was listed again, and then skipped before DELIVERED and any open")

    // A key file that cannot be read yet is a no_key that may pass: never marked, opened again.
    let unreadable = directory.appendingPathComponent("e2ee-keys.json")
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
    centre.entries = [fallback(try fixture.inline(messageId: "m-later"), identifier: "m-later")]
    runSweep()
    XCTAssertTrue(app.terminalFailures(among: ["m-later"]).isEmpty, "no_key is never definitive")
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path)
    runSweep()
    XCTAssertEqual(posted.map(\.messageId), ["m-later"], "the key is readable now: the next sweep opens it")
  }

  func testAHintFetchFailureLeavesTheFallbackReportsOnceQueuesTheRetryAndIsFetchedAgainByTheNextSweep() throws {
    fetcher.script("tok-1", .retryable)
    centre.entries = [fallback(fixture.hint(token: "tok-1"), identifier: "m-1")]
    runSweep()
    XCTAssertTrue(posted.isEmpty)
    XCTAssertEqual(sunk, ["m-1|s-1"])
    XCTAssertEqual(stores.retry.entries().map(\.messageId), ["m-1"])
    XCTAssertNil(stores.retry.entries().first?.tapped)

    try hintEnvelope(token: "tok-1", messageId: "m-1")
    runSweep()
    XCTAssertEqual(posted.count, 1, "a failure that may pass is looked at again (R6)")
    XCTAssertTrue(stores.retry.entries().isEmpty)
    XCTAssertEqual(sunk.count, 1)
  }

  func testAFetchThatEndedTerminalIsNotFetchedAgain() {
    fetcher.script("tok-1", .terminal)
    centre.entries = [fallback(fixture.hint(token: "tok-1"), identifier: "m-1")]
    runSweep()
    runSweep()
    XCTAssertEqual(fetcher.tokens, ["tok-1"])
    XCTAssertEqual(app.terminalFailures(among: ["m-1"]), ["m-1"])
  }

  func testAHintWhoseRetryEntryWasEvictedIsFetchedAgainByALaterSweep() throws {
    fetcher.script("tok-1", .retryable)
    centre.entries = [fallback(fixture.hint(token: "tok-1"), identifier: "m-1")]
    runSweep()
    stores.retry.remove(messageId: "m-1")  // the bounded list evicted it
    runSweep()
    XCTAssertEqual(fetcher.tokens, ["tok-1", "tok-1"])
  }

  func testOnlyADefinitiveOpenFailureIsMarkedForGood() throws {
    // decrypt_failed, malformed, stale, bad_envelope: definitive; a transient failure never is.
    let stale = try fixture.seal(sealedAt: fixture.now - 259_801)
    _ = app.prepare(fixture.visible([E2eeKeys.enc: stale], messageId: "m-stale"))
    _ = app.prepare(fixture.visible([E2eeKeys.enc: "!!"], messageId: "m-bad"))
    XCTAssertEqual(app.terminalFailures(among: ["m-stale", "m-bad", "m-other"]), ["m-stale", "m-bad"])

    stores.retry.add(messageId: "m-bad", sid: nil, token: "t", source: "apns")
    XCTAssertEqual(app.terminalFailures(among: ["m-stale", "m-bad"]), ["m-stale"], "a retry waiting means it is not over")
  }

  func testAnEntryForAnotherSubscriberIsLeftAloneAndOneForThisSubscriberIsOpened() throws {
    subscriber = "s-1"
    var other = try fixture.inline(messageId: "m-other")
    other[E2eeKeys.subscriberId] = "s-2"
    centre.entries = [fallback(try fixture.inline(messageId: "m-mine"), identifier: "m-mine"), fallback(other, identifier: "m-other")]
    runSweep()
    XCTAssertEqual(decided, ["m-mine"])
    XCTAssertEqual(posted.map(\.messageId), ["m-mine"])
  }

  func testAnEntrySealedToAKeyTheDeviceDoesNotHoldIsLeftAlone() throws {
    var wrong = try fixture.inline(messageId: "m-wrong")
    wrong[E2eeKeys.kid] = "AAAAAAAAAAA"
    var right = try fixture.inline(messageId: "m-right")
    right[E2eeKeys.kid] = fixture.kid
    centre.entries = [fallback(wrong, identifier: "m-wrong"), fallback(right, identifier: "m-right")]
    runSweep()
    XCTAssertEqual(decided, ["m-right"], "before DELIVERED: it is not this device's")
    XCTAssertEqual(posted.map(\.messageId), ["m-right"])
  }

  func testTheSweepOpensTheOldestDeliveredEntriesFirstWhateverTheListingOrder() throws {
    let base = Date(timeIntervalSince1970: 1_790_000_000)
    centre.entries = [
      fallback(try fixture.inline(messageId: "m-3"), identifier: "m-3", date: base.addingTimeInterval(30)),
      fallback(try fixture.inline(messageId: "m-1"), identifier: "m-1", date: base.addingTimeInterval(10)),
      fallback(try fixture.inline(messageId: "m-2"), identifier: "m-2", date: base.addingTimeInterval(20)),
    ]
    runSweep()
    XCTAssertEqual(decided, ["m-1", "m-2", "m-3"])
    XCTAssertEqual(posted.map(\.messageId), ["m-1", "m-2", "m-3"], "in the order of the notification centre")
  }

  func testASealedOtpPushGoesToTheOtpPathAndItsFallbackIsRemoved() throws {
    otpIds = ["m-otp"]
    centre.entries = [
      fallback(try fixture.inline(metadata: ["sinch.push.kind": "otp"], messageId: "m-otp"), identifier: "m-otp"),
      fallback(try fixture.inline(messageId: "m-chat"), identifier: "m-chat"),
    ]
    runSweep()
    XCTAssertEqual(otpMetadata.count, 1)
    XCTAssertNil(otpMetadata.first?["sinch.push.otp.code"], "K4")
    XCTAssertEqual(centre.removed, ["m-otp"], "a code never stays in the notification centre (K11)")
    XCTAssertEqual(posted.map(\.messageId), ["m-chat"])
  }

  func testALogoutWhileTheNotificationCentreIsListedRetiresTheSweep() throws {
    centre.entries = [fallback(try fixture.inline())]
    centre.beforeListing = { [unowned self] number in if number == 1 { self.app.clear() } }
    runSweep()
    XCTAssertTrue(decided.isEmpty)
    XCTAssertTrue(posted.isEmpty)
  }

  func testAnIdentityChangeWhileAHintIsFetchedDropsTheResult() throws {
    try hintEnvelope(token: "tok-1", messageId: "m-1")
    fetcher.onFetch = { [unowned self] _ in self.app.clear() }
    centre.entries = [fallback(fixture.hint(token: "tok-1"))]
    runSweep()
    XCTAssertTrue(posted.isEmpty)
    XCTAssertTrue(sunk.isEmpty)
  }

  func testAnEntryTheUserDismissedDuringTheFetchIsNotBroughtBack() throws {
    try hintEnvelope(token: "tok-1", messageId: "m-1")
    centre.entries = [fallback(fixture.hint(token: "tok-1"), identifier: "m-1")]
    fetcher.onFetch = { [unowned self] _ in self.centre.dismiss("m-1") }
    runSweep()
    XCTAssertTrue(posted.isEmpty, "I5: one more listing before the post")
    XCTAssertEqual(centre.listings, 2)
  }

  func testHintsAreFetchedAFewAtATime() throws {
    executor = ConcurrentExecutor()
    app = makeApp(defaults: defaults)
    sweeper = makeSweeper(app)
    let inFlight = E2eeLockedState<(now: Int, peak: Int)>((0, 0))
    fetcher.onFetch = { _ in
      inFlight.withLock {
        $0.now += 1
        $0.peak = max($0.peak, $0.now)
      }
      Thread.sleep(forTimeInterval: 0.05)
      inFlight.withLock { $0.now -= 1 }
    }
    var entries: [E2eeDeliveredEntry] = []
    for index in 0..<8 {
      try hintEnvelope(token: "tok-\(index)", messageId: "m-\(index)")
      entries.append(fallback(fixture.hint(token: "tok-\(index)", messageId: "m-\(index)"), identifier: "m-\(index)"))
    }
    centre.entries = entries
    runSweep()
    XCTAssertEqual(posted.count, 8)
    XCTAssertEqual(inFlight.withLock { $0.peak }, E2eeDeliveredSweeper.fetchConcurrency)
  }

  // MARK: The foreground retry in the opt-in mode (R4)

  func testTheForegroundRetryLeavesAHintTheSweepOwns() throws {
    fetcher.script("tok-1", .retryable)
    app.fetchHint(payload: fixture.hint(token: "tok-1")) { _ in }
    XCTAssertEqual(stores.retry.entries().count, 1)

    try hintEnvelope(token: "tok-1", messageId: "m-1")
    app.drainRetries()
    XCTAssertTrue(late.isEmpty, "a foreground fetch would show content in the app that nobody asked for")
    XCTAssertEqual(fetcher.tokens, ["tok-1"])
  }

  func testAHintTheUserTappedIsRetriedIntoJsAndNeverTakenForACopy() throws {
    fetcher.script("tok-1", .retryable)
    app.fetchHint(payload: fixture.hint(token: "tok-1"), tapped: true) { _ in }
    XCTAssertEqual(stores.retry.entries().first?.tapped, true)

    // Another path opened the same envelope first: its `enc` is in the set.
    let text = try fixture.seal()
    _ = app.prepare(fixture.visible([E2eeKeys.enc: text]))
    fetcher.script("tok-1", .envelope(fixture.envelope(text)))
    app.drainRetries()
    XCTAssertEqual(late.count, 1)
    XCTAssertEqual(late.first?.duplicate, false, "the user asked for it: always routed")
    XCTAssertEqual(late.first?.tapped, true, "the host's hand-off keeps it until JS listens")
    XCTAssertTrue(stores.retry.entries().isEmpty)
  }

  func testAnUntappedHintRetriedLaterIsNotMarkedTapped() throws {
    let extensionApp = makeApp(shared: true, extensionConfigured: true, withoutExtension: false)
    fetcher.script("tok-1", .retryable)
    extensionApp.fetchHint(payload: fixture.hint(token: "tok-1")) { _ in }
    try hintEnvelope(token: "tok-1", messageId: "m-1")
    extensionApp.drainRetries()
    XCTAssertEqual(late.first?.tapped, false)
  }

  func testATappedEntryStaysTappedWhenALaterFailureOfTheSameMessageAddsItAgain() {
    stores.retry.add(messageId: "m-1", sid: nil, token: "t", source: "apns", tapped: true)
    stores.retry.add(messageId: "m-1", sid: nil, token: "t", source: "apns")
    XCTAssertEqual(stores.retry.entries().first?.tapped, true)
  }

  func testWithTheExtensionTheForegroundRetryStillFetchesEveryHint() throws {
    let extensionApp = makeApp(shared: true, extensionConfigured: true, withoutExtension: false)
    fetcher.script("tok-1", .retryable)
    extensionApp.fetchHint(payload: fixture.hint(token: "tok-1")) { _ in }
    try hintEnvelope(token: "tok-1", messageId: "m-1")
    extensionApp.drainRetries()
    XCTAssertEqual(late.count, 1)
  }

  func testALogoutWipesTheTerminalFlagsToo() {
    _ = app.prepare(fixture.visible([E2eeKeys.enc: "!!"], messageId: "m-bad"))
    XCTAssertEqual(app.terminalFailures(among: ["m-bad"]), ["m-bad"])
    app.clear()
    XCTAssertTrue(app.terminalFailures(among: ["m-bad"]).isEmpty)
  }
}
