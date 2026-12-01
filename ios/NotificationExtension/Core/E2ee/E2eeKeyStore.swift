//  E2eeKeyStore.swift — the key lifecycle of CONTRACT E14, E15, F5 and F9 for one installation.
//
//  Storage is **an App Group file** (`e2ee-keys.json`, written like `session.json`: atomic, file
//  protection `completeUntilFirstUserAuthentication`, the key file itself marked `isExcludedFromBackup`
//  after every write, S9; trade-offs against a Keychain item: docs/e2ee-native-contract.md), the
//  equal alternative of K6. Whether a Keychain item in the App Group access group is better is
//  spike N0 / R0(a), which needs a device and is open; if it wins, only `load` / `save` here change.
//  The markers (F9) live in their own file (`e2ee-markers.json`) so wiping the key record never loses
//  them. Both files are read-modify-written under the cross-process lock the report files use, because
//  the app and the extension are different processes.
//
//  The lifecycle logic mirrors the Android store (`E2eeKeyStore.kt`) rule for rule:
//   - One record per key `{kid, sk, state, created_at, registered_at, app_id, installation_id, user_hash}`.
//     At most one `current`, one `previous` and one `pending`: unregistered keys never stack.
//   - A new key is `pending` until a Subscribe carrying its kid succeeded (`confirmKey`); age and grace
//     count from that success (`registered_at`), never from generation. Rotation at 30 days, the old
//     key stays 14 days after its successor's `registered_at`. The last acknowledged key is never deleted.
//   - A record for another app id, installation id (K7) or user is discarded.
//   - Withdraw (F9) is driven by the two markers; keys are wiped only by `confirmWithdraw`; an unreadable
//     store while the capability holds is a regenerate, never a withdraw; logout (`clear`) never withdraws.

import CryptoKit
import Foundation

func e2eeWriteProtected(_ data: Data, to url: URL) throws {
  #if os(iOS) || os(tvOS) || os(watchOS)
  try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  #else
  try data.write(to: url, options: .atomic)
  #endif
}

enum E2eeKeyState: String, Codable {
  case pending
  case current
  case previous
}

/// One key record (CONTRACT E14, F5). The private key never leaves the native layer.
struct E2eeKeyRecord: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
  /// base64url(SHA-256(public_key)[0:8]), 11 chars.
  var kid: String
  /// The 32-byte X25519 private key.
  var sk: [UInt8]
  var state: E2eeKeyState
  var createdAtSeconds: Int64
  /// Set when a Subscribe carrying this kid succeeded; `nil` while pending.
  var registeredAtSeconds: Int64?
  var appId: String
  var installationId: String
  /// Lowercase hex `SHA-256(app_id || 0x00 || user_id)`.
  var userHash: String

  /// Never prints the key: a record that reaches a log shows only its public facts.
  var description: String { "E2eeKeyRecord(kid=\(kid), state=\(state.rawValue))" }
  var debugDescription: String { description }
}

/// What the opener may use: every key the device holds, or "cannot be read right now".
enum E2eeHeldKeys: Equatable {
  case keys([E2eeKeyRecord])
  /// Before first unlock: the fallback stays, nothing is learned about the server.
  case unavailable
}

/// The two withdraw markers of F9, kept outside the key record.
struct E2eeMarkers: Codable, Equatable {
  /// Set when a Subscribe carrying a key first succeeded.
  var registeredOnce = false
  /// Set when `registeredOnce` and the device lost the capability to decrypt in the background.
  var withdrawPending = false
}

/// What `getE2eeKey` hands the bridge. The private key is never part of it.
enum E2eeKeyOffer: Equatable {
  case key(publicKey: [UInt8], keyId: String, createdAtSeconds: Int64)
  /// Send `encryption_key` present with an empty `public_key`, then call `confirmWithdraw`.
  case withdraw
  /// This installation registers no key (K8, M9), or the store cannot be used right now.
  case noKey
}

/// Where the key file lives (H19). The file format, protection and backup exclusion are the same in both places.
enum E2eeKeyLocation: Equatable {
  /// The directory the other E2EE files are in: the App Group's, shared with the notification service extension (the
  /// app's own when there is no App Group).
  case appGroup
  /// The app's own Application Support, never shared: the mode without a notification service extension.
  case appPrivate
}

final class E2eeKeyStore {
  static let rotateAfterSeconds: Int64 = 30 * 24 * 3600
  static let previousGraceSeconds: Int64 = 14 * 24 * 3600

  /// What reading the persisted records found.
  private enum Read {
    case records([E2eeKeyRecord])
    /// Nothing was ever stored (or it was deleted).
    case empty
    /// The file is there but can never be read again (corrupt). Regenerate.
    case unreadable
    /// Not readable right now (before first unlock). Change nothing.
    case unavailable
  }

  private struct StoredRecord: Codable {
    var kid: String
    var sk: String
    var state: E2eeKeyState
    var createdAt: Int64
    var registeredAt: Int64?
    var appId: String
    var installationId: String
    var userHash: String
  }

  private struct StoredFile: Codable {
    var version: Int
    var records: [StoredRecord]
  }

  /// The key file in the shared directory, and in the app's own one when the host has an App Group (H19).
  private let keysURL: URL
  private let privateKeysURL: URL?
  private let location: () -> E2eeKeyLocation
  private let readsAlternate: Bool
  private struct DeliveryState: Codable {
    var generation = UUID().uuidString
    var retired: Set<String> = []
    var deletionPending = false
    // Missing in older files. Only an explicit app opt-in authorizes the NSE.
    var extensionEnabled: Bool?
  }

  private let deliveryStateURL: URL
  private let markersURL: URL
  private let lock: CrossProcessLock
  private let nowSeconds: () -> Int64
  private let installationId: () -> String?
  private let capable: () -> Bool
  private let isKidInUse: (String) -> Bool
  private let generatePrivateKey: () -> [UInt8]
  private let onWipe: () -> Void
  private let removeItem: (URL) throws -> Void
  private let stateLock = NSLock()
  private var boundAppId: String?
  private var boundUserHash: String?

  /// - Parameters:
  ///   - installationId: the installation id of this install; `nil` when it cannot be read (no key then).
  ///   - capable: K8: the device can decrypt in the background and the platform has stock HPKE. The
  ///     default is the OS check (iOS 17 / macOS 14); the host's `ios.e2eeExtension` flag joins it in R2.
  ///   - isKidInUse: whether a stored (pending-list) entry is still sealed to the kid; that `previous` key is kept past its
  ///     grace. Only the app can answer it (the extension has no pending list), so the extension's store keeps the default.
  ///   - generatePrivateKey: the key generator; tests inject a deterministic one.
  ///   - onWipe: clears what is sealed for the previous user (the `enc` set, the fetch ledger).
  ///   - privateDirectory: where the keys live in ``E2eeKeyLocation/appPrivate``. `nil`: `directory` (the markers, the
  ///     lock and every other E2EE file stay in `directory` either way).
  ///   - location: where the keys are written now. The app moves it with its E2EE mode (H19).
  ///   - readsAlternate: a read that finds no file in `location` looks in the other place too, a write removes the copy
  ///     of the other place and a wipe clears both. Only the app sets it: the extension never reads the app's private
  ///     storage.
  init(
    directory: URL,
    nowSeconds: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) },
    installationId: @escaping () -> String?,
    capable: @escaping () -> Bool = E2eeKeyStore.platformCanDecrypt,
    isKidInUse: @escaping (String) -> Bool = { _ in false },
    generatePrivateKey: (() -> [UInt8])? = nil,
    onWipe: @escaping () -> Void = {},
    privateDirectory: URL? = nil,
    location: @escaping () -> E2eeKeyLocation = { .appGroup },
    readsAlternate: Bool = false,
    removeItem: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
  ) {
    keysURL = directory.appendingPathComponent("e2ee-keys.json")
    privateKeysURL = privateDirectory?.appendingPathComponent("e2ee-keys.json")
    self.location = location
    self.readsAlternate = readsAlternate
    markersURL = directory.appendingPathComponent("e2ee-markers.json")
    deliveryStateURL = directory.appendingPathComponent("e2ee-delivery-state.json")
    lock = CrossProcessLock(directory: directory, name: "e2ee-delivery.lock")
    self.nowSeconds = nowSeconds
    self.installationId = installationId
    self.capable = capable
    self.isKidInUse = isKidInUse
    self.generatePrivateKey = generatePrivateKey ?? E2eeKeyStore.defaultKeyGenerator
    self.onWipe = onWipe
    self.removeItem = removeItem
  }

  /// iOS 17 / macOS 14 is the floor of CryptoKit HPKE; below it the device registers no key (M9).
  static func platformCanDecrypt() -> Bool {
    if #available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *) { return true }
    return false
  }

  private static func defaultKeyGenerator() -> [UInt8] {
    Array(Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
  }

  /// Lowercase hex `SHA-256(app_id || 0x00 || user_id)` (F5).
  static func userHash(appId: String, userId: String) -> String {
    var input = Data(appId.utf8)
    input.append(0)
    input.append(Data(userId.utf8))
    return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
  }

  // MARK: Bridge operations

  /// `bindE2eeIdentity`: remembers the identity and wipes every key (and the markers) when the stored
  /// `user_hash` is another user's (M7). Returns `true` when it wiped.
  @discardableResult
  func bindIdentity(appId: String, userId: String) -> Bool {
    let hash = Self.userHash(appId: appId, userId: userId)
    return bind(appId: appId, hash: hash).wiped
  }

  @discardableResult
  func bind(appId: String, userId: String) -> Bool {
    bind(appId: appId, hash: Self.userHash(appId: appId, userId: userId)).success
  }

  private func bind(appId: String, hash: String) -> (wiped: Bool, success: Bool) {
    var retired = false
    let success = lock.withLock(requireLock: true) {
      let oldHash = stateLock.e2eeLocked { boundUserHash }
      guard retryDeletionLocked() else { return false }
      let needsWipe: Bool
      switch read() {
      case .records(let records):
        needsWipe = oldHash.map { $0 != hash } == true || records.contains { $0.userHash != hash }
      case .unavailable:
        return false
      case .empty, .unreadable:
        needsWipe = oldHash.map { $0 != hash } == true
      }
      if needsWipe {
        let result = wipeLocked()
        retired = result.invalidated
        guard result.deleted else { return false }
      }
      stateLock.e2eeLocked {
        boundAppId = appId
        boundUserHash = hash
      }
      return true
    } ?? false
    if retired { onWipe() }
    return (retired, success)
  }

  /// Every key the opener may try: pending, current, previous (E17 step 5).
  func heldKeys() -> E2eeHeldKeys {
    let result: E2eeHeldKeys? = lock.withLock(requireLock: true) {
      guard let state = loadDeliveryState(), !state.deletionPending else { return .unavailable }
      switch read() {
      case .records(let records): return .keys(purged(records))
      case .empty, .unreadable: return .keys([])
      case .unavailable: return .unavailable
      }
    }
    return result ?? .unavailable
  }

  /// `getE2eeKey`: the pending key if there is one, else the current key unless it is 30 days past its
  /// `registered_at` (then a new pending key), else a first pending key.
  func getKey(appId: String) -> E2eeKeyOffer {
    let offer: E2eeKeyOffer? = lock.withLock(requireLock: true) {
      guard retryDeletionLocked() else { return .noKey }
      var markers = readMarkers()
      // A withdraw in progress is sent again by every Subscribe until one succeeds, even if the capability came back
      // meanwhile (native `prepareSubscribe`): after it the keys are wiped and a normal Subscribe registers a new one.
      if markers.withdrawPending { return .withdraw }
      if !capable() {
        guard markers.registeredOnce else { return .noKey }
        markers.withdrawPending = true
        writeMarkers(markers)
        return .withdraw
      }

      stateLock.lock()
      let boundApp = boundAppId
      let hash = boundUserHash
      stateLock.unlock()
      guard let installation = installationId(), let hash = hash, boundApp == appId else { return .noKey }

      let stored: [E2eeKeyRecord]
      switch read() {
      case .unavailable: return .noKey
      case .records(let records): stored = records
      // Nothing there, or unreadable while K8 holds: regenerate (F9), never withdraw.
      case .empty, .unreadable: stored = []
      }
      let now = nowSeconds()
      var records = purged(stored).filter {
        $0.appId == appId && $0.installationId == installation && $0.userHash == hash
      }
      let pending = records.first { $0.state == .pending }
      let current = records.first { $0.state == .current }
      let offered: E2eeKeyRecord
      if let pending = pending {
        offered = pending
      } else if let current = current, !isDueForRotation(current, now: now) {
        offered = current
      } else {
        let created = newPending(appId: appId, installationId: installation, userHash: hash, now: now)
        records.append(created)
        offered = created
      }
      if records != stored {
        guard write(records) else { return .noKey }
      }
      guard #available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *),
        let publicKey = try? E2eeHpke.publicKey(privateKey: offered.sk)
      else { return .noKey }
      return .key(publicKey: publicKey, keyId: offered.kid, createdAtSeconds: offered.createdAtSeconds)
    }
    return offer ?? .noKey
  }

  /// `confirmE2eeKey`: the Subscribe carrying `kid` succeeded. `pending` becomes `current` with
  /// `registered_at = now`, the old `current` becomes `previous`, an older `previous` is deleted.
  @discardableResult
  func confirmKey(_ kid: String) -> Bool {
    lock.withLock(requireLock: true) {
      guard let state = loadDeliveryState(), !state.deletionPending else { return false }
      guard case .records(let stored) = read() else { return false }
      let now = nowSeconds()
      let records = purged(stored)
      guard let target = records.first(where: { $0.kid == kid && $0.state == .pending }) else { return false }
      let promoted: [E2eeKeyRecord] = records.compactMap { record in
        var record = record
        if record.kid == target.kid {
          record.state = .current
          record.registeredAtSeconds = now
          return record
        }
        switch record.state {
        case .current:
          record.state = .previous
          return record
        case .previous:  // the older previous goes, unless a stored entry is still sealed to it (R3-7)
          return isKidInUse(record.kid) ? record : nil
        case .pending: return record
        }
      }
      guard write(promoted) else { return false }
      var markers = readMarkers()
      markers.registeredOnce = true
      writeMarkers(markers)
      return true
    } ?? false
  }

  /// `confirmE2eeWithdraw`: the withdraw Subscribe succeeded: wipe keys, seen set, ledger, markers.
  @discardableResult
  func confirmWithdraw() -> Bool { retireKeys() }

  /// `clearE2eeKeys` (logout): wipe everything. **Never** arms or sends a withdraw (F9).
  @discardableResult
  func clear() -> Bool {
    retireKeys(unbind: true)
  }

  private func retireKeys(unbind: Bool = false) -> Bool {
    let result = lock.withLock(requireLock: true) {
      if unbind {
        stateLock.e2eeLocked {
          boundAppId = nil
          boundUserHash = nil
        }
      }
      return wipeLocked()
    }
    if result?.invalidated == true { onWipe() }
    return result?.deleted == true
  }

  func markers() -> E2eeMarkers {
    lock.withLock { readMarkers() } ?? E2eeMarkers()
  }

  // MARK: Rules

  private func newPending(appId: String, installationId: String, userHash: String, now: Int64) -> E2eeKeyRecord {
    let sk = generatePrivateKey()
    var kid = ""
    if #available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *), let pk = try? E2eeHpke.publicKey(privateKey: sk) {
      kid = E2eeBase64Url.encode(E2eeHpke.kid(publicKey: pk))
    } else if let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(sk)) {
      kid = E2eeBase64Url.encode(Array(SHA256.hash(data: key.publicKey.rawRepresentation).prefix(E2eeEnvelope.kidLength)))
    }
    return E2eeKeyRecord(
      kid: kid, sk: sk, state: .pending, createdAtSeconds: now, registeredAtSeconds: nil,
      appId: appId, installationId: installationId, userHash: userHash)
  }

  private func isDueForRotation(_ current: E2eeKeyRecord, now: Int64) -> Bool {
    guard let registered = current.registeredAtSeconds else { return false }
    return now - registered >= Self.rotateAfterSeconds
  }

  /// Drops what the rules delete: a `previous` key 14 days after its successor's `registered_at`, unless a stored
  /// entry is still sealed to it (``isKidInUse``, native `E2eeKeyManager.cleanUp`). A `previous` with no `current` is
  /// the last acknowledged key and stays. (Unregistered keys never stack because `getKey` returns the existing pending
  /// key instead of making another.)
  private func purged(_ records: [E2eeKeyRecord]) -> [E2eeKeyRecord] {
    let now = nowSeconds()
    let successor = records.first { $0.state == .current }?.registeredAtSeconds
    return records.filter { record in
      guard record.state == .previous, let successor = successor else { return true }
      return now - successor < Self.previousGraceSeconds || isKidInUse(record.kid)
    }
  }

  // Shares the key store lock with the NSE's final content hand-off.
  private func wipeLocked() -> (invalidated: Bool, deleted: Bool) {
    guard var state = loadDeliveryState() else { return (false, false) }
    if !state.deletionPending {
      rotateDelivery(&state)
      state.deletionPending = true
      guard saveDeliveryState(state) else { return (false, false) }
      removeFetchReferences()
    }
    return (true, retryDeletionLocked())
  }

  private func retryDeletionLocked() -> Bool {
    guard var state = loadDeliveryState() else { return false }
    guard state.deletionPending else { return true }
    do {
      for url in Set([keysURL, privateKeysURL, markersURL].compactMap { $0 }) {
        do { try removeItem(url) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain
          && error.code == NSFileNoSuchFileError {}
      }
    } catch { return false }
    state.deletionPending = false
    return saveDeliveryState(state)
  }

  private func loadDeliveryState() -> DeliveryState? {
    do {
      return try JSONDecoder().decode(DeliveryState.self, from: Data(contentsOf: deliveryStateURL))
    } catch let error as NSError where error.domain == NSCocoaErrorDomain
      && error.code == NSFileReadNoSuchFileError {
      let state = DeliveryState()
      return saveDeliveryState(state) ? state : nil
    } catch { return nil }
  }

  private func saveDeliveryState(_ state: DeliveryState) -> Bool {
    guard let data = try? JSONEncoder().encode(state) else { return false }
    return ReportContainer(directory: deliveryStateURL.deletingLastPathComponent(), isShared: false)
      .write(data, to: deliveryStateURL)
  }

  func retryRetiredKeyDeletion() {
    _ = lock.withLock(requireLock: true) { retryDeletionLocked() }
  }

  var deliveryGeneration: String? {
    lock.withLock(requireLock: true) {
      guard let state = loadDeliveryState(), !state.deletionPending else { return nil as String? }
      return state.generation
    } ?? nil
  }

  var retiredDeliveryGenerations: Set<String> {
    lock.withLock(requireLock: true) { loadDeliveryState()?.retired ?? [] } ?? []
  }

  /// The app can revoke publication without deleting the keys needed for a mode switch or server withdrawal.
  func configureDelivery(extensionEnabled: Bool, retire: Bool = false) -> Bool {
    lock.withLock(requireLock: true) {
      guard var state = loadDeliveryState() else { return false }
      let revoke = retire || (state.extensionEnabled == true && !extensionEnabled)
      guard revoke || (state.extensionEnabled == true) != extensionEnabled else { return true }
      if revoke { rotateDelivery(&state) }
      state.extensionEnabled = extensionEnabled
      guard saveDeliveryState(state) else { return false }
      if revoke { removeFetchReferences() }
      return true
    } ?? false
  }

  private func removeFetchReferences() {
    NseFetchReferences(container: ReportContainer(
      directory: deliveryStateURL.deletingLastPathComponent(), isShared: true)).removeAll()
  }

  private func rotateDelivery(_ state: inout DeliveryState) {
    state.retired.insert(state.generation)
    state.generation = UUID().uuidString
    // References are validated against the generation even if removal fails or the app stops here.
  }

  var extensionGeneration: String? {
    lock.withLock(requireLock: true) {
      guard let state = loadDeliveryState(), !state.deletionPending, state.extensionEnabled == true else {
        return nil as String?
      }
      return state.generation
    } ?? nil
  }

  @discardableResult
  func commitDelivery(generation: String?, requiresExtension: Bool = false, _ commit: () -> Void) -> Bool {
    guard let generation else { return false }
    return lock.withLock(requireLock: true) {
      guard let state = loadDeliveryState(), !state.deletionPending, state.generation == generation,
        !requiresExtension || state.extensionEnabled == true else { return false }
      commit()
      return true
    } ?? false
  }

  // MARK: Key location (H19)

  private func url(for place: E2eeKeyLocation) -> URL {
    switch place {
    case .appGroup: return keysURL
    case .appPrivate: return privateKeysURL ?? keysURL
    }
  }

  /// The other place, `nil` when this store does not read it or both are the same file (no App Group: only the app's own
  /// storage).
  private func alternate(of place: E2eeKeyLocation) -> E2eeKeyLocation? {
    guard readsAlternate else { return nil }
    let other: E2eeKeyLocation = place == .appGroup ? .appPrivate : .appGroup
    return url(for: other).path == url(for: place).path ? nil : other
  }

  /// Moves the keys to ``location`` when they are in the other place, so a mode switch keeps the key the server holds:
  /// copied first and only then removed from the old place, so a crash in between leaves both copies (the preferred one
  /// wins, and the stale one goes at the next call). Where the preferred place holds keys already, the other place only
  /// loses its copy. Never throws the keys away on a read that is merely not possible now (before first unlock).
  func moveToPreferred() {
    let place = location()
    guard let other = alternate(of: place) else { return }
    _ = lock.withLock(requireLock: true) {
      guard let state = loadDeliveryState(), !state.deletionPending else { return }
      let target = url(for: place)
      let source = url(for: other)
      switch read(at: target) {
      case .empty:
        switch read(at: source) {
        case .records(let records):
          if write(records, to: target) { try? FileManager.default.removeItem(at: source) }
        case .unreadable:
          try? FileManager.default.removeItem(at: source)
        case .empty, .unavailable:
          break
        }
      case .records:
        if case .unavailable = read(at: source) { return }
        try? FileManager.default.removeItem(at: source)
      case .unreadable, .unavailable:
        break
      }
    }
  }

  // MARK: Files (call under `lock`)

  /// The keys in ``location``; when that place has no file and this store reads the other one too, the other place's.
  private func read() -> Read {
    let place = location()
    let first = read(at: url(for: place))
    guard case .empty = first, let other = alternate(of: place) else { return first }
    return read(at: url(for: other))
  }

  private func read(at keysURL: URL) -> Read {
    let data: Data
    do {
      data = try Data(contentsOf: keysURL)
    } catch let error as NSError {
      if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError { return .empty }
      if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOENT) { return .empty }
      // Only a permission / protected-data error (file protection before first unlock) is "not readable
      // now": change nothing (N2). Any other failure will not heal by waiting: unreadable, regenerate.
      return Self.isPermissionError(error) ? .unavailable : .unreadable
    }
    guard let file = try? JSONDecoder().decode(StoredFile.self, from: data), file.version == 1 else {
      return .unreadable
    }
    var records = [E2eeKeyRecord]()
    for stored in file.records {
      guard let sk = E2eeBase64Url.decode(stored.sk), sk.count == 32 else { return .unreadable }
      records.append(
        E2eeKeyRecord(
          kid: stored.kid, sk: sk, state: stored.state, createdAtSeconds: stored.createdAt,
          registeredAtSeconds: stored.registeredAt, appId: stored.appId,
          installationId: stored.installationId, userHash: stored.userHash))
    }
    return .records(records)
  }

  /// `NSFileReadNoPermissionError` / `EACCES` / `EPERM`, also as the underlying error of a Cocoa one: what a
  /// file under `completeUntilFirstUserAuthentication` reports before the first unlock.
  static func isPermissionError(_ error: NSError) -> Bool {
    if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError { return true }
    if error.domain == NSPOSIXErrorDomain, error.code == Int(EACCES) || error.code == Int(EPERM) { return true }
    if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isPermissionError(underlying) }
    return false
  }

  /// Writes to ``location``; a copy left in the other place is the old home of a mode that was left, and goes.
  private func write(_ records: [E2eeKeyRecord]) -> Bool {
    let place = location()
    guard write(records, to: url(for: place)) else { return false }
    if let other = alternate(of: place) { try? FileManager.default.removeItem(at: url(for: other)) }
    return true
  }

  private func write(_ records: [E2eeKeyRecord], to keysURL: URL) -> Bool {
    let file = StoredFile(
      version: 1,
      records: records.map {
        StoredRecord(
          kid: $0.kid, sk: E2eeBase64Url.encode($0.sk), state: $0.state, createdAt: $0.createdAtSeconds,
          registeredAt: $0.registeredAtSeconds, appId: $0.appId, installationId: $0.installationId,
          userHash: $0.userHash)
      })
    guard let data = try? JSONEncoder().encode(file) else { return false }
    do {
      try e2eeWriteProtected(data, to: keysURL)
    } catch {
      return false
    }
    // S9: the private keys must not travel in an iCloud / iTunes backup. An atomic write replaces the file,
    // which drops the flag, so it is set again after every write. A failure to set it is not fatal: the
    // keys are written, and a backup restore only costs a regenerate (the file does not match a new device).
    var url = keysURL
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? url.setResourceValues(values)
    return true
  }

  private func readMarkers() -> E2eeMarkers {
    guard let data = try? Data(contentsOf: markersURL),
      let markers = try? JSONDecoder().decode(E2eeMarkers.self, from: data)
    else { return E2eeMarkers() }
    return markers
  }

  private func writeMarkers(_ markers: E2eeMarkers) {
    if markers == E2eeMarkers() {
      try? FileManager.default.removeItem(at: markersURL)
      return
    }
    guard let data = try? JSONEncoder().encode(markers) else { return }
    try? e2eeWriteProtected(data, to: markersURL)
  }
}
