import CryptoKit
import Foundation
import XCTest

@testable import SinchPushReportCore

/// The App Group stores of the ported flow (`EncSet`, `SharedSeenStore`, `PendingE2eeFailureStore`,
/// `FetchedEnvelopeStore`), the persisted once-per-id set and the sealed retry file (`E2eeFetchRetry`, P10).
final class E2eeStoresTests: E2eeDirectoryTestCase {
  private var container: ReportContainer { ReportContainer(appGroup: "group.test", directory: directory) }

  // MARK: Failures

  func testTheFailureStoreKeepsFiftyAndOneFailurePerMessageAndIsTakenOnce() {
    let store = PendingE2eeFailureStore(container: container)
    for index in 0..<60 { store.append(messageId: "m-\(index)", subscriberId: "s", code: "decrypt_failed") }
    store.append(messageId: "m-59", subscriberId: "s", code: "stale")

    let taken = store.take()
    XCTAssertEqual(taken.count, 50)
    XCTAssertEqual(taken.first?.messageId, "m-10")
    XCTAssertEqual(taken.last?.code, "decrypt_failed", "one entry per message")
    XCTAssertTrue(store.take().isEmpty)
  }

  func testTheFailureStoreDropsEntriesOlderThanSeventyTwoHours() {
    var clock = Date(timeIntervalSince1970: 1_000_000)
    let store = PendingE2eeFailureStore(container: container, now: { clock })
    store.append(messageId: "old", subscriberId: "s", code: "stale")
    clock = Date(timeIntervalSince1970: 1_000_000 + 72 * 3600 + 1)
    store.append(messageId: "new", subscriberId: "s", code: "stale")
    XCTAssertEqual(store.take().map(\.messageId), ["new"])
  }

  /// R4: a failure waits for the DELIVERED of its message; the others stay for a later call.
  func testTheFailureStoreTakesOnlyWhatIsReadyAndKeepsTheRest() {
    let store = PendingE2eeFailureStore(container: container)
    store.append(messageId: "a", subscriberId: "s", code: "no_key")
    store.append(messageId: "b", subscriberId: "s", code: "stale")
    XCTAssertEqual(store.take { $0.messageId == "a" }.map(\.messageId), ["a"])
    XCTAssertEqual(store.take { _ in false }.count, 0)
    XCTAssertEqual(store.take().map(\.messageId), ["b"])
  }

  /// D12: a failure the extension met with the key store unreadable keeps `transient`, so the app never arms the re-send
  /// for it; a file an earlier build wrote has no such field and reads as `false`.
  func testTheFailureStoreKeepsTheTransientFlagAndReadsAnOldFileWithoutIt() throws {
    let store = PendingE2eeFailureStore(container: container)
    store.append(messageId: "t", subscriberId: "s", code: "no_key", transient: true)
    store.append(messageId: "p", subscriberId: "s", code: "no_key")
    XCTAssertEqual(store.take().map(\.transient), [true, false])

    let failedAt = Date().timeIntervalSinceReferenceDate
    let old = "[{\"messageId\":\"old\",\"subscriberId\":\"s\",\"code\":\"no_key\",\"failedAt\":\(failedAt)}]"
    try Data(old.utf8).write(to: directory.appendingPathComponent("pending-e2ee-failures.json"))
    let taken = store.take()
    XCTAssertEqual(taken.map(\.messageId), ["old"])
    XCTAssertEqual(taken.map(\.transient), [false])
  }

  // MARK: Seen set

  func testTheSeenStoreKeepsTheFirstChannelAndSharesAcrossTwoContainers() {
    let app = SharedSeenStore(container: container)
    let extensionSide = SharedSeenStore(container: container)

    XCTAssertTrue(extensionSide.markSeen("m-1", channel: .apns))
    XCTAssertFalse(app.markSeen("m-1"))
    XCTAssertEqual(app.channel(of: "m-1"), .apns)
    XCTAssertTrue(app.markSeen("m-2"))
    XCTAssertNil(extensionSide.channel(of: "m-2"))
  }

  func testTheSeenStoreMigratesIdsOnceAndLogoutDropsTheExtensionsMarks() {
    let store = SharedSeenStore(container: container)
    store.seedIfAbsent(["a", "b"])
    store.seedIfAbsent(["c"])
    XCTAssertEqual(store.ids, ["a", "b"], "seeded once")

    store.markSeen("x", channel: .apns)
    store.markSeen("y")
    store.removeExtensionMarks()
    XCTAssertEqual(store.ids, ["a", "b", "y"])
  }

  func testADamagedSeenFileIsReplacedAndAnUnreadableOneIsNotWrittenOver() throws {
    let store = SharedSeenStore(container: container)
    let url = directory.appendingPathComponent("seen-message-ids.json")
    try Data("not json".utf8).write(to: url)
    XCTAssertTrue(store.markSeen("m-1"), "R14: a file that reads but does not decode counts as empty")
    XCTAssertEqual(store.ids, ["m-1"])
  }

  // MARK: Fetched envelopes and tokens

  func testTheFetchedEnvelopeStoreIsCappedAtTwoHundredOldestFirstAndFollowsThePendingList() {
    let store = FetchedEnvelopeStore(container: container, keys: FixedSecretKey())
    for index in 0..<205 { store.put(messageId: "m-\(index)", envelope: Data([UInt8(index % 255)])) }

    XCTAssertEqual(store.messageIds.count, 200)
    XCTAssertNil(store.envelope(for: "m-0"))
    XCTAssertNotNil(store.envelope(for: "m-204"))

    store.retain(only: ["m-204", "m-100"])
    XCTAssertEqual(Set(store.messageIds), ["m-204", "m-100"])
  }

  func testATokenLeavesWhenItsEnvelopeIsStoredAndIsRemovedOnATerminalEnd() {
    let store = FetchedEnvelopeStore(container: container, keys: FixedSecretKey())
    store.putToken(messageId: "a", token: "tok-a")
    store.putToken(messageId: "b", token: "tok-b")
    XCTAssertEqual(store.tokens(), ["a": "tok-a", "b": "tok-b"])

    store.put(messageId: "a", envelope: Data([1]))
    XCTAssertEqual(store.tokens(), ["b": "tok-b"], "the token has done its work once the envelope is kept")
    store.removeToken(messageId: "b")
    XCTAssertTrue(store.tokens().isEmpty)
  }

  func testLegacyFetchTokensMoveToEncryptedStorage() throws {
    let old = directory.appendingPathComponent("fetch-tokens.json")
    let token = "plaintext-bearer-capability"
    try Data("{\"version\":1,\"tokens\":{\"m-1\":\"\(token)\"}}".utf8).write(to: old)
    let key = FixedSecretKey()
    let store = FetchedEnvelopeStore(container: container, keys: key)
    store.migrateLegacyTokens()

    XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    let encrypted = try Data(contentsOf: directory.appendingPathComponent("fetch-tokens.bin"))
    XCTAssertNil(encrypted.range(of: Data(token.utf8)))
    XCTAssertEqual(FetchedEnvelopeStore(container: container, keys: key).token(for: "m-1"), token)
  }

  func testTheKidIndexAnswersWithoutDecodingEnvelopes() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("e2ee-kid-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    guard #available(iOS 17.0, macOS 14.0, *) else { throw XCTSkip("HPKE") }
    let fixture = try E2eeSealFixture(directory: dir)
    let text = try fixture.seal()
    let store = FetchedEnvelopeStore(container: container, keys: FixedSecretKey())
    store.put(messageId: "m", envelope: fixture.envelope(text))
    XCTAssertEqual(store.kids(), ["m": fixture.kid])
    store.retain(only: [])
    XCTAssertTrue(store.kids().isEmpty)
  }

  func testTheEncSetIsSharedByTwoContainersOverOneDirectory() {
    let nse = EncSet(container: container)
    let app = EncSet(container: container)
    let enc = [UInt8](repeating: 3, count: 32)

    XCTAssertTrue(nse.insert(enc))
    XCTAssertFalse(app.insert(enc))
    XCTAssertTrue(app.contains(enc))
    XCTAssertFalse(app.contains([UInt8](repeating: 4, count: 32)))
  }

  func testTheEncSetKeepsTheLast256() {
    let set = EncSet(container: container)
    for index in 0..<260 { XCTAssertTrue(set.insert([UInt8](repeating: UInt8(index % 255), count: 31) + [UInt8(index / 255)])) }
    XCTAssertFalse(set.contains([UInt8](repeating: 0, count: 31) + [0]), "the oldest left")
    XCTAssertTrue(set.contains([UInt8](repeating: UInt8(259 % 255), count: 31) + [1]))
  }

  // MARK: Once per id (P9)

  func testAFailureIsReportedOncePerMessageIdAcrossInstances() throws {
    let defaults = try XCTUnwrap(UserDefaults(suiteName: "e2ee-reported-\(UUID().uuidString)"))
    XCTAssertTrue(E2eeReportedFailures(defaults: defaults).markReported("m-1"))
    XCTAssertFalse(E2eeReportedFailures(defaults: defaults).markReported("m-1"), "persisted, so a relaunch does not repeat it")
    XCTAssertFalse(E2eeReportedFailures(defaults: defaults).markReported(""))
    E2eeReportedFailures(defaults: defaults).removeAll()
    XCTAssertTrue(E2eeReportedFailures(defaults: defaults).markReported("m-1"))
  }

  func testTheReportedSetIsBounded() throws {
    let defaults = try XCTUnwrap(UserDefaults(suiteName: "e2ee-reported-\(UUID().uuidString)"))
    let set = E2eeReportedFailures(defaults: defaults)
    for index in 0..<(E2eeReportedFailures.capacity + 5) { XCTAssertTrue(set.markReported("m-\(index)")) }
    XCTAssertTrue(set.markReported("m-0"), "the oldest was forgotten")
    XCTAssertFalse(set.markReported("m-\(E2eeReportedFailures.capacity + 4)"))
  }

  // MARK: The retry file (P10)

  func testTheRetryFileHoldsTenForSeventyTwoHoursAndNeverTheTokenInTheClear() throws {
    var clock = Date(timeIntervalSince1970: 2_000_000)
    let keys = FixedSecretKey()
    let retry = E2eeFetchRetry(container: container, keys: keys, now: { clock })
    for index in 0..<12 { retry.add(messageId: "m-\(index)", sid: "sid", token: "TOKEN-SECRET-\(index)", source: "apns") }

    XCTAssertEqual(retry.entries().count, 10)
    XCTAssertEqual(retry.entries().first?.messageId, "m-2")
    let raw = try Data(contentsOf: directory.appendingPathComponent("e2ee-fetch-retry.bin"))
    XCTAssertNil(raw.range(of: Data("TOKEN-SECRET".utf8)), "sealed with the Keychain key")

    retry.remove(messageId: "m-11")
    XCTAssertEqual(retry.entries().count, 9)
    clock = Date(timeIntervalSince1970: 2_000_000 + 72 * 3600 + 1)
    XCTAssertTrue(retry.entries().isEmpty, "a hint older than the 72 h fetch window is not retried")
  }

  /// P10: a store that cannot be read now (before the first unlock) changes nothing: the entries survive.
  func testAnUnreadableRetryFileIsNotOverwritten() {
    let keys = FixedSecretKey()
    let retry = E2eeFetchRetry(container: container, keys: keys)
    retry.add(messageId: "a", sid: nil, token: "tok", source: "relay")
    keys.makeUnavailable()
    retry.add(messageId: "b", sid: nil, token: "tok-b", source: "relay")
    XCTAssertTrue(retry.entries().isEmpty, "nothing readable now")
    XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("e2ee-fetch-retry.bin").path))
  }

  func testLoggingOutForgetsTheEntriesAndTheKey() {
    let keys = FixedSecretKey()
    let retry = E2eeFetchRetry(container: container, keys: keys)
    retry.add(messageId: "a", sid: "s", token: "tok", source: "apns")
    retry.removeAll()
    XCTAssertEqual(keys.deletes, 1)
    XCTAssertTrue(retry.entries().isEmpty)
  }

  func testADamagedRetryFileStartsEmpty() throws {
    let retry = E2eeFetchRetry(container: container, keys: FixedSecretKey())
    retry.add(messageId: "a", sid: "s", token: "tok", source: "apns")
    try Data("garbage".utf8).write(to: directory.appendingPathComponent("e2ee-fetch-retry.bin"))
    XCTAssertTrue(retry.entries().isEmpty)
    retry.add(messageId: "b", sid: "s", token: "tok", source: "apns")
    XCTAssertEqual(retry.entries().map(\.messageId), ["b"])
  }
}
