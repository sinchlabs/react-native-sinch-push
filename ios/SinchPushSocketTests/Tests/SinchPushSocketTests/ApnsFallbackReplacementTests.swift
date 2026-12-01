//  ApnsFallbackReplacementTests.swift — the content of a fetched hint replaces the foreground fallback banner (I5, n6).
//
//  That banner is the system's APNs notification. Its request identifier is a system UUID, or the message id when
//  sinch-push sets the `apns-collapse-id` (it does for installation subscribers), and the message id is in its `userInfo`
//  either way. The tray of these tests models both.

import XCTest

@testable import SinchPushSocket

final class ApnsFallbackReplacementTests: XCTestCase {
  private var tray: FakeDeliveredNotifications!
  private var presenter: FakeNotificationPresenter!
  private var facade: SinchPushSocketFacade!
  private var scheduler: ManualScheduler!

  override func setUp() {
    super.setUp()
    tray = FakeDeliveredNotifications()
    presenter = FakeNotificationPresenter()
    presenter.acceptsPost = true
    scheduler = ManualScheduler()
    facade = SinchPushSocketFacade(
      store: FakeSocketStateStore(),
      tokenStore: InMemoryAuthTokenStore(),
      presenter: presenter,
      deliveredNotifications: tray,
      logger: SilentSocketLogger(),
      transportFactory: FakeSocketTransportFactory(),
      scheduler: scheduler)
  }

  private func present(_ id: String = "m-1", startedAtMs: Int64? = nil) {
    facade.presentE2eeUpdate(
      messageId: id, sinchMessageId: "sid", title: "Real title", body: "Real body", imageUrl: nil,
      metadata: ["sinch.push.message_id": id, "sinch.push.subscriber_id": "sub-1"], fetchStartedAtMs: startedAtMs)
  }

  func testTheContentReplacesTheApnsNotificationUnderItsOwnUuidIdentifier() throws {
    let apns = tray.deliverApnsNotification(
      messageId: "m-1", category: "chat", thread: "t-9", userInfo: ["hostKey": "keep", "sinch.push.fetch": "TOKEN"])
    XCTAssertNotEqual(apns, "m-1")

    present()

    XCTAssertEqual(tray.asked, ["m-1"], "looked up by message id")
    let replaced = try XCTUnwrap(presenter.postedReplacing.first ?? nil)
    XCTAssertEqual(replaced.identifier, apns, "under the identifier of the delivered notification")
    XCTAssertEqual(replaced.categoryIdentifier, "chat")
    XCTAssertEqual(replaced.threadIdentifier, "t-9")
    XCTAssertEqual(presenter.posted.first?.title, "Real title")
    XCTAssertEqual(presenter.postedAlerting, [false], "silently")
  }

  func testOnlyTheNotificationOfThisMessageIsReplaced() throws {
    tray.deliverApnsNotification(messageId: "m-9")
    let own = tray.deliverApnsNotification(messageId: "m-1")

    present()

    XCTAssertEqual(presenter.postedReplacing.compactMap { $0?.identifier }, [own])
  }

  func testAnIdentifierMatchIsTheFallbackWhenNoNotificationCarriesTheMessageId() throws {
    tray.delivered = ["m-1"]

    present()

    XCTAssertEqual(presenter.postedReplacing.compactMap { $0?.identifier }, ["m-1"])
  }

  func testNothingIsPostedWhenTheNotificationIsNoLongerDelivered() {
    tray.deliverApnsNotification(messageId: "m-9")  // another message's: this one was dismissed

    present()

    XCTAssertEqual(tray.asked, ["m-1"])
    XCTAssertTrue(presenter.posted.isEmpty, "a dismissed fallback does not come back")
  }

  func testTheMessageIdInUserInfoWinsOverAnIdentifierMatch() throws {
    tray.delivered = ["m-1"]
    let apns = tray.deliverApnsNotification(messageId: "m-1")

    present()

    XCTAssertEqual(presenter.postedReplacing.compactMap { $0?.identifier }, [apns])
  }

  // MARK: F1 — the collapse id makes the APNs copy's identifier the message id

  func testAnApnsCopyWithTheCollapseIdIsReplacedUnderTheMessageId() throws {
    tray.deliverApnsNotification(messageId: "m-1", collapseId: true, category: "chat", thread: "t-9")

    present()

    let replaced = try XCTUnwrap(presenter.postedReplacing.first ?? nil)
    XCTAssertEqual(replaced.identifier, "m-1")
    XCTAssertFalse(replaced.isSocketPosted, "an APNs copy, whatever its identifier is")
    XCTAssertEqual(replaced.categoryIdentifier, "chat")
    XCTAssertEqual(replaced.threadIdentifier, "t-9")
  }

  // MARK: F5 — an identity change during the lookup retires the replacement

  func testAnIdentityChangeDuringTheLookupDropsTheReplacement() {
    let e2ee = FakeE2ee()
    facade.attachE2ee(e2ee)
    tray.deliverApnsNotification(messageId: "m-1")
    tray.answersInline = false

    present()
    e2ee.identityEpoch += 1  // logout while the lookup is out
    tray.flush()

    XCTAssertTrue(presenter.posted.isEmpty)
  }

  func testTheLookupAnswerOfTheSameIdentityPosts() {
    facade.attachE2ee(FakeE2ee())
    tray.deliverApnsNotification(messageId: "m-1")
    tray.answersInline = false

    present()
    tray.flush()

    XCTAssertEqual(presenter.posted.count, 1)
  }

  // MARK: F6 — a miss right after willPresent is asked once more

  func testAMissWithinASecondOfWillPresentIsRetriedOnceAndThePostFollows() throws {
    let apns = tray.deliverApnsNotification(messageId: "m-1")
    tray.missesBeforeListing = 1

    present(startedAtMs: scheduler.nowMs())
    XCTAssertTrue(presenter.posted.isEmpty, "not listed yet")
    scheduler.advance(by: SinchPushSocketFacade.e2eeLookupRetryDelayMs)

    XCTAssertEqual(tray.asked, ["m-1", "m-1"])
    XCTAssertEqual(presenter.postedReplacing.compactMap { $0?.identifier }, [apns])
  }

  func testAMissIsRetriedOnlyOnceThenGivenUp() {
    tray.deliverApnsNotification(messageId: "m-9")  // another message's: this one was dismissed

    present(startedAtMs: scheduler.nowMs())
    scheduler.advance(by: SinchPushSocketFacade.e2eeLookupRetryDelayMs)
    scheduler.advance(by: 10_000)

    XCTAssertEqual(tray.asked, ["m-1", "m-1"], "one retry")
    XCTAssertTrue(presenter.posted.isEmpty)
  }

  func testAMissAfterTheFetchTookLongerThanASecondIsNotRetried() {
    let startedAt = scheduler.nowMs()
    scheduler.advance(by: 5_000)  // the fetch took 5 s: a miss now means the user dismissed it

    present(startedAtMs: startedAt)
    scheduler.advance(by: 10_000)

    XCTAssertEqual(tray.asked, ["m-1"])
  }

  // MARK: F4 — the request the presenter builds for a replacement

  func testTheSpecOfAnApnsReplacementKeepsItsIdentifierCategoryThreadAndStaysAnApnsNotification() throws {
    let apns = tray.deliverApnsNotification(
      messageId: "m-1", category: "chat", thread: "t-9",
      userInfo: ["hostKey": "keep", "sinch.push.fetch": "TOKEN", "sinch.push.enc": "ENV", "sinch.push.kid": "kid"])
    let delivered = try XCTUnwrap(tray.notifications.first)
    var message = SocketMessageEvent(
      id: "m-1", sinchMessageId: "sid", ackToken: "", title: "Real title", body: "Real body", imageUrl: nil,
      metadata: ["uuid": "u-1", "source": "socket", "messageId": "m-1"], importance: 0, trigger: "ignored",
      enqueuedAt: 0, receivedAt: 0, update: true)
    message.metadata["sinch.push.message_id"] = "m-1"

    let spec = SocketNotificationSpec(for: message, alerting: false, replacing: delivered)

    XCTAssertEqual(spec.identifier, apns)
    XCTAssertEqual(spec.categoryIdentifier, "chat")
    XCTAssertEqual(spec.threadIdentifier, "t-9", "its own thread, not the trigger's")
    XCTAssertEqual(spec.title, "Real title")
    XCTAssertEqual(spec.body, "Real body")
    XCTAssertFalse(spec.playsSound)
    XCTAssertTrue(spec.passive)
    XCTAssertEqual(spec.userInfo["hostKey"] as? String, "keep", "the host's own keys stay")
    XCTAssertEqual(spec.userInfo["uuid"] as? String, "u-1", "the content's metadata lands on top")
    for key in ["sinch.push.fetch", "sinch.push.enc", "sinch.push.kid"] {
      XCTAssertNil(spec.userInfo[key], "sealed key \(key) is out")
    }
    for key in ["source", "messageId", "sinchMessageId"] {
      XCTAssertNil(spec.userInfo[key], "no socket key \(key)")
    }
    XCTAssertEqual(spec.userInfo[kSinchPushReplacementMarkKey] as? String, "1", "F3 mark")
  }

  func testTheSpecOfTheRelaysOwnNotificationIsASocketOneAndIsNotMarked() {
    let message = SocketMessageEvent(
      id: "m-1", sinchMessageId: "sid", ackToken: "", title: "T", body: "B", imageUrl: nil, metadata: ["k": "v"],
      importance: 0, trigger: "chat-1", enqueuedAt: 0, receivedAt: 0, update: nil)

    let spec = SocketNotificationSpec(for: message, alerting: true, replacing: nil)

    XCTAssertEqual(spec.identifier, "m-1")
    XCTAssertEqual(spec.categoryIdentifier, kSinchPushSocketNotificationCategory)
    XCTAssertEqual(spec.threadIdentifier, "chat-1")
    XCTAssertEqual(spec.userInfo["source"] as? String, "socket")
    XCTAssertTrue(spec.playsSound)
    XCTAssertFalse(spec.passive)
    XCTAssertNil(spec.userInfo[kSinchPushReplacementMarkKey])
  }

  // MARK: F3 — the replacement comes back through willPresent

  func testTheReplacementTheFacadePostsIsRecognisedByWillPresentOnlyAsALocalRequest() throws {
    tray.deliverApnsNotification(messageId: "m-1")
    present()
    let delivered = try XCTUnwrap(presenter.postedReplacing.first ?? nil)
    let message = try XCTUnwrap(presenter.posted.first)
    let userInfo = SocketNotificationSpec(for: message, alerting: false, replacing: delivered).userInfo

    XCTAssertTrue(PushMessageIdentity.isE2eeReplacement(userInfo: userInfo, isRemote: false))
    XCTAssertTrue(facade.isE2eeReplacement(userInfo: userInfo as NSDictionary, isRemote: false))
    XCTAssertFalse(
      PushMessageIdentity.isE2eeReplacement(userInfo: userInfo, isRemote: true),
      "a remote payload carrying the key is an ordinary push")
    XCTAssertFalse(PushMessageIdentity.isE2eeReplacement(userInfo: ["aps": ["alert": "x"]], isRemote: false))
  }
}
