import XCTest

@testable import SinchPushSocket

/// The socket client over a fake `SocketE2ee` (the seam of the ported native `openRelay` / `fetchRelayHint` /
/// `forStorage` / `reading`): the report order, the sealed pending store (S2), the fallback-first fetch and its
/// update (n6), the identity epoch (S6) and the pending list read opened (R3-7). The retry set, the failure
/// reporting and the fetch itself are `E2eeApp`'s and are tested in `SinchPushReportCoreTests`.
final class FakeE2ee: SocketE2ee {
  var sealedKeys: Set<String> = ["sinch.push.enc", "sinch.push.fetch"]
  var onOpen: (_ messageId: String, _ metadata: [String: String]) -> SocketE2eeOpen = { _, _ in .plain }
  var onFetch: (_ messageId: String, _ metadata: [String: String]) -> SocketE2eeFetchResult = { _, _ in
    .failed(code: "fetch_failed")
  }
  /// What `reading` answers per message id; an entry without one is not sealed.
  var readings: [String: SocketE2eeCopy] = [:]
  var onStore: () -> Void = {}
  var identityEpoch = 0
  var deliveryGeneration: String?

  func commitDelivery(generation: String?, _ post: () -> Void) {
    if generation == deliveryGeneration { post() }
  }
  var fetchGate: DispatchSemaphore?
  private(set) var fetchCalls = 0
  private(set) var retained: [Set<String>] = []
  /// The tokens `forStorage` took out of the stored metadata (R10).
  private(set) var storedTokens: [String: String] = [:]
  var apns: Set<String> = []
  private let lock = NSLock()

  func isSealed(_ metadata: [String: String]) -> Bool { metadata.keys.contains { sealedKeys.contains($0) } }
  func openRelay(messageId: String, metadata: [String: String], generation: String?) -> SocketE2eeOpen { onOpen(messageId, metadata) }
  func fetchRelayHint(
    messageId: String, metadata: [String: String], generation: String?, completion: @escaping (SocketE2eeFetchResult) -> Void
  ) {
    lock.lock()
    fetchCalls += 1
    lock.unlock()
    let gate = fetchGate
    DispatchQueue.global().async { [self] in
      gate?.wait()
      completion(onFetch(messageId, metadata))
    }
  }
  func forStorage(messageId: String, metadata: [String: String], generation: String?) -> [String: String] {
    onStore()
    guard metadata["sinch.push.enc"] == nil, let token = metadata["sinch.push.fetch"] else { return metadata }
    storedTokens[messageId] = token
    return metadata.filter { $0.key != "sinch.push.fetch" }
  }
  func reading(_ items: [(id: String, metadata: [String: String])]) -> [SocketE2eeCopy?] {
    items.map { readings[$0.id] }
  }
  func retainFetched(only ids: Set<String>) { retained.append(ids) }
  func apnsMarked(messageId: String) -> Bool { apns.contains(messageId) }
}

final class E2eeSocketTests: XCTestCase {

  private func sealed(_ id: String, metadata: [String: String]) -> Sinch_Push_Delivery_V1beta1_Ws_PooledMessage {
    var pooled = pooledMessage(messageID: id)
    pooled.pushNotification.alert.title = "New message"
    pooled.pushNotification.alert.message = "Open the app to read it"
    pooled.pushNotification.alert.imageURL = ""
    pooled.pushNotification.metadata = [
      "owner": "sinch", "sinch.push.message_id": id, "sinch.push.subscriber_id": "sub-1",
    ].merging(metadata) { $1 }
    return pooled
  }

  private func harness(_ e2ee: FakeE2ee, store: FakeSocketStateStore = FakeSocketStateStore()) -> SocketHarness {
    let h = makeHarness(store: store, presenter: nil, e2ee: e2ee)
    h.presenter.acceptsPost = true
    h.handshake()
    return h
  }

  private func copy(
    _ metadata: [String: String] = [:], title: String? = "Sealed title", body: String? = "Sealed body"
  ) -> SocketE2eeCopy {
    SocketE2eeCopy(metadata: metadata, title: title, body: body, imageUrl: nil)
  }

  private func waitUntil(_ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !condition() && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
  }

  func testAnOpenedEnvelopeReportsDeliveredFirstAndThePendingStoreKeepsOnlyTheSealedForm() {
    let e2ee = FakeE2ee()
    let store = FakeSocketStateStore()
    let content = copy(["k": "v", "owner": "sinch", "sinch.push.message_id": "r1", "sinch.push.subscriber_id": "sub-1"])
    e2ee.onOpen = { _, _ in .opened(copy: content, duplicate: false) }
    e2ee.readings["r1"] = content
    let h = harness(e2ee, store: store)
    h.deliverMessage(sealed("r1", metadata: ["sinch.push.enc": "ENVELOPE-TEXT", "sinch.push.kid": "kid-1"]))

    XCTAssertEqual(h.reports.first?.status, .delivered)
    let event = h.recorder.messages.last
    XCTAssertEqual(event?.title, "Sealed title")
    XCTAssertEqual(event?.metadata["k"], "v")
    XCTAssertNil(event?.dictionary["metadata"].flatMap { ($0 as? [String: String])?["sinch.push.enc"] })
    XCTAssertEqual(h.presenter.posted.last?.title, "Sealed title")
    // S2: nothing the content decrypted to is in the persisted store; the sealed form is.
    XCTAssertFalse(store.persistedText(contains: "Sealed title"))
    XCTAssertFalse(store.persistedText(contains: "Sealed body"))
    XCTAssertTrue(store.persistedText(contains: "ENVELOPE-TEXT"))
    XCTAssertEqual(store.messages.first?.title, "New message")
    // The JS view of the pending store is the opened copy and never holds the envelope.
    let pending = h.client.currentPendingMessages.first
    XCTAssertEqual(pending?.title, "Sealed title")
    let js = pending?.dictionary["metadata"] as? [String: String]
    XCTAssertNil(js?["sinch.push.enc"])
    XCTAssertEqual(js?["k"], "v")
  }

  func testRetirementBetweenRelayOpenAndHandoffDropsTheEventAndPendingWrite() {
    let e2ee = FakeE2ee()
    e2ee.deliveryGeneration = "original"
    let opened = copy([:])
    e2ee.onOpen = { _, _ in .opened(copy: opened, duplicate: false) }
    e2ee.onStore = { [weak e2ee] in e2ee?.deliveryGeneration = "new" }
    let store = FakeSocketStateStore()
    let h = harness(e2ee, store: store)
    h.deliverMessage(sealed("r1", metadata: ["sinch.push.enc": "ENVELOPE"]))

    XCTAssertEqual(h.reports.first?.status, .delivered)
    XCTAssertTrue(h.recorder.messages.isEmpty)
    XCTAssertTrue(store.messages.isEmpty)
    XCTAssertTrue(h.presenter.posted.isEmpty)
  }

  func testAFailedOpenReportsFailedWithTheCodeAfterTheDeliveredAndTheFallbackStays() {
    let e2ee = FakeE2ee()
    e2ee.onOpen = { _, _ in
      .failed(copy: SocketE2eeCopy(metadata: ["owner": "sinch"], title: nil, body: nil, imageUrl: nil), code: "decrypt_failed")
    }
    let h = harness(e2ee)
    h.deliverMessage(sealed("r2", metadata: ["sinch.push.enc": "X"]))

    let statuses = h.reports.map(\.status)
    XCTAssertEqual(Array(statuses.prefix(2)), [.delivered, .failed])
    XCTAssertEqual(h.reports[1].reason, "e2ee:decrypt_failed")
    XCTAssertEqual(h.recorder.messages.last?.title, "New message")
    XCTAssertEqual(h.presenter.posted.last?.title, "New message")
    XCTAssertFalse(h.logger.contains("e2ee:decrypt_failed X"), "no envelope text in the log")
  }

  func testACopyOfAnEnvelopeAlreadyShownSuppressesOnlyThePost() {
    let e2ee = FakeE2ee()
    e2ee.onOpen = { _, _ in .opened(copy: self.copy(), duplicate: true) }
    let h = harness(e2ee)
    h.deliverMessage(sealed("r3", metadata: ["sinch.push.enc": "X"]))
    XCTAssertEqual(h.recorder.deliveredMessageIDs, ["r3"], "the message still reaches JS")
    XCTAssertEqual(h.client.currentPendingMessages.count, 1, "and the pending store")
    XCTAssertTrue(h.presenter.posted.isEmpty, "only the local post is suppressed")
  }

  func testAHintShowsTheFallbackAtOnceThenTheFetchedContentUpdatesTheSameMessage() {
    let e2ee = FakeE2ee()
    e2ee.fetchGate = DispatchSemaphore(value: 0)
    e2ee.onOpen = { _, metadata in
      .hint(
        copy: SocketE2eeCopy(
          metadata: metadata.filter { $0.key != "sinch.push.fetch" }, title: nil, body: nil, imageUrl: nil),
        token: "TOKEN-SECRET-123")
    }
    e2ee.onFetch = { _, _ in .opened(copy: self.copy(["late": "yes"], title: "Late title", body: "Late body"), duplicate: false) }
    let store = FakeSocketStateStore()
    let tray = FakeDeliveredNotifications()
    let h = makeHarness(store: store, delivered: tray, e2ee: e2ee)
    h.presenter.acceptsPost = true
    h.handshake()
    h.deliverMessage(sealed("h1", metadata: ["sinch.push.fetch": "TOKEN-SECRET-123", "sinch.push.sid": "sid-h"]))
    tray.delivered = ["h1"]  // the relay fallback this client posted is on screen when the fetch ends

    XCTAssertEqual(h.recorder.messages.count, 1, "the fallback first")
    XCTAssertEqual(h.recorder.messages[0].title, "New message")
    XCTAssertNil(h.recorder.messages[0].update)
    XCTAssertEqual(h.presenter.posted.count, 1)
    XCTAssertEqual(h.reports.map(\.status).first, .delivered)
    // R10: the persisted form never holds the fetch token.
    XCTAssertFalse(store.persistedText(contains: "TOKEN-SECRET-123"), "not in UserDefaults")
    XCTAssertEqual(e2ee.storedTokens["h1"], "TOKEN-SECRET-123", "it went to the token file")

    let done = expectation(description: "update")
    h.presenter.onPost = { event in if event.update == true { done.fulfill() } }
    e2ee.fetchGate?.signal()
    wait(for: [done], timeout: 5)

    XCTAssertEqual(h.recorder.messages.count, 2)
    let update = h.recorder.messages[1]
    XCTAssertEqual(update.id, "h1")
    XCTAssertEqual(update.update, true)
    XCTAssertEqual(update.title, "Late title")
    XCTAssertEqual(update.dictionary["update"] as? Bool, true)
    XCTAssertEqual(h.presenter.postedAlerting.last, false, "a silent replacement")
    XCTAssertNil(h.presenter.postedReplacing.last ?? nil, "the relay's own fallback: a socket post under the message id (F2)")
    XCTAssertEqual(h.client.currentPendingMessages.count, 1, "never a new message")
    XCTAssertFalse(store.persistedText(contains: "Late title"))
    XCTAssertEqual(h.reports.filter { $0.status == .failed }.count, 0)
  }

  /// I5: the user dismissed the fallback before the fetch ended: JS still hears the update, the tray gets nothing back.
  func testALateResultDoesNotBringBackAFallbackTheUserDismissed() {
    let e2ee = FakeE2ee()
    e2ee.fetchGate = DispatchSemaphore(value: 0)
    e2ee.onOpen = { _, metadata in .hint(copy: SocketE2eeCopy(metadata: metadata, title: nil, body: nil, imageUrl: nil), token: "T") }
    e2ee.onFetch = { _, _ in .opened(copy: self.copy(title: "Late title", body: nil), duplicate: false) }
    let tray = FakeDeliveredNotifications()
    let h = makeHarness(delivered: tray, e2ee: e2ee)
    h.presenter.acceptsPost = true
    h.handshake()
    h.deliverMessage(sealed("h4", metadata: ["sinch.push.fetch": "T"]))
    XCTAssertEqual(h.presenter.posted.count, 1, "the fallback")
    // `tray.delivered` stays empty: the user swiped the fallback away.
    e2ee.fetchGate?.signal()
    waitUntil { h.recorder.messages.count == 2 }
    Thread.sleep(forTimeInterval: 0.2)

    XCTAssertEqual(h.recorder.messages.last?.update, true, "the JS update still goes out")
    XCTAssertEqual(h.presenter.posted.count, 1, "and nothing is posted back into the tray")
    XCTAssertTrue(tray.asked.contains("h4"))
  }

  /// A relay hint whose APNs copy is in the tray (`collapseId`: its identifier is the message id), the fetch result in.
  private func relayHintWithApnsCopyInTheTray(
    _ id: String, collapseId: Bool
  ) -> (h: SocketHarness, tray: FakeDeliveredNotifications, apns: String) {
    let e2ee = FakeE2ee()
    e2ee.fetchGate = DispatchSemaphore(value: 0)
    e2ee.onOpen = { _, metadata in .hint(copy: SocketE2eeCopy(metadata: metadata, title: nil, body: nil, imageUrl: nil), token: "T") }
    e2ee.onFetch = { _, _ in .opened(copy: self.copy(["late": "yes"], title: "Late title", body: nil), duplicate: false) }
    let tray = FakeDeliveredNotifications()
    let apns = tray.deliverApnsNotification(messageId: id, collapseId: collapseId, userInfo: ["sinch.push.fetch": "T"])
    let h = makeHarness(delivered: tray, e2ee: e2ee)
    h.presenter.acceptsPost = true
    h.handshake()
    h.deliverMessage(sealed(id, metadata: ["sinch.push.fetch": "T"]))
    XCTAssertEqual(h.presenter.posted.count, 0, "the APNs copy is on screen already")
    e2ee.fetchGate?.signal()
    waitUntil { h.recorder.messages.count == 2 }
    waitUntil { h.presenter.posted.count == 1 }
    return (h, tray, apns)
  }

  /// An APNs copy (UUID identifier, message id in its `userInfo`) is found: the relay posts no second banner beside it, and
  /// the content replaces the APNs copy itself, silently, under its own identifier (F7).
  func testAnApnsCopyOfTheMessageIsReplacedInPlaceNotPostedBesideAsASocketNotification() throws {
    let (h, _, apns) = relayHintWithApnsCopyInTheTray("h5", collapseId: false)

    XCTAssertEqual(h.recorder.messages.last?.update, true, "the JS update still goes out")
    XCTAssertEqual(h.presenter.posted.count, 1)
    let replaced = try XCTUnwrap(h.presenter.postedReplacing.first ?? nil)
    XCTAssertEqual(replaced.identifier, apns, "under the identifier of the APNs notification")
    XCTAssertEqual(h.presenter.posted.first?.title, "Late title")
    XCTAssertEqual(h.presenter.postedAlerting, [false], "silently")
  }

  /// F1, F2: sinch-push sets `apns-collapse-id` = the message id, so the APNs copy's identifier IS the message id and
  /// cannot be told from the relay's own fallback by it. The relay must still not post its socket notification over it.
  func testAnApnsCopyWithTheCollapseIdIsReplacedAsAnApnsNotificationNotOverpostedAsASocketOne() throws {
    let (h, _, _) = relayHintWithApnsCopyInTheTray("h6", collapseId: true)

    let replaced = try XCTUnwrap(h.presenter.postedReplacing.first ?? nil, "posted through the APNs replacement path")
    XCTAssertEqual(replaced.identifier, "h6")
    XCTAssertFalse(replaced.isSocketPosted)
    XCTAssertEqual(h.presenter.postedReplacing.count, 1)
  }

  func testALateResultAfterAnIdentityChangeIsDroppedSilently() {
    let e2ee = FakeE2ee()
    e2ee.fetchGate = DispatchSemaphore(value: 0)
    e2ee.onOpen = { _, metadata in .hint(copy: SocketE2eeCopy(metadata: metadata, title: nil, body: nil, imageUrl: nil), token: "T") }
    e2ee.onFetch = { _, _ in .opened(copy: self.copy(title: "Late", body: nil), duplicate: false) }
    let h = harness(e2ee)
    h.deliverMessage(sealed("h2", metadata: ["sinch.push.fetch": "T"]))
    e2ee.identityEpoch += 1  // logout while the fetch is out
    e2ee.fetchGate?.signal()
    Thread.sleep(forTimeInterval: 0.3)
    XCTAssertEqual(h.recorder.messages.count, 1)
    XCTAssertEqual(h.presenter.posted.count, 1)
    XCTAssertEqual(h.reports.filter { $0.status == .failed }.count, 0)
  }

  func testAFailedFetchReportsOnceAndLeavesTheFallback() {
    let e2ee = FakeE2ee()
    e2ee.fetchGate = DispatchSemaphore(value: 0)
    e2ee.onOpen = { _, metadata in .hint(copy: SocketE2eeCopy(metadata: metadata, title: nil, body: nil, imageUrl: nil), token: "T") }
    let h = harness(e2ee)
    h.deliverMessage(sealed("h3", metadata: ["sinch.push.fetch": "T"]))
    e2ee.fetchGate?.signal()
    waitUntil { !h.reports.filter({ $0.status == .failed }).isEmpty }
    XCTAssertEqual(h.reports.filter { $0.status == .failed }.map(\.reason), ["e2ee:fetch_failed"])
    XCTAssertEqual(h.recorder.messages.count, 1)
    let statuses = h.reports.map(\.status)
    XCTAssertEqual(statuses.first, .delivered)
    XCTAssertGreaterThan(statuses.firstIndex(of: .failed) ?? -1, 0, "FAILED after the DELIVERED")
  }

  func testASealedOtpHintThatDecryptsToAnUnverifiedOtpIsAHintOnlyAfterTheDelivered() {
    let e2ee = FakeE2ee()
    e2ee.onOpen = { _, _ in .opened(copy: self.copy(["sinch.push.kind": "otp", "sinch.push.message_id": "o1"]), duplicate: false) }
    var hints: [String] = []
    let h = makeHarness(presenter: nil, onOtpHint: { hints.append($0) }, e2ee: e2ee)
    h.handshake()
    h.deliverMessage(sealed("o1", metadata: ["sinch.push.enc": "X"]))
    XCTAssertEqual(hints, ["o1"])
    XCTAssertEqual(h.reports.first?.status, .delivered)
    XCTAssertTrue(h.recorder.messages.isEmpty)
    XCTAssertTrue(h.presenter.posted.isEmpty)
  }

  func testASealedOtpThatOpensToTheFullEnvelopeIsAHintAndNeverAGenericMessage() {
    let e2ee = FakeE2ee()
    e2ee.onOpen = { _, _ in
      .opened(
        copy: self.copy([
          "sinch.push.kind": "otp", "owner": "sinch", "sinch.push.subscriber_id": "sub-1", "sinch.push.message_id": "o2",
        ]), duplicate: false)
    }
    var hints: [String] = []
    let store = FakeSocketStateStore()
    let h = makeHarness(store: store, onOtpHint: { hints.append($0) }, e2ee: e2ee)
    h.handshake()
    h.deliverMessage(sealed("o2", metadata: ["sinch.push.enc": "X"]))
    XCTAssertEqual(hints, ["o2"])
    XCTAssertTrue(h.recorder.messages.isEmpty)
    XCTAssertTrue(store.messages.isEmpty, "never in the pending store")
  }

  func testAPlainPushLosesOnlyAWireKidAndNeverCallsTheOpener() {
    let e2ee = FakeE2ee()
    e2ee.onOpen = { _, _ in XCTFail("not sealed"); return .plain }
    let h = harness(e2ee)
    h.deliverMessage(sealed("p1", metadata: ["sinch.push.kid": "k", "sinch.push.dec": "1", "extra": "e"]))
    let metadata = h.recorder.messages.last?.metadata
    XCTAssertNil(metadata?["sinch.push.kid"])
    XCTAssertNil(metadata?["sinch.push.dec"])
    XCTAssertEqual(metadata?["extra"], "e")
  }

  /// The list is read opened (R3-7): a sealed entry that opens shows its content, one that does not (an unfetched
  /// hint, a key that is gone) shows the stripped fallback; the store itself is never rewritten by a read.
  func testAtLaunchASealedPendingMessageIsReadOpenedWithoutAReportAndTheStoreKeepsTheSealedForm() {
    let e2ee = FakeE2ee()
    var inline = SocketMessageEvent(
      id: "a", sinchMessageId: "s", ackToken: "", title: "New message", body: "fallback", imageUrl: nil,
      metadata: ["sinch.push.enc": "ENV", "owner": "sinch"], importance: 0, trigger: nil, enqueuedAt: 1, receivedAt: 2)
    inline.shown = true
    let hint = SocketMessageEvent(
      id: "b", sinchMessageId: "s2", ackToken: "", title: "New message", body: "fallback", imageUrl: nil,
      metadata: ["sinch.push.kid": "K", "owner": "sinch"], importance: 0, trigger: nil, enqueuedAt: 1, receivedAt: 3)
    let store = FakeSocketStateStore(messages: [inline, hint])
    e2ee.readings["a"] = copy(["owner": "sinch", "k": "v"], title: "Reopened", body: nil)
    e2ee.readings["b"] = SocketE2eeCopy(metadata: ["owner": "sinch"], title: nil, body: nil, imageUrl: nil)
    let h = makeHarness(store: store, e2ee: e2ee, start: false)
    h.client.start()

    let byId = Dictionary(uniqueKeysWithValues: h.client.currentPendingMessages.map { ($0.id, $0) })
    XCTAssertEqual(byId["a"]?.title, "Reopened")
    XCTAssertEqual(byId["a"]?.metadata["k"], "v")
    XCTAssertNil(byId["a"]?.metadata["sinch.push.enc"])
    XCTAssertEqual(byId["b"]?.title, "New message", "an unfetched hint keeps its fallback")
    XCTAssertNil(byId["b"]?.metadata["sinch.push.kid"], "S8: no kid reaches the host")
    XCTAssertTrue(h.reports.isEmpty, "no report for a re-open")
    XCTAssertFalse(store.persistedText(contains: "Reopened"))
    XCTAssertTrue(store.persistedText(contains: "ENV"))
  }

  func testClearingThePendingMessagesDropsTheirFetchedEnvelopes() {
    let e2ee = FakeE2ee()
    e2ee.onOpen = { _, _ in .opened(copy: self.copy(), duplicate: false) }
    let h = harness(e2ee)
    h.deliverMessage(sealed("c1", metadata: ["sinch.push.enc": "X"]))
    h.client.clearPendingMessages()
    waitUntil { !e2ee.retained.isEmpty }
    XCTAssertEqual(e2ee.retained.last, [])
    XCTAssertTrue(h.client.currentPendingMessages.isEmpty)
  }

  func testTheOutboxKeepsTheDeliveredAndTheType700ReportOfOneMessageApart() {
    let store = FakeSocketStateStore()
    let outbox = ReportOutbox(store: store, now: { 5 })
    XCTAssertTrue(outbox.enqueue(messageId: "m", subscriberId: "s"))
    XCTAssertFalse(outbox.enqueue(messageId: "m", subscriberId: "s"))
    XCTAssertTrue(outbox.enqueue(messageId: "m", subscriberId: "s", eventType: ReportEventType.e2eeDecryptFailed))
    XCTAssertFalse(outbox.enqueue(messageId: "m", subscriberId: "s", eventType: ReportEventType.e2eeDecryptFailed))
    XCTAssertFalse(outbox.enqueue(messageId: "m", subscriberId: "s", eventType: 999))
    XCTAssertEqual(outbox.snapshot().map(\.eventType), [300, 700])

    outbox.remove(keys: [("m", "s", ReportEventType.e2eeDecryptFailed)])
    XCTAssertEqual(outbox.snapshot().map(\.eventType), [300])
    outbox.remove(keys: [("m", "s")])
    XCTAssertTrue(outbox.snapshot().isEmpty)
  }

  func testAnOutboxEntryPersistedBeforeE2eeDecodesAsDelivered() throws {
    let entry = try JSONDecoder().decode(
      ReportOutboxEntry.self, from: Data(#"{"messageId":"m","subscriberId":"s","enqueuedAtMs":5}"#.utf8))
    XCTAssertEqual(entry.eventType, ReportEventType.delivered)
  }

  // MARK: K1 (the extension's apns mark), K2, K3, K4, K6

  func testK1TheRelayCopyOfAPushTheExtensionShowedIsADuplicateButTheApnsPathsStayPresent() {
    let key = PushMessageIdentity.metadataKey
    let registry = SeenMessageRegistry(store: FakeSocketStateStore())
    registry.attachApnsMarks { $0 == "m-nse" }
    XCTAssertFalse(registry.markSeen("m-nse"), "the relay drops its copy")
    XCTAssertTrue(registry.contains("m-nse"))
    XCTAssertFalse(registry.containsLocally("m-nse"))

    let decider = PushPresentationDecider(registry: registry)
    XCTAssertEqual(decider.decide(userInfo: [key: "m-nse"], requestIdentifier: nil), .present, "willPresent is not the relay")
    XCTAssertEqual(decider.decide(userInfo: [key: "m-nse"], requestIdentifier: nil), .suppress, "its own mark now")
    let other = SeenMessageRegistry(store: FakeSocketStateStore())
    other.attachApnsMarks { $0 == "m-bg" }
    XCTAssertEqual(
      PushPresentationDecider(registry: other).decideRemoteNotification(
        userInfo: [key: "m-bg", "aps": ["alert": "x"]], appIsActive: true), .present, "active app, alert: looked up locally only")
    XCTAssertEqual(
      PushPresentationDecider(registry: other).decideRemoteNotification(userInfo: [key: "m-bg"], appIsActive: false), .present,
      "a background push the extension rewrote still reaches didReceive")
    XCTAssertFalse(other.markSeen("m-bg"))
  }

  // MARK: K4

  func testK4ALateHintThatOpensToAVerifiedOtpIsOnlyTheHintAndTheCodeNeverReachesJsOrTheStore() {
    let e2ee = FakeE2ee()
    e2ee.onOpen = { _, metadata in
      .hint(copy: SocketE2eeCopy(metadata: metadata.filter { $0.key != "sinch.push.fetch" }, title: nil, body: nil, imageUrl: nil), token: "T-OTP")
    }
    e2ee.onFetch = { _, _ in
      .opened(
        copy: self.copy([
          "sinch.push.kind": "otp", "owner": "sinch", "sinch.push.subscriber_id": "sub-1", "sinch.push.message_id": "k4",
        ], title: "Your code", body: "987654"), duplicate: false)
    }
    var hints: [String] = []
    let store = FakeSocketStateStore()
    let h = makeHarness(store: store, onOtpHint: { hints.append($0) }, e2ee: e2ee)
    h.presenter.acceptsPost = true
    h.handshake()
    h.deliverMessage(sealed("k4", metadata: ["sinch.push.fetch": "T-OTP"]))
    waitUntil { !hints.isEmpty }
    XCTAssertEqual(hints, ["k4"])
    waitUntil { e2ee.retained.contains([]) }
    XCTAssertEqual(h.recorder.messages.count, 1, "only the fallback; no update event")
    XCTAssertEqual(h.presenter.posted.count, 1, "no second post")
    XCTAssertFalse(store.persistedText(contains: "987654"))
    XCTAssertEqual(h.client.currentPendingMessages.first?.title, "New message")
    XCTAssertTrue(e2ee.retained.contains([]), "the fetched envelope is dropped: the stored entry stays the plain fallback")
  }

  func testK4AnUnverifiedOtpFromALateHintIsDroppedWithNoHint() {
    let e2ee = FakeE2ee()
    e2ee.onOpen = { _, metadata in
      .hint(copy: SocketE2eeCopy(metadata: metadata, title: nil, body: nil, imageUrl: nil), token: "T-OTP2")
    }
    e2ee.onFetch = { _, _ in
      .opened(copy: self.copy(["sinch.push.kind": "otp", "sinch.push.message_id": "k4b"], title: nil, body: nil), duplicate: false)
    }
    var hints: [String] = []
    let h = makeHarness(onOtpHint: { hints.append($0) }, e2ee: e2ee)
    h.handshake()
    h.deliverMessage(sealed("k4b", metadata: ["sinch.push.fetch": "T-OTP2"]))
    waitUntil { e2ee.fetchCalls > 0 }
    Thread.sleep(forTimeInterval: 0.2)
    XCTAssertEqual(hints, [])
    XCTAssertEqual(h.recorder.messages.count, 1)
  }

  func testK1TheRelayDropsItsCopyOfAMessageTheExtensionMarked() {
    let e2ee = FakeE2ee()
    e2ee.apns = ["a1"]
    let registry = SeenMessageRegistry(store: FakeSocketStateStore())
    registry.attachApnsMarks { e2ee.apnsMarked(messageId: $0) }
    let h = makeHarness(presenter: nil, registry: registry, e2ee: e2ee)
    h.presenter.acceptsPost = true
    h.handshake()
    h.deliverMessage(sealed("a1", metadata: ["sinch.push.enc": "X"]))
    XCTAssertTrue(h.recorder.messages.isEmpty, "no JS event, no pending entry")
    XCTAssertTrue(h.presenter.posted.isEmpty, "and no second banner")
    XCTAssertEqual(h.reports.first?.status, .delivered, "the relay is still acknowledged")
  }

  func testK6TheOutboxSendsOneReportPerMessageAndTypeEvenAfterTheAckRemovedIt() {
    let store = FakeSocketStateStore()
    let outbox = ReportOutbox(store: store, now: { 5 })
    XCTAssertTrue(outbox.enqueue(messageId: "m", subscriberId: "s"))
    outbox.remove(keys: [("m", "s")])
    XCTAssertFalse(outbox.enqueue(messageId: "m", subscriberId: "s"), "acknowledged and removed: not queued again")
    XCTAssertTrue(outbox.enqueue(messageId: "m", subscriberId: "s", eventType: ReportEventType.e2eeDecryptFailed))
    outbox.remove(keys: [("m", "s", ReportEventType.e2eeDecryptFailed)])
    XCTAssertFalse(outbox.enqueue(messageId: "m", subscriberId: "s", eventType: ReportEventType.e2eeDecryptFailed))
    XCTAssertTrue(outbox.enqueue(messageId: "m", subscriberId: "other"), "the key includes the subscriber")
    // A new process: the persisted entries seed the handled set.
    let again = ReportOutbox(store: store, now: { 5 })
    XCTAssertFalse(again.enqueue(messageId: "m", subscriberId: "other"))
  }

  /// P9: the app's half of "the DELIVERED is accounted for": queued, or queued once and acknowledged since.
  func testTheOutboxKnowsWhichReportsWereQueuedEvenAfterTheAckRemovedThem() {
    let outbox = ReportOutbox(store: FakeSocketStateStore(), now: { 5 })
    XCTAssertFalse(outbox.hasHandled(messageId: "m", subscriberId: "s"))
    outbox.enqueue(messageId: "m", subscriberId: "s")
    XCTAssertTrue(outbox.hasHandled(messageId: "m", subscriberId: "s"))
    XCTAssertFalse(outbox.hasHandled(messageId: "m", subscriberId: "s", eventType: ReportEventType.e2eeDecryptFailed))
    outbox.remove(keys: [("m", "s")])
    XCTAssertTrue(outbox.hasHandled(messageId: "m", subscriberId: "s"), "acknowledged and removed: still accounted for")
    XCTAssertFalse(outbox.hasHandled(messageId: "m", subscriberId: "other"))
  }

  func testK6TheHandledSetIsBounded() {
    let outbox = ReportOutbox(store: FakeSocketStateStore(), now: { 5 })
    XCTAssertTrue(outbox.enqueue(messageId: "first", subscriberId: "s"))
    outbox.remove(keys: [("first", "s")])
    for i in 0..<ReportOutbox.handledCapacity {
      XCTAssertTrue(outbox.enqueue(messageId: "n\(i)", subscriberId: "s"))
      outbox.remove(keys: [("n\(i)", "s")])
    }
    XCTAssertTrue(outbox.enqueue(messageId: "first", subscriberId: "s"), "evicted: the oldest key is forgotten")
  }
}
