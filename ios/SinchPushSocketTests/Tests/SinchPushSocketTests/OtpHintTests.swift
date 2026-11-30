import XCTest

@testable import SinchPushSocket

private func otpPooled(
  id: String, metadata: [String: String]
) -> Sinch_Push_Delivery_V1beta1_Ws_PooledMessage {
  var pooled = pooledMessage(messageID: id)
  pooled.pushNotification.metadata = metadata
  return pooled
}

private func verifiedOtpMetadata(_ id: String) -> [String: String] {
  [
    "owner": "sinch", "sinch.push.subscriber_id": "sub-1", "sinch.push.kind": "otp",
    "sinch.push.message_id": id,
  ]
}

final class OtpPolicyTests: XCTestCase {
  func testIsVerifiedOtpNeedsTheFullEnvelope() {
    let full = verifiedOtpMetadata("m1")
    XCTAssertTrue(SinchPushOtpPolicy.isVerifiedOtp(full as NSDictionary))
    for key in full.keys {
      var broken = full
      broken[key] = nil
      XCTAssertFalse(SinchPushOtpPolicy.isVerifiedOtp(broken as NSDictionary), "missing \(key)")
      var empty = full
      empty[key] = ""
      XCTAssertFalse(SinchPushOtpPolicy.isVerifiedOtp(empty as NSDictionary), "empty \(key)")
    }
    var wrongOwner = full
    wrongOwner["owner"] = "other"
    XCTAssertFalse(SinchPushOtpPolicy.isVerifiedOtp(wrongOwner as NSDictionary))
    var wrongKind = full
    wrongKind["sinch.push.kind"] = "promo"
    XCTAssertFalse(SinchPushOtpPolicy.isVerifiedOtp(wrongKind as NSDictionary))
    var notString = full as [String: Any]
    notString["sinch.push.subscriber_id"] = 7
    XCTAssertFalse(SinchPushOtpPolicy.isVerifiedOtp(notString as NSDictionary))
  }

  func testIsOtpPayloadIsTrueOnlyForKindOtp() {
    XCTAssertTrue(SinchPushOtpPolicy.isOtpPayload(["sinch.push.kind": "otp"] as NSDictionary))
    XCTAssertFalse(SinchPushOtpPolicy.isOtpPayload(["sinch.push.kind": "other"] as NSDictionary))
    XCTAssertFalse(SinchPushOtpPolicy.isOtpPayload(["sinch.push.kind": 1] as NSDictionary))
    XCTAssertFalse(SinchPushOtpPolicy.isOtpPayload([:] as NSDictionary))
  }

  func testMessageIdNeedsOtpKindAndANonEmptyString() {
    let otp = { (id: Any?) -> NSDictionary in
      var data: [String: Any] = ["sinch.push.kind": "otp"]
      if let id { data["sinch.push.message_id"] = id }
      return data as NSDictionary
    }
    XCTAssertEqual(SinchPushOtpPolicy.messageId(of: otp("m1")), "m1")
    XCTAssertNil(SinchPushOtpPolicy.messageId(of: otp("")))
    XCTAssertNil(SinchPushOtpPolicy.messageId(of: otp(nil)))
    XCTAssertNil(SinchPushOtpPolicy.messageId(of: otp(7)))
    XCTAssertNil(SinchPushOtpPolicy.messageId(of: ["sinch.push.message_id": "m1"] as NSDictionary))
  }

  func testOnlyNotificationsOfTheMessageAreRemoved() {
    let notifications: [NSDictionary] = [
      ["identifier": "a", "userInfo": ["sinch.push.message_id": "m1", "aps": [:]]],
      ["identifier": "b", "userInfo": ["sinch.push.message_id": "m2"]],
      ["identifier": "c", "userInfo": ["sinch.push.message_id": "m1"]],
      ["identifier": "d", "userInfo": ["messageId": "m1", "source": "socket"]],
      ["identifier": "e", "userInfo": [:]],
      ["identifier": "f"],
    ]
    XCTAssertEqual(
      SinchPushOtpPolicy.identifiersToRemove(messageId: "m1", notifications: notifications),
      ["a", "c"])
    XCTAssertEqual(
      SinchPushOtpPolicy.identifiersToRemove(messageId: "", notifications: notifications), [])
    XCTAssertEqual(
      SinchPushOtpPolicy.identifiersToRemove(messageId: "nope", notifications: notifications), [])
  }
}

final class OtpSocketHintTests: XCTestCase {
  private func harness(
    presenter: FakeNotificationPresenter, hints: @escaping (String) -> Void
  ) -> SocketHarness {
    let harness = makeHarness(
      configuration: testConfiguration(displayNotifications: .whenUnhandled),
      presenter: presenter, onOtpHint: hints)
    harness.handshake()
    return harness
  }

  func testAnOtpRelayMessageEmitsOneHintAndNothingElse() {
    var hints: [String] = []
    let presenter = FakeNotificationPresenter()
    presenter.acceptsPost = true  // a post would be accepted: nothing may be attempted
    let harness = harness(presenter: presenter) { hints.append($0) }

    harness.deliverMessage(
      otpPooled(id: "otp-1", metadata: verifiedOtpMetadata("otp-1")))

    XCTAssertEqual(hints, ["otp-1"])
    XCTAssertEqual(presenter.posted.count, 0)
    XCTAssertEqual(harness.reports(.displayed).count, 0)
    XCTAssertEqual(harness.deliveredMessageIDs, [])
    XCTAssertEqual(harness.client.currentPendingMessages.count, 0)
    // Still reported as delivered, like any message.
    XCTAssertEqual(harness.reports(.delivered).map(\.messageID), ["otp-1"])
  }

  func testAnOtpRelayMessageWithoutAMessageIdEmitsNoHintAndStaysOutOfTheGenericPath() {
    var hints: [String] = []
    let presenter = FakeNotificationPresenter()
    presenter.acceptsPost = true
    let harness = harness(presenter: presenter) { hints.append($0) }

    harness.deliverMessage(otpPooled(id: "bad-1", metadata: ["sinch.push.kind": "otp"]))
    harness.deliverMessage(
      otpPooled(id: "bad-2", metadata: ["sinch.push.kind": "otp", "sinch.push.message_id": ""]))

    XCTAssertEqual(hints, [])
    XCTAssertEqual(presenter.posted.count, 0)
    XCTAssertEqual(harness.deliveredMessageIDs, [])
  }

  func testAnUnverifiedOtpRelayMessageIsAHintOnlyWithNoReportDedupeOrNotification() {
    var hints: [String] = []
    let presenter = FakeNotificationPresenter()
    presenter.acceptsPost = true
    let harness = harness(presenter: presenter) { hints.append($0) }
    var noSubscriber = verifiedOtpMetadata("u-1")
    noSubscriber["sinch.push.subscriber_id"] = nil
    var noOwner = verifiedOtpMetadata("u-2")
    noOwner["owner"] = nil

    harness.deliverMessage(otpPooled(id: "u-1", metadata: noSubscriber))
    harness.deliverMessage(otpPooled(id: "u-2", metadata: noOwner))
    harness.deliverMessage(
      otpPooled(id: "u-3", metadata: ["sinch.push.kind": "otp"]))  // no message id: no hint

    XCTAssertEqual(hints, ["u-1", "u-2"])
    XCTAssertEqual(presenter.posted.count, 0)
    XCTAssertEqual(harness.reports(.delivered).count, 0)
    XCTAssertEqual(harness.reports(.displayed).count, 0)
    XCTAssertEqual(harness.deliveredMessageIDs, [])
    XCTAssertEqual(harness.client.currentPendingMessages.count, 0)
  }

  func testANonOtpMessageIsNotAHint() {
    var hints: [String] = []
    let harness = harness(presenter: FakeNotificationPresenter()) { hints.append($0) }

    harness.deliverMessage(pooledMessage(messageID: "plain-1"))

    XCTAssertEqual(hints, [])
    XCTAssertEqual(harness.deliveredMessageIDs, ["plain-1"])
  }
}

final class LegacyOtpCleanupTests: XCTestCase {
  func testRemovesTheLegacyOtpFilesAndKeepsTheRest() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("legacy-otp-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let reports = root.appendingPathComponent("com.sinch.push")
    let group = root.appendingPathComponent("group/sinch-push")
    let results = root.appendingPathComponent("sinch-push")
    for dir in [reports, group, results] {
      try fm.createDirectory(
        at: dir.appendingPathComponent("otp"), withIntermediateDirectories: true)
    }
    try Data("[]".utf8).write(to: reports.appendingPathComponent("otp/requests.json"))
    try Data("[]".utf8).write(to: group.appendingPathComponent("otp/requests.json"))
    try Data("[]".utf8).write(to: results.appendingPathComponent("otp/results.json"))
    try Data("{}".utf8).write(to: reports.appendingPathComponent("session.json"))
    try Data("{}".utf8).write(to: group.appendingPathComponent("reports.json"))

    // The template cache is a UserDefaults key: the cleanup never touches it.
    let suite = "legacy-otp-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("{\"v\":1}", forKey: "com.sinch.push.otp.templateCache")

    LegacyOtpCleanup.run(reportDirectories: [reports, group], resultsParent: results)
    LegacyOtpCleanup.run(reportDirectories: [reports, group], resultsParent: results)  // idempotent

    XCTAssertFalse(fm.fileExists(atPath: reports.appendingPathComponent("otp").path))
    XCTAssertFalse(fm.fileExists(atPath: group.appendingPathComponent("otp").path))
    XCTAssertFalse(fm.fileExists(atPath: results.path))  // emptied parent goes too
    XCTAssertTrue(fm.fileExists(atPath: reports.appendingPathComponent("session.json").path))
    XCTAssertTrue(fm.fileExists(atPath: group.appendingPathComponent("reports.json").path))
    XCTAssertEqual(
      defaults.string(forKey: "com.sinch.push.otp.templateCache"), "{\"v\":1}")
  }

  func testMissingDirectoriesDoNotThrowOrCrash() {
    let nowhere = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
    LegacyOtpCleanup.run(reportDirectories: [nowhere], resultsParent: nowhere)
    LegacyOtpCleanup.run(reportDirectories: [], resultsParent: nil)
  }
}

final class LaunchOtpHintTests: XCTestCase {
  func testATapIsEitherKeptOrEmittedNeverBoth() {
    let hint = SinchPushLaunchOtpHint()
    var emitted: [String] = []
    hint.handOff("m1") { emitted.append("m1") }  // before the ready signal: kept, not emitted
    XCTAssertEqual(emitted, [])
    XCTAssertEqual(hint.consume(), "m1")
    XCTAssertNil(hint.consume())
    hint.handOff("m2") { emitted.append("m2") }  // ready: emitted, not kept
    XCTAssertEqual(emitted, ["m2"])
    XCTAssertNil(hint.consume())
    hint.jsGone()
    hint.handOff("m3") { emitted.append("m3") }
    XCTAssertEqual(emitted, ["m2"])
    XCTAssertEqual(hint.consume(), "m3")
  }

  func testReadySignalWaitsForTheQueuedMainSetupAndKeepsTapsUntilThen() {
    let hint = SinchPushLaunchOtpHint()
    var delegateInstalled = false
    DispatchQueue.main.async { delegateInstalled = true }  // the module's init: facade delegate
    let done = expectation(description: "ready signal completed")
    hint.consumeAfterMainQueueSetup { id in
      XCTAssertTrue(delegateInstalled)
      XCTAssertEqual(id, "m1")
      done.fulfill()
    }
    var emitted: [String] = []
    // A tap in the window (JS called consume, the delegate is not installed yet): kept, not emitted.
    hint.handOff("m1") { emitted.append("m1") }
    XCTAssertEqual(emitted, [])
    wait(for: [done], timeout: 2)
    hint.handOff("m2") { emitted.append("m2") }
    XCTAssertEqual(emitted, ["m2"])
  }

  func testConcurrentTapsAndReadySignalLoseNoTap() {
    for round in 0..<200 {
      let hint = SinchPushLaunchOtpHint()
      let lock = NSLock()
      var emitted: [String] = []
      var consumed: String?
      let id = "m\(round)"
      DispatchQueue.concurrentPerform(iterations: 2) { i in
        if i == 0 {
          hint.handOff(id) {
            lock.lock()
            emitted.append(id)
            lock.unlock()
          }
        } else {
          let got = hint.consume()
          lock.lock()
          if got != nil { consumed = got }
          lock.unlock()
        }
      }
      // Exactly one route: emitted to the ready listener, or handed over by the ready signal.
      XCTAssertEqual(emitted.count + (consumed == nil ? 0 : 1), 1, "round \(round)")
    }
  }

  func testLaunchDelegateNeverForwardsOtpAndIsSilentWithoutPrevious() {
    let otp: NSDictionary = ["sinch.push.kind": "otp", "sinch.push.message_id": "m1"]
    let other: NSDictionary = ["aps": ["alert": "hi"]]
    XCTAssertFalse(SinchPushOtpPolicy.launchDelegateForwards(otp, hasPreviousDelegate: true))
    XCTAssertTrue(SinchPushOtpPolicy.launchDelegateForwards(other, hasPreviousDelegate: true))
    XCTAssertFalse(SinchPushOtpPolicy.launchDelegateForwards(other, hasPreviousDelegate: false))
  }
}
