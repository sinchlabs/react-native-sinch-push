//  E2eeWithoutExtensionSocketTests.swift — the socket module's half of E2EE without a notification service extension
//  (H19): the marks of the app's own APNs path that outlive the process, the swept replacement and a tap.
//
//  Ported from the native SDK's `E2eeDeliveredSweepTests` (R1, R3, R14): the decider with `countsMarksOfEarlierLaunches`,
//  `AppApnsMarks`, and the replacement the sweep posts.

import XCTest

@testable import SinchPushSocket

final class E2eeWithoutExtensionSocketTests: XCTestCase {
  private let key = "sinch.push.message_id"
  private var defaults: UserDefaults!
  private var marks: AppApnsMarks!

  override func setUp() {
    super.setUp()
    defaults = UserDefaults(suiteName: "apns-marks-\(UUID().uuidString)")
    marks = AppApnsMarks(defaults: defaults)
  }

  /// A new process over the same store: the registry and the marks are rebuilt from what was persisted.
  private func relaunch(_ store: FakeSocketStateStore) -> (SeenMessageRegistry, PushPresentationDecider) {
    let registry = SeenMessageRegistry(store: store)
    return (registry, PushPresentationDecider(registry: registry, persistedMarks: AppApnsMarks(defaults: defaults)))
  }

  // MARK: AppApnsMarks

  func testTheMarksAreBoundedOldestFirstAndHoldAsManyIdsAsTheSeenRegistry() {
    XCTAssertEqual(AppApnsMarks.capacity, SeenSet.capacity, "R1: an id the registry remembers must keep its mark")
    for index in 0..<(AppApnsMarks.capacity + 5) { marks.insert("m-\(index)") }
    XCTAssertFalse(marks.contains("m-0"))
    XCTAssertFalse(marks.contains("m-4"))
    XCTAssertTrue(marks.contains("m-5"))
    XCTAssertTrue(marks.contains("m-\(AppApnsMarks.capacity + 4)"))
    marks.insert("")
    marks.removeAll()
    XCTAssertFalse(marks.contains("m-5"))
  }

  // MARK: The decider

  func testTheMarkTheAppsApnsPathMadeSurvivesTheProcessAndIsTheAppsOwnForTheSweep() {
    let store = FakeSocketStateStore()
    let (_, first) = relaunch(store)
    XCTAssertEqual(first.decide(userInfo: [key: "m-1"], requestIdentifier: "x"), .present, "a background wake marked it")

    let (_, second) = relaunch(store)
    XCTAssertEqual(
      second.decide(userInfo: [key: "m-1"], requestIdentifier: "x"), .suppress,
      "the live rule is unchanged: an id from an earlier process is a copy")
    XCTAssertEqual(
      second.decide(userInfo: [key: "m-1"], requestIdentifier: "x", countsMarksOfEarlierLaunches: true), .present,
      "R1: after a relaunch the sweep still opens what an earlier process saw and could not finish")
  }

  func testAnIdAnotherChannelMarkedIsStillACopyAfterARelaunch() {
    let store = FakeSocketStateStore()
    let first = SeenMessageRegistry(store: store)
    XCTAssertTrue(first.markSeen("m-1"), "the relay delivered it")

    let (_, second) = relaunch(store)
    XCTAssertEqual(
      second.decide(userInfo: [key: "m-1"], requestIdentifier: "x", countsMarksOfEarlierLaunches: true), .suppress,
      "R13: the relay's copy has the real text, the fallback goes")
  }

  func testTheSweepReportsTheDeliveredOfAMessageNobodySawYetOnceAndOnlyOnce() {
    let outbox = ReportOutbox(store: FakeSocketStateStore(), now: { 1 })
    var queued = 0
    let registry = SeenMessageRegistry(store: FakeSocketStateStore())
    let decider = PushPresentationDecider(
      registry: registry, outbox: outbox, onQueued: { queued += 1 }, persistedMarks: marks)
    let info: [AnyHashable: Any] = [key: "m-1", "sinch.push.subscriber_id": "s-1"]
    XCTAssertEqual(decider.decide(userInfo: info, requestIdentifier: "x", countsMarksOfEarlierLaunches: true), .present)
    XCTAssertEqual(decider.decide(userInfo: info, requestIdentifier: "x", countsMarksOfEarlierLaunches: true), .present)
    XCTAssertEqual(queued, 1, "M8: DELIVERED first and once")
    XCTAssertTrue(marks.contains("m-1"))
  }

  func testTheMarksAreWrittenByBothApnsPathsAndNotByTheRelay() {
    let registry = SeenMessageRegistry(store: FakeSocketStateStore())
    let decider = PushPresentationDecider(registry: registry, persistedMarks: marks)
    _ = decider.decide(userInfo: [key: "m-willpresent"], requestIdentifier: nil)
    _ = decider.decideRemoteNotification(userInfo: [key: "m-wake"], appIsActive: false)
    _ = decider.decideRemoteNotification(userInfo: [key: "m-active", "aps": ["alert": "x"]], appIsActive: true)
    registry.markSeen("m-relay")
    XCTAssertTrue(marks.contains("m-willpresent"))
    XCTAssertTrue(marks.contains("m-wake"))
    XCTAssertFalse(marks.contains("m-active"), "`willPresent` marks that one, not this path")
    XCTAssertFalse(marks.contains("m-relay"))
  }

  // MARK: The swept replacement

  func testTheSweptReplacementCarriesBothMarksAndOnlyALocalRequestIsOne() throws {
    let tray = FakeDeliveredNotifications()
    let presenter = FakeNotificationPresenter()
    presenter.acceptsPost = true
    let facade = SinchPushSocketFacade(
      store: FakeSocketStateStore(), tokenStore: InMemoryAuthTokenStore(), presenter: presenter,
      deliveredNotifications: tray, logger: SilentSocketLogger(), transportFactory: FakeSocketTransportFactory(),
      scheduler: ManualScheduler(), apnsMarks: marks)

    facade.presentSweptReplacement(
      identifier: "uuid-1", messageId: "m-1", categoryIdentifier: "chat", threadIdentifier: "t-9",
      userInfo: ["hostKey": "keep", "sinch.push.fetch": "TOKEN", key: "m-1"], title: "Real title", body: "Real body",
      imageUrl: nil, metadata: [key: "m-1", "k": "v"])

    let replaced = try XCTUnwrap(presenter.postedReplacing.first ?? nil)
    XCTAssertEqual(replaced.identifier, "uuid-1", "under the identifier of the fallback it replaces")
    XCTAssertEqual(replaced.categoryIdentifier, "chat")
    XCTAssertEqual(replaced.threadIdentifier, "t-9")
    XCTAssertEqual(presenter.postedAlerting, [false], "silently")
    XCTAssertEqual(presenter.postedSwept, [true])
    XCTAssertEqual(presenter.posted.first?.title, "Real title")

    let message = try XCTUnwrap(presenter.posted.first)
    let swept = SocketNotificationSpec(for: message, alerting: false, replacing: replaced, swept: true).userInfo
    XCTAssertNil(swept["sinch.push.fetch"], "the sealed keys are out")
    XCTAssertEqual(swept["hostKey"] as? String, "keep")
    XCTAssertEqual(swept["k"] as? String, "v")
    XCTAssertTrue(PushMessageIdentity.isE2eeReplacement(userInfo: swept, isRemote: false), "willPresent: the list only, no banner")
    XCTAssertTrue(PushMessageIdentity.isE2eeSwept(userInfo: swept, isRemote: false))
    XCTAssertTrue(facade.isE2eeSwept(userInfo: swept as NSDictionary, isRemote: false), "a tap on it routes its content (R14)")
    XCTAssertFalse(PushMessageIdentity.isE2eeSwept(userInfo: swept, isRemote: true), "a remote payload carrying the key is ordinary")

    let plain = SocketNotificationSpec(for: message, alerting: false, replacing: replaced).userInfo
    XCTAssertFalse(PushMessageIdentity.isE2eeSwept(userInfo: plain, isRemote: false), "the foreground fetch's replacement is not swept")
  }

  func testThePersistedMarkIsWrittenWithTheRegistryMarkSoAConcurrentDecisionNeverSeesOneWithoutTheOther() {
    // R5: two decisions of one id at the same time (a sweep and a tap). The one that loses the registry race must find the
    // persisted mark already: the app's own mark counts, never `.suppress`.
    let registry = SeenMessageRegistry(store: FakeSocketStateStore())
    let decider = PushPresentationDecider(registry: registry, persistedMarks: marks)
    let results = LockedResults()
    DispatchQueue.concurrentPerform(iterations: 400) { iteration in
      let id = "race-\(iteration / 2)"
      let decision = decider.decide(
        userInfo: [key: id], requestIdentifier: "x", countsMarksOfEarlierLaunches: true)
      results.append(decision)
    }
    XCTAssertEqual(results.all.count, 400)
    XCTAssertFalse(results.all.contains(.suppress), "an id this path marked is the app's own for every concurrent decision")
  }

  func testTheTapOfASweepReplacementCarriesNeitherPrivateMarksNorTheFallbackAlert() {
    // R7: JS must not get the generic fallback title next to the real body.
    let swept: [AnyHashable: Any] = [
      kSinchPushReplacementMarkKey: "1", kSinchPushSweptMarkKey: "1", "hostKey": "keep",
      "aps": ["alert": ["title": "New message", "body": "You have a message"], "sound": "default"] as [String: Any],
    ]
    let cleaned = PushMessageIdentity.sweptTapUserInfo(swept)
    XCTAssertNil(cleaned[kSinchPushReplacementMarkKey])
    XCTAssertNil(cleaned[kSinchPushSweptMarkKey])
    XCTAssertEqual(cleaned["hostKey"] as? String, "keep")
    let aps = cleaned["aps"] as? [AnyHashable: Any]
    XCTAssertNil(aps?["alert"], "the fallback text is out")
    XCTAssertEqual(aps?["sound"] as? String, "default", "the rest of aps stays")
    XCTAssertEqual(PushMessageIdentity.sweptTapUserInfo(["k": "v"])["k"] as? String, "v", "no aps is fine")
  }

  func testATapNotesItsDeliveredAndCountsTheMarksOfEarlierLaunches() {
    marks.insert("m-1")  // an earlier process: a wake, or the launch sweep
    let store = FakeSocketStateStore()
    _ = SeenMessageRegistry(store: store).markSeenOnApnsPath("m-1")
    let facade = SinchPushSocketFacade(
      store: store, tokenStore: InMemoryAuthTokenStore(), presenter: FakeNotificationPresenter(),
      deliveredNotifications: FakeDeliveredNotifications(), logger: SilentSocketLogger(),
      transportFactory: FakeSocketTransportFactory(), scheduler: ManualScheduler(), apnsMarks: marks)

    XCTAssertTrue(
      facade.decideForE2eeSweep(userInfo: [key: "m-1"], requestIdentifier: "x"),
      "R3: the launch sweep that ran first must not keep the content out of the app")
    facade.clearApnsMarks()
    XCTAssertFalse(marks.contains("m-1"), "a logout or a user switch forgets them")
    XCTAssertFalse(facade.decideForE2eeSweep(userInfo: [key: "m-1"], requestIdentifier: "x"))
  }
}

private final class LockedResults {
  private let lock = NSLock()
  private var decisions: [PushPresentationDecision] = []
  func append(_ decision: PushPresentationDecision) {
    lock.lock()
    decisions.append(decision)
    lock.unlock()
  }
  var all: [PushPresentationDecision] {
    lock.lock()
    defer { lock.unlock() }
    return decisions
  }
}
