import CryptoKit
import Foundation
import XCTest

@testable import SinchPushReportCore

private let day: Int64 = 24 * 3600

/// The key lifecycle of CONTRACT E14, E15, F5, F9 and the part 4 "store logic" row, on real files in a
/// temporary directory (the App Group container stand-in).
@available(iOS 17.0, macOS 14.0, *)
final class E2eeKeyStoreTests: E2eeDirectoryTestCase {

  private var now: Int64 = 1_000_000
  private var capable = true
  private var installation: String? = "8f1a2b3c-4d5e-6f70-8192-a3b4c5d6e7f8"
  private var wipes = 0
  private var counter = 0

  private func nextKey() -> [UInt8] {
    counter += 1
    return Array(SHA256.hash(data: Data("test-key-\(counter)".utf8)))
  }

  private func makeStore() -> E2eeKeyStore {
    E2eeKeyStore(
      directory: directory, nowSeconds: { [unowned self] in self.now }, installationId: { [unowned self] in self.installation },
      capable: { [unowned self] in self.capable }, generatePrivateKey: { [unowned self] in self.nextKey() },
      onWipe: { [unowned self] in self.wipes += 1 })
  }

  private func ready(_ store: E2eeKeyStore, appId: String = "app", userId: String = "user") -> E2eeKeyStore {
    store.bindIdentity(appId: appId, userId: userId)
    return store
  }

  private func offer(_ store: E2eeKeyStore, appId: String = "app") -> (publicKey: [UInt8], keyId: String, createdAt: Int64) {
    guard case .key(let publicKey, let keyId, let createdAt) = store.getKey(appId: appId) else {
      XCTFail("expected a key offer")
      return ([], "", 0)
    }
    return (publicKey, keyId, createdAt)
  }

  private func held(_ store: E2eeKeyStore) -> [E2eeKeyRecord] {
    guard case .keys(let records) = store.heldKeys() else {
      XCTFail("keys unavailable")
      return []
    }
    return records
  }

  func testTheFirstKeyIsPendingAndKeptUntilASubscribeConfirmsIt() {
    let store = ready(makeStore())
    let first = offer(store)
    XCTAssertEqual(first.publicKey.count, 32)
    XCTAssertEqual(first.keyId, E2eeBase64Url.encode(E2eeHpke.kid(publicKey: first.publicKey)))
    XCTAssertEqual(first.createdAt, now)
    XCTAssertEqual(held(store).map(\.state), [.pending])
    XCTAssertNil(held(store)[0].registeredAtSeconds)
    // A Subscribe that failed: the next attempt resends the same key, nothing stacks.
    now += 100
    XCTAssertEqual(offer(store).keyId, first.keyId)
    XCTAssertEqual(held(store).count, 1)
  }

  func testConfirmPromotesToCurrentAndSetsRegisteredAtAndTheMarker() {
    let store = ready(makeStore())
    let first = offer(store)
    now += 50
    XCTAssertTrue(store.confirmKey(first.keyId))
    XCTAssertEqual(held(store)[0].state, .current)
    XCTAssertEqual(held(store)[0].registeredAtSeconds, now)
    XCTAssertTrue(store.markers().registeredOnce)
    XCTAssertFalse(store.confirmKey(first.keyId))
    XCTAssertFalse(store.confirmKey("AAAAAAAAAAA"))
    XCTAssertEqual(offer(store).keyId, first.keyId)
  }

  func testRotationStartsAtThirtyDaysFromRegisteredAtNotFromGeneration() {
    let store = ready(makeStore())
    let first = offer(store)
    now += 40 * day  // generated long before it was registered: age must not count from here
    store.confirmKey(first.keyId)
    now += 29 * day
    XCTAssertEqual(offer(store).keyId, first.keyId)
    now += 1 * day
    let second = offer(store)
    XCTAssertNotEqual(first.keyId, second.keyId)
    XCTAssertEqual(Set(held(store).map(\.state)), [.current, .pending])
    // The pending key is offered again; unregistered keys never stack.
    now += 5 * day
    XCTAssertEqual(offer(store).keyId, second.keyId)
    XCTAssertEqual(held(store).count, 2)
    store.confirmKey(second.keyId)
    let states = Dictionary(uniqueKeysWithValues: held(store).map { ($0.kid, $0.state) })
    XCTAssertEqual(states[first.keyId], .previous)
    XCTAssertEqual(states[second.keyId], .current)
  }

  func testTheOldKeyStaysFourteenDaysAfterTheSuccessorWasRegisteredThenGoes() {
    let store = ready(makeStore())
    let first = offer(store)
    store.confirmKey(first.keyId)
    now += 31 * day
    let second = offer(store)
    store.confirmKey(second.keyId)
    now += 13 * day
    XCTAssertEqual(Set(held(store).map(\.kid)), [first.keyId, second.keyId])
    now += 1 * day
    XCTAssertEqual(held(store).map(\.kid), [second.keyId])
  }

  func testASecondRotationDropsTheOlderPrevious() {
    let store = ready(makeStore())
    let a = offer(store)
    store.confirmKey(a.keyId)
    now += 31 * day
    let b = offer(store)
    store.confirmKey(b.keyId)
    now += 31 * day
    let c = offer(store)
    store.confirmKey(c.keyId)
    XCTAssertEqual(Set(held(store).map(\.kid)), [b.keyId, c.keyId])
  }

  func testTheLastAcknowledgedKeyIsNeverDeleted() {
    let store = ready(makeStore())
    let a = offer(store)
    store.confirmKey(a.keyId)
    now += 400 * day  // an idle device: the only key is far past rotation and stays
    XCTAssertEqual(held(store).map(\.kid), [a.keyId])
    let pending = offer(store)
    XCTAssertNotEqual(a.keyId, pending.keyId)
    now += 400 * day  // a failed Subscribe for its successor leaves it in place and openable
    XCTAssertEqual(Set(held(store).map(\.kid)), [a.keyId, pending.keyId])
  }

  func testTheDecryptorAcceptsAPendingKid() throws {
    let store = ready(makeStore())
    let pending = offer(store)
    let record = held(store)[0]
    XCTAssertEqual(record.kid, pending.keyId)
    let opener = TestOpener(keys: { store.heldKeys() }, nowSeconds: { [unowned self] in self.now })
    let text = try TestSealer.seal(
      publicKey: pending.publicKey, appId: record.appId, installationId: record.installationId,
      sid: "01HZX0K9AGQ0M5T3V7W2YB6N4C", plaintext: Proto.content(title: "t", body: "b", sealedAt: now))
    XCTAssertEqual(try opener.open(text).content.title, "t")
  }

  func testAUserHashMismatchWipesEveryKeyAndTheMarkersAndCallsOnWipe() {
    let store = ready(makeStore(), userId: "alice")
    let a = offer(store)
    store.confirmKey(a.keyId)
    XCTAssertTrue(store.markers().registeredOnce)
    XCTAssertFalse(store.bindIdentity(appId: "app", userId: "alice"))  // same user: nothing happens
    XCTAssertEqual(wipes, 0)
    XCTAssertTrue(store.bindIdentity(appId: "app", userId: "bob"))
    XCTAssertEqual(wipes, 1)
    XCTAssertTrue(held(store).isEmpty)
    XCTAssertEqual(store.markers(), E2eeMarkers())
    // Another app id with the same user id is another identity too.
    let b = offer(store)
    store.confirmKey(b.keyId)
    XCTAssertTrue(store.bindIdentity(appId: "other-app", userId: "bob"))
  }

  func testTheUserHashIsHexSha256OfAppIdZeroUserIdAndTheRawUserIdIsNeverStored() throws {
    var input = Data("app".utf8)
    input.append(0)
    input.append(Data("user".utf8))
    let expected = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    XCTAssertEqual(E2eeKeyStore.userHash(appId: "app", userId: "user"), expected)
    XCTAssertEqual(expected.count, 64)
    let store = ready(makeStore(), userId: "very-secret-user-id")
    _ = offer(store)
    let file = try String(contentsOf: directory.appendingPathComponent("e2ee-keys.json"))
    XCTAssertFalse(file.contains("very-secret-user-id"))
    XCTAssertEqual(held(store)[0].userHash, E2eeKeyStore.userHash(appId: "app", userId: "very-secret-user-id"))
  }

  func testFailedKeyDeletionKeepsTheGenerationRetiredAcrossStoreInstances() throws {
    let store = ready(makeStore())
    _ = offer(store)
    let retired = try XCTUnwrap(store.deliveryGeneration)
    let blocked = E2eeKeyStore(directory: directory, installationId: { self.installation }, removeItem: { _ in
      throw CocoaError(.fileWriteNoPermission)
    })

    XCTAssertFalse(blocked.clear())
    let restarted = makeStore()
    XCTAssertNil(restarted.deliveryGeneration)
    XCTAssertTrue(restarted.retiredDeliveryGenerations.contains(retired))
    XCTAssertFalse(restarted.commitDelivery(generation: retired) { XCTFail("stale delivery committed") })
    guard case .unavailable = restarted.heldKeys() else { return XCTFail("retired keys remain unusable") }

    restarted.retryRetiredKeyDeletion()
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("e2ee-keys.json").path))
    XCTAssertNotNil(restarted.deliveryGeneration)
    XCTAssertNotEqual(restarted.deliveryGeneration, retired)
  }

  func testLogoutDeletesKeysAndNeverWithdraws() {
    let store = ready(makeStore())
    let a = offer(store)
    store.confirmKey(a.keyId)
    store.clear()
    XCTAssertTrue(held(store).isEmpty)
    XCTAssertEqual(store.markers(), E2eeMarkers())  // no withdraw pending
    XCTAssertEqual(store.getKey(appId: "app"), .noKey)  // nothing until a new identity is bound
    XCTAssertEqual(wipes, 1)
    store.bindIdentity(appId: "app", userId: "next")
    XCTAssertNotEqual(offer(store).keyId, a.keyId)
  }

  func testWithdrawIsDrivenByTheTwoMarkersAndKeysGoOnlyAfterItSucceeded() {
    let store = ready(makeStore())
    let a = offer(store)
    store.confirmKey(a.keyId)
    capable = false  // the host stopped configuring the extension, or the platform lost the capability
    XCTAssertEqual(store.getKey(appId: "app"), .withdraw)
    XCTAssertEqual(store.markers(), E2eeMarkers(registeredOnce: true, withdrawPending: true))
    // Offered on every call until confirmed; the keys are still there so in-flight envelopes open.
    XCTAssertEqual(store.getKey(appId: "app"), .withdraw)
    XCTAssertEqual(held(store).map(\.kid), [a.keyId])
    XCTAssertEqual(wipes, 0)
    store.confirmWithdraw()
    XCTAssertTrue(held(store).isEmpty)
    XCTAssertEqual(store.markers(), E2eeMarkers())
    XCTAssertEqual(wipes, 1)
    XCTAssertEqual(store.getKey(appId: "app"), .noKey)  // nothing was ever registered since
  }

  /// Native `prepareSubscribe`: an owed withdraw is sent again by every Subscribe until one succeeds, even when the
  /// capability came back meanwhile; only then are the keys wiped and a new one registered.
  func testAnOwedWithdrawIsNotCancelledWhenTheCapabilityReturns() {
    let store = ready(makeStore())
    let a = offer(store)
    store.confirmKey(a.keyId)
    capable = false
    XCTAssertEqual(store.getKey(appId: "app"), .withdraw)
    capable = true  // the host configured the extension again before the withdraw went out
    XCTAssertEqual(store.getKey(appId: "app"), .withdraw)
    XCTAssertEqual(store.markers(), E2eeMarkers(registeredOnce: true, withdrawPending: true))
    XCTAssertEqual(held(store).map(\.kid), [a.keyId], "in-flight envelopes still open")

    store.confirmWithdraw()
    XCTAssertTrue(held(store).isEmpty)
    XCTAssertEqual(store.markers(), E2eeMarkers())
    XCTAssertNotEqual(offer(store).keyId, a.keyId, "after it, a normal Subscribe registers a new key")
  }

  /// R3-7: a `previous` key a stored entry is still sealed to outlives its grace and the next rotation.
  func testAPreviousKeyAStoredEntryIsSealedToIsKeptPastItsGraceAndTheNextRotation() {
    var inUse: Set<String> = []
    let store = E2eeKeyStore(
      directory: directory, nowSeconds: { [unowned self] in self.now }, installationId: { [unowned self] in self.installation },
      capable: { true }, isKidInUse: { inUse.contains($0) }, generatePrivateKey: { [unowned self] in self.nextKey() })
    store.bindIdentity(appId: "app", userId: "user")
    let a = offer(store)
    store.confirmKey(a.keyId)
    now += 31 * day
    let b = offer(store)
    store.confirmKey(b.keyId)
    now += 15 * day  // past the 14 days of grace
    XCTAssertEqual(held(store).map(\.kid), [b.keyId])

    inUse = [a.keyId]
    XCTAssertEqual(Set(held(store).map(\.kid)), [a.keyId, b.keyId])
    now += 31 * day
    let c = offer(store)
    store.confirmKey(c.keyId)
    XCTAssertEqual(Set(held(store).map(\.kid)), [a.keyId, b.keyId, c.keyId], "a is kept; the demoted b too")

    now += 15 * day
    XCTAssertEqual(Set(held(store).map(\.kid)), [a.keyId, c.keyId], "b's grace is over and no entry needs it")
    inUse = []
    XCTAssertEqual(held(store).map(\.kid), [c.keyId], "nothing needs the old ones now")
  }

  func testNoCapabilityAndNoRegistrationIsSimplyNoKey() {
    capable = false
    let store = ready(makeStore())
    XCTAssertEqual(store.getKey(appId: "app"), .noKey)
    XCTAssertEqual(store.markers(), E2eeMarkers())
    XCTAssertTrue(held(store).isEmpty)
  }

  func testTheMarkersSurviveAKeyWipeOfTheRecordItself() throws {
    let store = ready(makeStore())
    let a = offer(store)
    store.confirmKey(a.keyId)
    try FileManager.default.removeItem(at: directory.appendingPathComponent("e2ee-keys.json"))
    capable = false
    XCTAssertEqual(store.getKey(appId: "app"), .withdraw)
  }

  func testAnUnreadableStoreWhileTheCapabilityHoldsRegeneratesAndNeverWithdraws() throws {
    let store = ready(makeStore())
    let a = offer(store)
    store.confirmKey(a.keyId)
    try Data("not json".utf8).write(to: directory.appendingPathComponent("e2ee-keys.json"))
    guard case .key(_, let keyId, _) = store.getKey(appId: "app") else { return XCTFail("expected a regenerated key") }
    XCTAssertNotEqual(keyId, a.keyId)
    XCTAssertFalse(store.markers().withdrawPending)
  }

  func testATransientlyUnavailableStoreChangesNothing() throws {
    let store = ready(makeStore())
    let a = offer(store)
    store.confirmKey(a.keyId)
    let url = directory.appendingPathComponent("e2ee-keys.json")
    let before = try Data(contentsOf: url)
    // File protection before first unlock shows up as a read permission error; chmod makes the same error.
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    XCTAssertEqual(store.getKey(appId: "app"), .noKey)
    XCTAssertEqual(store.heldKeys(), .unavailable)
    XCTAssertFalse(store.confirmKey(a.keyId))
    XCTAssertEqual(store.markers(), E2eeMarkers(registeredOnce: true))
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    XCTAssertEqual(try Data(contentsOf: url), before)
    XCTAssertEqual(held(store).map(\.kid), [a.keyId])
  }

  /// N2: only a permission / protected-data error is "not readable right now"; anything else will not heal.
  func testOnlyAPermissionErrorIsUnavailableAnyOtherReadFailureIsUnreadable() throws {
    let cocoaDenied = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
    XCTAssertTrue(E2eeKeyStore.isPermissionError(cocoaDenied))
    XCTAssertTrue(E2eeKeyStore.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
    XCTAssertTrue(E2eeKeyStore.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))))
    XCTAssertTrue(
      E2eeKeyStore.isPermissionError(
        NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])))
    XCTAssertFalse(E2eeKeyStore.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError)))
    XCTAssertFalse(E2eeKeyStore.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))))
    XCTAssertFalse(E2eeKeyStore.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: NSFileReadTooLargeError)))

    // On a real file: a directory where the key file should be cannot be read as a file, and is no
    // permission problem: unreadable (no keys), so getKey regenerates instead of waiting forever.
    let store = ready(makeStore())
    let url = directory.appendingPathComponent("e2ee-keys.json")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    XCTAssertEqual(store.heldKeys(), .keys([]))
    // And chmod 000 is still the unavailable case.
    try FileManager.default.removeItem(at: url)
    _ = offer(store)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    XCTAssertEqual(store.heldKeys(), .unavailable)
  }

  /// S9: the private keys are never in a backup, and an atomic rewrite does not lose the flag.
  func testTheKeyFileIsExcludedFromBackupAfterEveryWrite() throws {
    let store = ready(makeStore())
    let url = directory.appendingPathComponent("e2ee-keys.json")
    // A fresh URL per read: a `URL` caches resource values, which would hide the change.
    func excluded() throws -> Bool? {
      try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    }
    let a = offer(store)  // first write
    XCTAssertEqual(try excluded(), true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = false  // what an atomic rewrite does to the flag
    var mutable = url
    try mutable.setResourceValues(values)
    XCTAssertEqual(try excluded(), false)
    XCTAssertTrue(store.confirmKey(a.keyId))  // second write
    XCTAssertEqual(try excluded(), true)
    now += 31 * day
    _ = offer(store)  // rotation: a third write
    XCTAssertEqual(try excluded(), true)
  }

  func testARecordForAnotherInstallationIsDiscardedAndReplaced() {
    let store = ready(makeStore())
    let a = offer(store)
    store.confirmKey(a.keyId)
    installation = "00000000-0000-4000-8000-000000000000"  // reinstall with a new id, the old record survived (K7)
    let b = offer(store)
    XCTAssertNotEqual(a.keyId, b.keyId)
    XCTAssertEqual(held(store).map(\.kid), [b.keyId])
    XCTAssertEqual(held(store)[0].installationId, installation)
  }

  func testNoInstallationIdOrNoBoundIdentityMeansNoKey() {
    installation = nil
    XCTAssertEqual(ready(makeStore()).getKey(appId: "app"), .noKey)
    installation = "x"
    XCTAssertEqual(makeStore().getKey(appId: "app"), .noKey)  // identity never bound
    XCTAssertEqual(ready(makeStore()).getKey(appId: "another-app"), .noKey)  // not the bound app
  }

  func testTheStoreIsSharedByTwoInstancesLikeTheAppAndTheExtension() {
    let app = ready(makeStore())
    let a = offer(app)
    app.confirmKey(a.keyId)
    let extensionSide = E2eeKeyStore(directory: directory, installationId: { nil })  // reads only
    guard case .keys(let records) = extensionSide.heldKeys() else { return XCTFail("keys unavailable") }
    XCTAssertEqual(records.map(\.kid), [a.keyId])
    XCTAssertEqual(records[0].state, .current)
  }

  func testTheRecordNeverShowsTheKeyInItsDescriptionAndTheFileHoldsItBase64urlOnly() throws {
    let store = ready(makeStore(), appId: "App|With/odd chars\u{00E9}")
    _ = offer(store, appId: "App|With/odd chars\u{00E9}")
    let record = held(store)[0]
    XCTAssertFalse(record.description.contains(record.sk.hex))
    XCTAssertFalse(String(describing: record).contains(E2eeBase64Url.encode(record.sk)))
    XCTAssertFalse(String(reflecting: record).contains(E2eeBase64Url.encode(record.sk)))
    XCTAssertFalse(String(reflecting: record).contains(record.sk.hex))
    let raw = try String(contentsOf: directory.appendingPathComponent("e2ee-keys.json"))
    XCTAssertTrue(raw.contains(E2eeBase64Url.encode(record.sk)))
  }

  func testTheMarkerFileHoldsOnlyTheMarkersAndIsGoneWhenBothAreClear() throws {
    let store = ready(makeStore())
    let a = offer(store)
    store.confirmKey(a.keyId)
    let url = directory.appendingPathComponent("e2ee-markers.json")
    XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    store.confirmWithdraw()
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
  }
}
