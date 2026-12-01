//  E2eeApp.swift — the app side of E2EE: everything the relay client and the push hooks share, over one
//  directory (the App Group's, or the app's own).
//
//  The decisions are ported from the native SDK's `E2eeRuntime` (`SinchChatSDK/E2ee/E2eeRuntime.swift`): the
//  extension failures drained after their DELIVERED (P9), the fetch retry set sealed with a Keychain key (P10),
//  the fetch of a hint, the retry drain and the late-content hand-off (P11), the identity-checked writes. What
//  stays RN's, because the bridge and the packaging are RN's:
//   - the bridge operations of part 4 §2.2 (`bind`, `key`, `confirmKey`, ...) over RN's key store (H9);
//   - the re-subscribe flag JS consumes (E17, K10): armed by `unknown_kid` / `no_key`, and consumed only once the
//     Subscribe that follows succeeded (`confirmKey`), where native fires a callback;
//   - `claimEvent`, the once-per-message JS event (K1);
//   - plain types at the seam: `SocketMessageEvent` lives in a module this one cannot see under SwiftPM, so the
//     relay calls take the message id and the metadata map and answer with a map and the content fields.
//
//  Foundation only (it is compiled into the extension pod too and does nothing there). The app builds exactly
//  one, `SinchPushE2ee.app`; tests build their own over a temporary directory.

import Foundation

// MARK: - Results

/// The content fields a relay frame has of its own (`title`, `body`, `imageUrl`), and its metadata. A `nil` field
/// keeps the frame's own (the fallback text stays, K34).
struct E2eeCopy: Equatable {
  var metadata: [String: String]
  var title: String?
  var body: String?
  var imageUrl: String?
}

/// What the relay client does with a pooled message that may be sealed (CONTRACT 3.3).
enum E2eeRelayOpen {
  /// Not sealed: the event goes on as it is.
  case plain
  /// An inline envelope opened: `copy` has the decrypted content and no `enc`/`fetch`/`kid`. `duplicate`: the `enc`
  /// was in the shared set, so only the local post is skipped (F8).
  case opened(copy: E2eeCopy, duplicate: Bool)
  /// The open failed: `copy` is the stripped fallback (the title and body the relay frame already carries).
  case failed(copy: E2eeCopy, code: E2eeCode)
  /// A hint: `copy` is the stripped fallback, posted at once; the fetch of `token` follows (R3-2).
  case hint(copy: E2eeCopy, token: String)
}

/// The result of the fetch of a relay hint, back on its way to the client.
enum E2eeRelayFetchResult {
  case opened(copy: E2eeCopy, duplicate: Bool)
  case failed(code: E2eeCode)
  /// The identity changed while the fetch ran (R2): nothing was written and the result is to be dropped.
  case cancelled
}

/// What an app-side hook does with an APNs `userInfo` (CONTRACT 3.3).
enum E2eeAppOpen {
  /// Not sealed (or sealed by an old server): nothing to do.
  case plain
  /// Opened inline: `userInfo` is the original merged with the normalised map (no `enc`/`fetch`/`kid`).
  case opened(userInfo: [AnyHashable: Any], duplicate: Bool, opened: E2eeOpened)
  /// Not opened: continue with the stripped visible map. The failure was noted already.
  case failed(userInfo: [AnyHashable: Any], code: E2eeCode)
  /// A hint: continue with the stripped visible map, and fetch `token`.
  case hint(userInfo: [AnyHashable: Any], token: String)
}

/// The result of an app-side fetch.
enum E2eeHintResult {
  /// `copy` is the normalised key map (without the content keys the host reads from `aps`) and the content fields.
  case opened(copy: E2eeCopy, duplicate: Bool, opened: E2eeOpened)
  case failed(E2eeCode)
  /// The identity changed while the fetch ran (R3-1): the result is dropped, whatever the socket did meanwhile.
  case cancelled
}

/// How this installation opens sealed pushes (H19), decided from the host's options and the platform.
enum E2eeMode: String, Equatable {
  /// No key is registered: sinch-push sends plaintext (preferred) or the fallback-only push (required).
  case off
  /// The notification service extension opens the envelope before the banner shows (`ios.e2eeExtension`, with an App
  /// Group, iOS 17). The key lives in the App Group.
  case notificationExtension
  /// No extension (`ios.e2eeWithoutExtension`, iOS 17): the lock screen shows the fallback text until the app next opens,
  /// and the app opens the envelope on a tap, in the background wakes it gets and every time it comes to the foreground,
  /// when it also replaces the fallback notifications still in the notification centre with the real text. The key
  /// lives in the app's own container.
  case appOnly
}

/// A hint fetched by the retry drain, on its way to the host (`onLateContent`).
struct E2eeLateContent {
  var messageId: String
  /// `apns` or `relay`: where the hint arrived.
  var source: String
  var copy: E2eeCopy
  var duplicate: Bool
  /// The host's `identity` the retry entry kept (I4); `nil` for a stored hint or an entry from before it existed.
  var identity: String? = nil
  /// The user tapped this hint (H19): its content must reach the host even when no listener is attached yet.
  var tapped: Bool = false
  var generation: String? = nil
}

// MARK: - Printing (S4)

/// The results above carry plaintext (the decrypted title, body and metadata) and the fetch token: they print as
/// their case and nothing else, so a value that reaches `print`, string interpolation, `String(describing:)` or
/// `String(reflecting:)` cannot leak what it carries.
extension E2eeCopy: CustomStringConvertible, CustomDebugStringConvertible {
  var description: String { "E2eeCopy(<redacted>)" }
  var debugDescription: String { description }
}

extension E2eeLateContent: CustomStringConvertible, CustomDebugStringConvertible {
  var description: String { "E2eeLateContent(source=\(source))" }
  var debugDescription: String { description }
}

extension E2eeRelayOpen: CustomStringConvertible, CustomDebugStringConvertible {
  var description: String {
    switch self {
    case .plain: return "E2eeRelayOpen.plain"
    case .opened(_, let duplicate): return "E2eeRelayOpen.opened(duplicate=\(duplicate))"
    case .failed(_, let code): return "E2eeRelayOpen.failed(code=\(code.rawValue))"
    case .hint: return "E2eeRelayOpen.hint"
    }
  }
  var debugDescription: String { description }
}

extension E2eeRelayFetchResult: CustomStringConvertible, CustomDebugStringConvertible {
  var description: String {
    switch self {
    case .opened(_, let duplicate): return "E2eeRelayFetchResult.opened(duplicate=\(duplicate))"
    case .failed(let code): return "E2eeRelayFetchResult.failed(code=\(code.rawValue))"
    case .cancelled: return "E2eeRelayFetchResult.cancelled"
    }
  }
  var debugDescription: String { description }
}

extension E2eeAppOpen: CustomStringConvertible, CustomDebugStringConvertible {
  var description: String {
    switch self {
    case .plain: return "E2eeAppOpen.plain"
    case .opened(_, let duplicate, _): return "E2eeAppOpen.opened(duplicate=\(duplicate))"
    case .failed(_, let code): return "E2eeAppOpen.failed(code=\(code.rawValue))"
    case .hint: return "E2eeAppOpen.hint"
    }
  }
  var debugDescription: String { description }
}

extension E2eeHintResult: CustomStringConvertible, CustomDebugStringConvertible {
  var description: String {
    switch self {
    case .opened(_, let duplicate, _): return "E2eeHintResult.opened(duplicate=\(duplicate))"
    case .failed(let code): return "E2eeHintResult.failed(code=\(code.rawValue))"
    case .cancelled: return "E2eeHintResult.cancelled"
    }
  }
  var debugDescription: String { description }
}

// MARK: - App

final class E2eeApp {
  /// K8: the host's extension is configured (`ios.e2eeExtension`). Persisted, so a background relaunch knows it.
  static let extensionConfiguredKey = "com.sinch.push.e2ee.extensionConfigured"
  /// H19: the host opted in to E2EE without an extension (`ios.e2eeWithoutExtension`). Persisted likewise.
  private static let sharedAuthorizationKey = "com.sinch.push.e2ee.sharedAuthorization"
  static let withoutExtensionKey = "com.sinch.push.e2ee.withoutExtension"
  static let resubscribeKey = "com.sinch.push.e2ee.resubscribe"
  static let resubscribeMinIntervalSeconds: Int64 = 3600
  /// How long an extension failure waits for the DELIVERED of its message (R4); past it, it is reported anyway.
  static let failureHoldSeconds: TimeInterval = 10 * 60
  static let emittedCapacity = 256

  /// Everything one directory holds.
  final class Stores {
    let container: ReportContainer
    let keyStore: E2eeKeyStore
    let encSet: EncSet
    let fetched: FetchedEnvelopeStore
    let nseFailures: PendingE2eeFailureStore
    let sharedSeen: SharedSeenStore
    let retry: E2eeFetchRetry

    init(
      container: ReportContainer, keyStore: E2eeKeyStore, retry: E2eeFetchRetry,
      pendingHintKeys: E2eeSecretKeyProviding, now: @escaping () -> Date
    ) {
      self.container = container
      self.keyStore = keyStore
      self.retry = retry
      encSet = EncSet(container: container)
      fetched = FetchedEnvelopeStore(container: container, keys: pendingHintKeys)
      nseFailures = PendingE2eeFailureStore(container: container, now: now)
      sharedSeen = SharedSeenStore(container: container)
    }
  }

  private let defaults: UserDefaults
  /// The App Group directory (`shared == true`) or the app's own.
  private let directory: () -> (url: URL, shared: Bool)?
  /// The app's own directory, where the key lives in ``E2eeMode/appOnly`` (never shared). `nil`: the key stays in
  /// `directory`.
  private let privateDirectory: () -> URL?
  private let installationId: () -> String?
  private let makeFetcher: (URL) -> SealedMessageFetcher
  private let executor: E2eeFetchExecuting
  private let retryKeys: E2eeSecretKeyProviding
  private let pendingHintKeys: E2eeSecretKeyProviding
  private let now: () -> Date
  private let generatePrivateKey: (() -> [UInt8])?
  private let platformCapable: () -> Bool
  private let log: (String) -> Void
  /// Whether the DELIVERED of an extension-sourced failure is sent-marked or queued in the outbox (R4). Until it is,
  /// the failure waits (at most ``failureHoldSeconds``).
  var deliveredAccounted: (_ messageId: String, _ subscriberId: String) -> Bool = { _, _ in true }
  /// Queues event 700 for a message (after its DELIVERED).
  var failureSink: (_ messageId: String, _ subscriberId: String) -> Void = { _, _ in }
  /// Runs after every wipe of the keys, with the identity epoch already moved: the pending sealed copies go too.
  var onWipe: () -> Void = {}
  var onDeliveryRetired: (Set<String>) -> Void = { _ in }
  /// The persisted pending list (the stored sealed form of each relay message), read from the store, never from the
  /// client's memory. The key store keeps a `previous` key a stored entry is still sealed to, past its grace (R3-7).
  var storedEntries: () -> [(id: String, metadata: [String: String])] = { [] }

  private let lock = NSLock()
  private var cached: (url: URL, privateURL: URL?, stores: Stores)?
  private var epoch = 0
  /// K1: the message ids a JS event was already claimed for (this process, newest last).
  private var emitted: [String] = []
  /// I3: message id of a hint fetch in flight to whether its result replaces the delivered notification.
  private struct HintKey: Hashable {
    let messageId: String
    let generation: String?
  }
  private var replaceOnCompletion: [HintKey: Bool] = [:]
  let reportedFailures: E2eeReportedFailures

  /// The handlers and the fetches in flight, behind one lock: the retry drain may run before the host wires a handler.
  private let handlerLock = NSLock()
  private var lateContentHandler: ((E2eeLateContent) -> Void)?
  private var deliveredSweepHandler: (() -> Void)?
  /// Fetch token to the continuations waiting for the one fetch in flight (R8).
  private var inFlight: [FetchKey: [(SealedFetchOutcome) -> Void]] = [:]
  /// A retry drain is running: a second one (initialize, foreground) would fetch the same entry twice (R3).
  private var draining = false
  private let configurationLock = NSRecursiveLock()

  init(
    defaults: UserDefaults = .standard,
    directory: @escaping () -> (url: URL, shared: Bool)?,
    privateDirectory: @escaping () -> URL? = { nil },
    installationId: @escaping () -> String?,
    makeFetcher: @escaping (URL) -> SealedMessageFetcher = { GRPCWebSealedMessageFetcher(baseURL: $0) },
    executor: E2eeFetchExecuting = E2eeFetchExecutor(),
    retryKeys: E2eeSecretKeyProviding = KeychainE2eeSecretKeyProvider(),
    pendingHintKeys: E2eeSecretKeyProviding = KeychainE2eeSecretKeyProvider(account: "pending-hints"),
    now: @escaping () -> Date = { Date() },
    generatePrivateKey: (() -> [UInt8])? = nil,
    platformCapable: @escaping () -> Bool = E2eeKeyStore.platformCanDecrypt,
    log: @escaping (String) -> Void = { _ in }
  ) {
    self.defaults = defaults
    self.directory = directory
    self.privateDirectory = privateDirectory
    self.installationId = installationId
    self.makeFetcher = makeFetcher
    self.executor = executor
    self.retryKeys = retryKeys
    self.pendingHintKeys = pendingHintKeys
    self.now = now
    self.generatePrivateKey = generatePrivateKey
    self.platformCapable = platformCapable
    self.log = log
    reportedFailures = E2eeReportedFailures(defaults: defaults)
  }

  private var nowSeconds: Int64 { Int64(now().timeIntervalSince1970) }

  // MARK: Capability (K8, M9)

  var extensionConfigured: Bool {
    get { defaults.bool(forKey: Self.extensionConfiguredKey) }
    set { _ = configureExtension(newValue) }
  }

  /// H19: the host opted in to E2EE without a notification service extension (`ios.e2eeWithoutExtension`).
  var withoutExtensionConfigured: Bool {
    get { defaults.bool(forKey: Self.withoutExtensionKey) }
    set { _ = configureWithoutExtension(newValue) }
  }

  @discardableResult
  func configureExtension(_ enabled: Bool) -> Bool {
    withConfiguration {
      let authorized = enabled && platformCapable()
      if let stores = stores(), stores.container.isShared {
        // Remember the obligation before granting it so a failed/unavailable revocation is never acknowledged.
        if authorized { defaults.set(true, forKey: Self.sharedAuthorizationKey) }
        guard stores.keyStore.configureDelivery(extensionEnabled: authorized, retire: !enabled && extensionConfigured)
        else { return false }
        if !enabled && extensionConfigured { deliveryRetired(in: stores) }
        if !authorized { defaults.removeObject(forKey: Self.sharedAuthorizationKey) }
      } else if !authorized && defaults.bool(forKey: Self.sharedAuthorizationKey) {
        return false
      }
      defaults.set(enabled, forKey: Self.extensionConfiguredKey)
      return true
    }
  }

  @discardableResult
  func configureWithoutExtension(_ enabled: Bool) -> Bool {
    withConfiguration {
      if !enabled, mode() == .appOnly {
        guard let stores = stores(), stores.keyStore.configureDelivery(extensionEnabled: false, retire: true)
        else { return false }
        deliveryRetired(in: stores)
      }
      defaults.set(enabled, forKey: Self.withoutExtensionKey)
      return true
    }
  }

  func configureReportGroup(_ group: String?, center: ReportCenter) -> Bool {
    withConfiguration {
      center.configure(appGroup: group) {
        if let stores = stores(), stores.container.isShared || mode() == .appOnly {
          guard stores.keyStore.configureDelivery(extensionEnabled: false, retire: true) else { return false }
          deliveryRetired(in: stores)
        } else if defaults.bool(forKey: Self.sharedAuthorizationKey) {
          return false
        }
        defaults.removeObject(forKey: Self.sharedAuthorizationKey)
        defaults.set(false, forKey: Self.extensionConfiguredKey)
        return true
      }
    }
  }

  func withConfiguration<T>(_ work: () -> T) -> T {
    configurationLock.lock()
    defer { configurationLock.unlock() }
    return work()
  }

  private func deliveryRetired(in stores: Stores) {
    lock.e2eeLocked {
      epoch += 1
      emitted.removeAll()
      replaceOnCompletion.removeAll()
    }
    stores.encSet.removeAll()
    stores.fetched.removeAll()
    stores.nseFailures.removeAll()
    stores.retry.removeAll()
    stores.sharedSeen.removeExtensionMarks()
    reportedFailures.removeAll()
    defaults.removeObject(forKey: Self.resubscribeKey)
    onDeliveryRetired(stores.keyStore.retiredDeliveryGenerations)
  }

  /// How sealed pushes are opened now (H19), from the two persisted flags and the platform.
  /// - `extensionConfigured` with a shared directory (the App Group), on iOS 17: the extension opens them
  ///   (``E2eeMode/notificationExtension``). It wins over `withoutExtensionConfigured` when both are set.
  /// - `extensionConfigured` without an App Group cannot share a key with the extension, so it is ignored: the other flag
  ///   then decides.
  /// - `withoutExtensionConfigured` alone, on iOS 17: the app opens them (``E2eeMode/appOnly``).
  /// - Below iOS 17 (no stock HPKE), or neither flag: no key is registered.
  func mode() -> E2eeMode {
    guard platformCapable() else { return .off }
    if extensionConfigured, directory()?.shared == true { return .notificationExtension }
    return withoutExtensionConfigured ? .appOnly : .off
  }

  /// The device can decrypt (K8, M9, H19): the extension is configured and shares the App Group with the app, or the host
  /// opted in to the mode without an extension, and the OS has stock HPKE (iOS 17+). Otherwise this install registers no key.
  func capable() -> Bool {
    mode() != .off
  }

  /// The stores over the current directory; rebuilt when the App Group changes. `nil` without a directory.
  ///
  /// The key file lives in the app's own directory in ``E2eeMode/appOnly`` and in the shared one otherwise; a switch keeps
  /// the key (``moveKeysToPreferred()``). Every other file stays in the shared directory in both.
  func stores() -> Stores? {
    guard let dir = directory() else { return nil }
    let privateURL = privateDirectory()
    lock.lock()
    defer { lock.unlock() }
    if let cached, cached.url == dir.url, cached.privateURL == privateURL { return cached.stores }
    let container = ReportContainer(directory: dir.url, isShared: dir.shared)
    let keyStore = E2eeKeyStore(
      directory: dir.url, nowSeconds: { [weak self] in self?.nowSeconds ?? 0 }, installationId: installationId,
      capable: { [weak self] in self?.capable() ?? false },
      isKidInUse: { [weak self] in self?.isKidInUse($0) ?? false }, generatePrivateKey: generatePrivateKey,
      onWipe: { [weak self] in self?.wiped() }, privateDirectory: privateURL,
      location: { [weak self] in self?.mode() == .appOnly ? .appPrivate : .appGroup }, readsAlternate: true)
    let stores = Stores(
      container: container, keyStore: keyStore, retry: E2eeFetchRetry(container: container, keys: retryKeys, now: now),
      pendingHintKeys: pendingHintKeys, now: now)
    stores.fetched.migrateLegacyTokens()
    cached = (dir.url, privateURL, stores)
    return stores
  }

  /// Whether a stored entry is still sealed to `kid`: from its inline envelope, or from the kid index of a fetched one.
  /// No envelope file is read (R7). Called under the key store's lock; it never builds the stores itself.
  private func isKidInUse(_ kid: String) -> Bool {
    let entries = storedEntries()
    guard !entries.isEmpty else { return false }
    lock.lock()
    let fetched = cached?.stores.fetched
    lock.unlock()
    var fetchedKids: [String: String]?
    for entry in entries {
      if let text = entry.metadata[E2eeDecryptor.encKey] {
        if let envelope = try? E2eeEnvelope.parse(text), envelope.kidText == kid { return true }
      } else {
        if fetchedKids == nil { fetchedKids = fetched?.kids() ?? [:] }
        if fetchedKids?[entry.id] == kid { return true }
      }
    }
    return false
  }

  /// A mode switch keeps the key: the file moves between the App Group and the app's own directory, so the key the
  /// server holds stays the one the device opens with. Dropping both flags is the withdraw a dropped extension flag has
  /// always been. Reads and writes the key files: call off the main thread.
  func moveKeysToPreferred() {
    guard mode() != .off else { return }
    stores()?.keyStore.moveToPreferred()
  }

  /// A key retirement clears app-side state before another operation can capture a delivery generation.
  private func wiped() {
    if let stores = stores() { deliveryRetired(in: stores) }
    onWipe()
  }

  var identityEpoch: Int { lock.e2eeLocked { epoch } }

  // MARK: Bridge (part 4 §2.2) — none returns a private key

  @discardableResult
  func bind(appId: String, userId: String) -> Bool {
    withConfiguration { stores()?.keyStore.bind(appId: appId, userId: userId) ?? false }
  }

  /// `.noKey` from an install that cannot hold a key at all (`!capable()`) ends a pending re-send: there is nothing it
  /// could ever send. A transient `.noKey` (store unavailable before first unlock, identity not bound yet, no
  /// installation id yet) keeps the flag, so the next foreground re-subscribes instead of waiting out the hour.
  func key(appId: String) -> E2eeKeyOffer {
    let offer = withConfiguration { stores()?.keyStore.getKey(appId: appId) ?? .noKey }
    if case .noKey = offer, !capable() { clearResubscribe() }
    return offer
  }

  /// The Subscribe carrying `keyId` succeeded. It also ends a pending re-send (K10): the flag is consumed only
  /// once the Subscribe it asked for went through.
  func confirmKey(_ keyId: String) {
    _ = withConfiguration { stores()?.keyStore.confirmKey(keyId) }
    clearResubscribe()
  }

  @discardableResult
  func confirmWithdraw() -> Bool { withConfiguration { stores()?.keyStore.confirmWithdraw() ?? false } }

  @discardableResult
  func clear() -> Bool { withConfiguration { stores()?.keyStore.clear() ?? false } }

  var deliveryGeneration: String? {
    withConfiguration { capable() ? stores()?.keyStore.deliveryGeneration : nil }
  }
  var retiredDeliveryGenerations: Set<String> { stores()?.keyStore.retiredDeliveryGenerations ?? [] }

  func retryRetiredKeyDeletion() { withConfiguration { stores()?.keyStore.retryRetiredKeyDeletion() } }

  func isCurrentDelivery(_ info: [AnyHashable: Any]) -> Bool {
    guard let generation = info[E2eeKeys.deliveryGeneration] as? String else { return false }
    return deliveryGeneration == generation
  }

  @discardableResult
  func commitDelivery(generation: String?, _ commit: () -> Void) -> Bool {
    guard let generation else { return false }
    return withConfiguration {
      guard capable(), let stores = stores() else { return false }
      return stores.keyStore.commitDelivery(generation: generation, commit)
    }
  }

  private func deliveryStores(generation: String?) -> Stores? {
    guard let generation else { return nil }
    return withConfiguration {
      guard capable(), let stores = stores(), stores.keyStore.deliveryGeneration == generation else { return nil }
      return stores
    }
  }

  // MARK: Re-subscribe flag (E17)

  /// `unknown_kid` / `no_key` arm it, at most once an hour; never for an unreadable store, and never while this
  /// install registers no key (``capable()``: no configured extension, below iOS 17, no shared directory), where a
  /// Subscribe cannot carry one.
  func noteFailure(code: E2eeCode, transient: Bool) {
    guard !transient, code == .unknownKid || code == .noKey, capable() else { return }
    let seconds = nowSeconds
    let last = (defaults.dictionary(forKey: Self.resubscribeKey)?["last"] as? NSNumber)?.int64Value ?? 0
    if last != 0, seconds - last >= 0, seconds - last < Self.resubscribeMinIntervalSeconds { return }
    defaults.set(["pending": true, "last": NSNumber(value: seconds)], forKey: Self.resubscribeKey)
  }

  /// `consumeE2eeResubscribe`: `true` while a re-send is wanted. The flag stays armed until the Subscribe that
  /// answers it succeeded (`confirmKey`, K10 nit): a Subscribe that failed is asked for again on the next foreground.
  /// The hour keeps running from the arming.
  func consumeResubscribe() -> Bool {
    (defaults.dictionary(forKey: Self.resubscribeKey)?["pending"] as? Bool) == true
  }

  private func clearResubscribe() {
    guard var state = defaults.dictionary(forKey: Self.resubscribeKey), (state["pending"] as? Bool) == true else {
      return
    }
    state["pending"] = false
    defaults.set(state, forKey: Self.resubscribeKey)
  }

  // MARK: Opening

  private func decryptor(
    _ stores: Stores, fetcher: SealedMessageFetcher? = nil
  ) -> E2eeDecryptor {
    E2eeDecryptor(
      keys: stores.keyStore, installationId: installationId, fetcher: fetcher,
      encSet: nil, nowSeconds: { [weak self] in self?.nowSeconds ?? 0 }, log: log)
  }

  static func isSealedApns(_ payload: [String: String]) -> Bool {
    E2eeDecryptor.isSealed(payload) || (payload[E2eeKeys.owner] == "sinch" && payload[E2eeKeys.fetchReference] != nil)
  }

  /// The caller can carry the same generation through the open and into the final handoff.
  func prepare(_ userInfo: [AnyHashable: Any]) -> E2eeAppOpen {
    prepare(userInfo, generation: deliveryGeneration)
  }

  func prepare(_ userInfo: [AnyHashable: Any], generation: String?) -> E2eeAppOpen {
    let payload = Self.stringPayload(userInfo)
    guard Self.isSealedApns(payload) else { return .plain }
    let stripped = Self.stripped(userInfo)
    guard let stores = deliveryStores(generation: generation) else { return .failed(userInfo: stripped, code: .noKey) }
    if payload[E2eeKeys.enc] == nil {
      if let token = fetchToken(payload: payload, stores: stores, generation: generation) {
        return .hint(userInfo: stripped, token: token)
      }
      return .failed(userInfo: stripped, code: .fetchFailed)
    }
    let result = decryptor(stores).open(source: .apns, payload: payload)
    var resolved = E2eeAppOpen.failed(userInfo: stripped, code: .noKey)
    commitDelivery(generation: generation) {
      switch result {
      case .success(var opened):
        opened.duplicate = !stores.encSet.insert(opened.enc)
        let map = E2eeDecryptor.normalise(payload: payload, opened: opened, dropOtpCode: true)
        resolved = .opened(userInfo: Self.merged(userInfo, with: map, opened: opened),
                           duplicate: opened.duplicate, opened: opened)
      case .failure(let error):
        noteFailure(code: error.code, transient: error.transient)
        markTerminalIfDefinitive(error, payload: payload)
        resolved = .failed(userInfo: stripped, code: error.code)
      }
    }
    return resolved
  }

  private func fetchToken(payload: [String: String], stores: Stores, generation: String?) -> String? {
    if let reference = payload[E2eeKeys.fetchReference], let generation {
      guard !reference.isEmpty else { return nil }
      return NseFetchReferences(container: stores.container).token(for: payload, generation: generation, now: nowSeconds)
    }
    return payload[E2eeKeys.fetch]
  }

  func fetchHint(payload: [String: String], tapped: Bool = false, completion: @escaping (E2eeHintResult) -> Void) {
    fetchHint(payload: payload, tapped: tapped, generation: deliveryGeneration, completion: completion)
  }

  /// Persist fetch effects under the original delivery lease. The caller must fence its own handoff
  /// with the same generation, since it can be scheduled after this completion.
  func fetchHint(
    payload: [String: String], tapped: Bool = false, generation: String?, completion: @escaping (E2eeHintResult) -> Void
  ) {
    guard let stores = deliveryStores(generation: generation),
      let token = fetchToken(payload: payload, stores: stores, generation: generation) else {
      executor.submit { completion(generation == nil ? .failed(.noKey) : .cancelled) }
      return
    }
    var built = payload
    built[E2eeKeys.fetch] = token
    let payload = built
    fetchAndOpen(payload: payload, source: .apns, stores: stores, generation: generation) { [self] outcome in
      var result: E2eeHintResult = .cancelled
      commitDelivery(generation: generation) {
        switch outcome.result {
        case .success(var opened):
          opened.duplicate = !stores.encSet.insert(opened.enc)
          result = .opened(copy: Self.copy(metadata: payload, opened: opened), duplicate: opened.duplicate, opened: opened)
        case .failure(let error):
          addToRetry(code: error.code, payload: payload, source: "apns", ended: outcome.ended, tapped: tapped)
          markTerminalIfDefinitive(error, payload: payload, ended: outcome.ended)
          noteFailure(code: error.code, transient: error.transient)
          reportFailure(payload: payload)
          result = .failed(error.code)
        }
      }
      completion(result)
    }
  }

  // MARK: Relay

  func openRelay(messageId: String, metadata: [String: String]) -> E2eeRelayOpen {
    openRelay(messageId: messageId, metadata: metadata, generation: deliveryGeneration)
  }

  func openRelay(messageId: String, metadata: [String: String], generation: String?) -> E2eeRelayOpen {
    guard E2eeDecryptor.isSealed(metadata) else { return .plain }
    let fallback = Self.copy(metadata: metadata, opened: nil)
    guard let stores = deliveryStores(generation: generation) else { return .failed(copy: fallback, code: .noKey) }
    if metadata[E2eeKeys.enc] == nil, let token = metadata[E2eeKeys.fetch] {
      return .hint(copy: fallback, token: token)
    }
    let result = decryptor(stores).open(source: .relay, payload: metadata)
    var resolved = E2eeRelayOpen.failed(copy: fallback, code: .noKey)
    commitDelivery(generation: generation) {
      switch result {
      case .success(let opened):
        resolved = .opened(copy: Self.copy(metadata: metadata, opened: opened),
                           duplicate: !stores.encSet.insert(opened.enc))
      case .failure(let error):
        noteFailure(code: error.code, transient: error.transient)
        markTerminalIfDefinitive(error, payload: metadata, messageId: messageId)
        resolved = .failed(copy: fallback, code: error.code)
      }
    }
    return resolved
  }

  func fetchRelayHint(
    messageId: String, metadata: [String: String], completion: @escaping (E2eeRelayFetchResult) -> Void
  ) {
    fetchRelayHint(messageId: messageId, metadata: metadata, generation: deliveryGeneration, completion: completion)
  }

  func fetchRelayHint(
    messageId: String, metadata: [String: String], generation: String?,
    completion: @escaping (E2eeRelayFetchResult) -> Void
  ) {
    guard let stores = deliveryStores(generation: generation) else {
      executor.submit { completion(.cancelled) }
      return
    }
    fetchAndOpen(payload: metadata, source: .relay, stores: stores, generation: generation) { [self] outcome in
      var result: E2eeRelayFetchResult = .cancelled
      commitDelivery(generation: generation) {
        switch outcome.result {
        case .success(let opened):
          if let envelope = outcome.envelope { stores.fetched.put(messageId: messageId, envelope: envelope) }
          result = .opened(copy: Self.copy(metadata: metadata, opened: opened),
                           duplicate: !stores.encSet.insert(opened.enc))
        case .failure(let error):
          addToRetry(code: error.code, payload: metadata, source: "relay", messageId: messageId, ended: outcome.ended)
          markTerminalIfDefinitive(error, payload: metadata, messageId: messageId, ended: outcome.ended)
          noteFailure(code: error.code, transient: error.transient)
          result = .failed(code: error.code)
        }
      }
      completion(result)
    }
  }

  /// A hint's bearer stays out of the pending list; its separately protected copy shares the delivery lease.
  func forStorage(messageId: String, metadata: [String: String]) -> [String: String] {
    forStorage(messageId: messageId, metadata: metadata, generation: deliveryGeneration)
  }

  func forStorage(messageId: String, metadata: [String: String], generation: String?) -> [String: String] {
    var stored = metadata
    if let token = stored.removeValue(forKey: E2eeKeys.fetch), metadata[E2eeKeys.enc] == nil {
      commitDelivery(generation: generation) { stores()?.fetched.putToken(messageId: messageId, token: token) }
    }
    return stored
  }

  /// The pending list read (3.3): an opened, stripped copy, opened with `reopen` (no staleness check, no report, no
  /// `enc` write). A failure, an unfetched hint, returns the stripped fallback copy. `nil` for an entry that is not
  /// sealed: the caller keeps it as it is.
  ///
  /// The kid index tells which entries have a fetched envelope, and the envelope file is decoded once for all of them,
  /// not once per entry (R7). A stored hint has its `fetch` token stripped (R10), so `isSealed` alone no longer
  /// recognises it: it is sealed all the same when it still carries a `kid`, has an entry in the kid index or waits in
  /// the token file; such an entry is returned as its stripped fallback copy, never as it is, so `sinch.push.kid`
  /// never reaches the host (S8).
  func reading(_ items: [(id: String, metadata: [String: String])]) -> [E2eeCopy?] {
    guard let stores = stores() else {
      return items.map { E2eeDecryptor.isSealed($0.metadata) ? Self.copy(metadata: $0.metadata, opened: nil) : nil }
    }
    let kids = stores.fetched.kids()
    let waiting = Set(stores.fetched.tokens().keys)
    let hinted = Set(items.filter { $0.metadata[E2eeDecryptor.encKey] == nil && kids[$0.id] != nil }.map(\.id))
    let envelopes = stores.fetched.envelopes(for: hinted)
    return items.map { item in
      let sealed =
        E2eeDecryptor.isSealed(item.metadata) || item.metadata[E2eeDecryptor.kidKey] != nil || kids[item.id] != nil
        || waiting.contains(item.id) || envelopes[item.id] != nil
      guard sealed else { return nil }
      guard capable() else { return Self.copy(metadata: item.metadata, opened: nil) }
      let reader = decryptor(stores)
      let result: Result<E2eeOpened, E2eeError>
      if item.metadata[E2eeDecryptor.encKey] != nil {
        result = reader.open(source: .relay, payload: item.metadata, reopen: true)
      } else if let envelope = envelopes[item.id] {
        result = reader.open(source: .relay, envelope: envelope, reopen: true)
      } else {
        result = .failure(E2eeError(.fetchFailed))
      }
      if case .success(let opened) = result { return Self.copy(metadata: item.metadata, opened: opened) }
      return Self.copy(metadata: item.metadata, opened: nil)
    }
  }

  /// A fetched envelope leaves with its pending entry (R3-8).
  func retainFetched(only ids: Set<String>) { stores()?.fetched.retain(only: ids) }

  /// K1: the extension opened and showed this message (channel `apns` of the shared seen set): the relay's copy of it
  /// is a duplicate.
  func apnsMarked(messageId: String) -> Bool {
    stores()?.sharedSeen.channel(of: messageId) == .apns
  }

  // MARK: Reports

  /// Reports decrypt failures the extension saw (K13): event 700 per message, once, after its DELIVERED. Called at
  /// `initialize` and on foreground, after the extension's pending deliveries moved into the outbox.
  ///
  /// A failure whose DELIVERED is neither sent-marked nor queued (the extension's background upload may still be
  /// running) stays in the file and is looked at again on the next drain, for at most ``failureHoldSeconds`` (R4).
  /// `unknown_kid` / `no_key` from the extension arm the re-subscribe (E17), like the app's own.
  ///
  /// In ``E2eeMode/appOnly`` an extension that is still shipped in the app finds no key (the key is in the app's own
  /// directory) and writes `no_key`. That is not a failure of the push: the app opens it itself (tap, wake, sweep) and
  /// reports its own failure if it cannot. Those entries are dropped here, not reported and without arming the re-send (R8).
  func drainExtensionFailures() {
    guard let stores = stores() else { return }
    let seconds = now().timeIntervalSince1970
    let ready = stores.nseFailures.take { [deliveredAccounted] failure in
      deliveredAccounted(failure.messageId, failure.subscriberId)
        || seconds - failure.failedAt.timeIntervalSince1970 >= Self.failureHoldSeconds
    }
    let appOnly = mode() == .appOnly
    for failure in ready {
      if appOnly, E2eeCode(rawValue: failure.code) == .noKey { continue }
      if reportedFailures.markReported(failure.messageId) {
        failureSink(failure.messageId, failure.subscriberId)
      }
      // A failure the extension met with the key store unreadable (before first unlock) is reported, never a reason to re-send.
      if let code = E2eeCode(rawValue: failure.code) { noteFailure(code: code, transient: failure.transient) }
    }
  }

  /// Reports the failure of an app-side open as event 700, once per message id. Call after the decider queued DELIVERED.
  func reportFailure(userInfo: [AnyHashable: Any]) {
    reportFailure(payload: Self.stringPayload(userInfo))
  }

  /// The same for a payload that is already a string map (the hint a fetch started from).
  func reportFailure(payload: [String: String]) {
    guard let message = payload[E2eeKeys.messageId], !message.isEmpty,
      let subscriber = payload[E2eeKeys.subscriberId], !subscriber.isEmpty,
      reportedFailures.markReported(message)
    else { return }
    failureSink(message, subscriber)
  }

  // MARK: Retry

  /// A hint fetched later (the foreground retry) has content: the host routes it to OTP and the JS event. A retry
  /// entry is only removed once this handler took its content (R3), so a drain that runs before it is set loses
  /// nothing.
  var onLateContent: ((E2eeLateContent) -> Void)? {
    get { handlerLock.e2eeLocked { lateContentHandler } }
    set { handlerLock.e2eeLocked { lateContentHandler = newValue } }
  }

  /// Fetches the hints whose fetch failed, on foreground (3.3). Content that arrives goes to `onLateContent`: the
  /// app's UI only, a notification already delivered with the fallback text is not rewritten (K10).
  ///
  /// An entry leaves the set when its content was handed to a handler (R3) or when its fetch ended for good
  /// (`NOT_FOUND`, an oversized answer: R11, the one `fetch_failed` was reported already). With no handler wired yet
  /// nothing is fetched and nothing is removed.
  ///
  /// Two kinds of entry are retried (R10): the retry set (a fetch that failed) and the hints stored with a token in
  /// the App Group file that never got an envelope (the app was closed before the fetch ended). The second kind is
  /// the one a relaunch finds. Only one drain runs at a time (R3).
  func drainRetries() {
    guard onLateContent != nil else { return }
    let started = handlerLock.e2eeLocked { () -> Bool in
      guard !draining else { return false }
      draining = true
      return true
    }
    guard started else { return }
    let generation = deliveryGeneration
    executor.submit { [self] in
      guard let stores = deliveryStores(generation: generation) else {
        endDrain()
        return
      }
      retryStep(retryJobs(stores), 0, stores: stores, generation: generation)
    }
  }

  private func endDrain() {
    handlerLock.e2eeLocked { draining = false }
  }

  /// One hint to fetch again.
  private struct RetryJob {
    var messageId: String
    var sid: String?
    var token: String
    var source: E2eeSource
    /// A stored hint: the envelope that comes back is kept for the pending list to open (R3-8).
    var storesEnvelope: Bool
    /// The host's `identity` of the push, from the retry entry (I4).
    var identity: String? = nil
    /// The user opened the notification: the content is routed to JS even when its `enc` was shown already.
    var tapped = false
  }

  /// The retry set, then the stored hints whose token still waits and that the retry set does not hold already.
  ///
  /// In ``E2eeMode/appOnly`` the sweep owns the hints of the APNs notifications that wait in the notification centre: it
  /// fetches them, replaces the entry and clears the retry entry. A foreground retry of them would show the content in the
  /// app, which nobody asked for, so only an entry the user tapped is retried here (R4 of H19).
  private func retryJobs(_ stores: Stores) -> [RetryJob] {
    let appOnly = mode() == .appOnly
    let entries = stores.retry.entries()
    var jobs = entries.filter { !(appOnly && $0.source != "relay" && $0.tapped != true) }.map {
      RetryJob(
        messageId: $0.messageId, sid: $0.sid, token: $0.token, source: .apns, storesEnvelope: $0.source == "relay",
        identity: $0.identity, tapped: $0.tapped == true)
    }
    let known = Set(entries.map(\.messageId))
    for (id, token) in stores.fetched.tokens().sorted(by: { $0.key < $1.key }) where !known.contains(id) {
      jobs.append(RetryJob(messageId: id, sid: nil, token: token, source: .relay, storesEnvelope: true))
    }
    return jobs
  }

  private func retryStep(_ jobs: [RetryJob], _ index: Int, stores: Stores, generation: String?) {
    guard index < jobs.count, deliveryGeneration == generation else {
      endDrain()
      return
    }
    let job = jobs[index]
    var built = [E2eeDecryptor.fetchKey: job.token, E2eeKeys.messageId: job.messageId]
    if let sid = job.sid { built[E2eeDecryptor.sidKey] = sid }
    let payload = built
    fetchAndOpen(payload: payload, source: job.source, stores: stores, generation: generation) { [self] outcome in
      let delivered = commitDelivery(generation: generation) {
        if job.storesEnvelope, let envelope = outcome.envelope {
          stores.fetched.put(messageId: job.messageId, envelope: envelope)
        }
        switch outcome.result {
        case .success(let opened):
          let duplicate = !stores.encSet.insert(opened.enc)
          if let handler = onLateContent {
            handler(E2eeLateContent(
              messageId: job.messageId, source: job.source.rawValue,
              copy: Self.copy(metadata: payload, opened: opened), duplicate: job.tapped ? false : duplicate,
              identity: job.identity, tapped: job.tapped, generation: generation))
            stores.retry.remove(messageId: job.messageId)
          }
        case .failure(let error):
          if outcome.ended == .terminal {
            markTerminalIfDefinitive(error, payload: payload, ended: outcome.ended)
            stores.retry.remove(messageId: job.messageId)
            stores.fetched.removeToken(messageId: job.messageId)
          }
        }
      }
      if delivered {
        retryStep(jobs, index + 1, stores: stores, generation: generation)
      } else {
        endDrain()
      }
    }
  }

  // MARK: Internals

  private struct FetchOutcome {
    var result: Result<E2eeOpened, E2eeError>
    var envelope: Data?
    /// How the fetch ended, `nil` when none was made (no key, no token, no base URL).
    var ended: SealedFetchOutcome?
  }

  private func reportBaseURL(in stores: Stores) -> URL? {
    guard let directory = stores.container.directory,
      var base = SharedReportSessionStore(directory: directory).load()?.reportBaseURL
    else { return nil }
    base = base.trimmingCharacters(in: .whitespacesAndNewlines)
    while base.hasSuffix("/") { base.removeLast() }
    guard let url = URL(string: base), GRPCWebSealedMessageFetcher.canFetch(from: url) else { return nil }
    return url
  }

  /// Reads only the captured store. Recording the open and publishing its content are separate,
  /// generation-checked steps, so an asynchronous decrypt cannot write after a retirement.
  private func fetchAndOpen(
    payload: [String: String], source: E2eeSource, stores: Stores, generation: String?,
    then: @escaping (FetchOutcome) -> Void
  ) {
    guard payload[E2eeKeys.enc] == nil, let token = payload[E2eeKeys.fetch], !token.isEmpty,
      let generation, case .keys(let records) = stores.keyStore.heldKeys(), !records.isEmpty else {
      executor.submit { [self] in
        let result = decryptor(stores).open(source: source, payload: payload)
        then(FetchOutcome(result: result, envelope: nil, ended: nil))
      }
      return
    }
    coalescedFetch(token: token, generation: generation, baseURL: reportBaseURL(in: stores)) { [self] ended in
      let decryptor = decryptor(stores, fetcher: PrefetchedFetcher(ended))
      let result = decryptor.open(source: source, payload: payload)
      if case .envelope(let bytes) = ended {
        then(FetchOutcome(result: result, envelope: bytes, ended: ended))
      } else {
        then(FetchOutcome(result: result, envelope: nil, ended: ended))
      }
    }
  }

  private struct FetchKey: Hashable {
    let token: String
    let generation: String
  }

  /// How many callers wait for a fetch of `token` now (including the one that leads it).
  func inFlightWaiters(for token: String) -> Int {
    handlerLock.e2eeLocked { inFlight.filter { $0.key.token == token }.values.reduce(0) { $0 + $1.count } }
  }

  private func coalescedFetch(
    token: String, generation: String, baseURL: URL?, then: @escaping (SealedFetchOutcome) -> Void
  ) {
    let key = FetchKey(token: token, generation: generation)
    let leads = handlerLock.e2eeLocked { () -> Bool in
      if inFlight[key] != nil {
        inFlight[key]?.append(then)
        return false
      }
      inFlight[key] = [then]
      return true
    }
    guard leads else { return }
    executor.submit { [self] in
      let ended = deliveryGeneration == generation
        ? baseURL.map { makeFetcher($0).fetchOutcome(token: token) } ?? .retryable : .retryable
      let waiters = handlerLock.e2eeLocked { inFlight.removeValue(forKey: key) ?? [] }
      for waiter in waiters { waiter(ended) }
    }
  }

  private func addToRetry(
    code: E2eeCode, payload: [String: String], source: String, messageId: String? = nil, ended: SealedFetchOutcome?,
    tapped: Bool = false
  ) {
    // A terminal end (`NOT_FOUND`, over the size cap) cannot succeed later: the one `fetch_failed` is all there is (R11).
    guard code == .fetchFailed, ended != .terminal, let token = payload[E2eeDecryptor.fetchKey],
      let id = messageId ?? payload[E2eeKeys.messageId]
    else { return }
    stores()?.retry.add(
      messageId: id, sid: payload[E2eeDecryptor.sidKey], token: token, source: source, identity: payload["identity"],
      tapped: tapped)
  }

  // MARK: The sweep's view of failures and retries (H19)

  /// The ids of `messageIds` that failed for good (``E2eeReportedFailures/markTerminal(_:)``) and have no retry entry
  /// waiting. Definitive means a bad or unsupported envelope, a decrypt that failed, malformed or stale content, an
  /// `unknown_kid` read from a readable key store, or a fetch that ended `NOT_FOUND` or over the size cap: nothing later
  /// changes the result, so the sweep leaves them alone instead of opening them again at every foreground.
  ///
  /// A failure that may pass is not in the list although it was reported (once per message id, by the ledger): a `no_key`
  /// from a key file that could not be read yet (a launch before the first unlock), a `fetch_failed` that may succeed
  /// later, including one whose retry entry the bounded list evicted. The next sweep opens or fetches it again (R6).
  /// Reads the retry file: call off the main thread.
  func terminalFailures(among messageIds: [String]) -> Set<String> {
    let terminal = reportedFailures.terminal(among: messageIds)
    guard !terminal.isEmpty, let stores = stores() else { return [] }
    let retrying = Set(stores.retry.entries().map(\.messageId))
    return terminal.subtracting(retrying)
  }

  /// Records that the failure of an app-side open or fetch is definitive, so the sweep stops looking at its message (R6).
  /// `no_key` never is (the key may arrive, or the file may be readable later), nor is a transient failure or a fetch
  /// whose end was not terminal.
  private func markTerminalIfDefinitive(
    _ error: E2eeError, payload: [String: String], messageId: String? = nil, ended: SealedFetchOutcome? = nil
  ) {
    guard let id = messageId ?? payload[E2eeKeys.messageId], !id.isEmpty else { return }
    let definitive: Bool
    switch error.code {
    case .badEnvelope, .unsupportedVersion, .decryptFailed, .malformedContent, .stale, .unknownKid:
      definitive = !error.transient
    case .fetchFailed:
      definitive = ended == .terminal
    case .noKey:
      definitive = false
    }
    if definitive { reportedFailures.markTerminal(id) }
  }

  /// A hint the sweep fetched has its content: its retry entry is done. Writes the retry file: call off the main thread.
  func hintFetchedBySweep(messageId: String, generation: String) {
    commitDelivery(generation: generation) { stores()?.retry.remove(messageId: messageId) }
  }

  // MARK: The sweep of the notification centre (H19)

  /// The sweep of the delivered notifications: the host side wires it, the SDK asks for it at launch and on every
  /// foreground. Nothing happens while no handler is wired.
  var onDeliveredSweep: (() -> Void)? {
    get { handlerLock.e2eeLocked { deliveredSweepHandler } }
    set { handlerLock.e2eeLocked { deliveredSweepHandler = newValue } }
  }

  /// Asks for a sweep of the notification centre. A no-op outside ``E2eeMode/appOnly``, decided by the sweeper.
  func sweepDeliveredNotifications() {
    onDeliveredSweep?()
  }

  /// The ids the key store holds a key for, as the base64url `kid` a sealed push names (an inline envelope names it in
  /// `sinch.push.kid`; a hint does not). Empty while the store cannot be read. Reads the key file: off the main thread.
  func heldKeyIds() -> Set<String> {
    guard case .keys(let records)? = stores()?.keyStore.heldKeys() else { return [] }
    return Set(records.map(\.kid))
  }

  // MARK: Maps

  /// The string-valued top-level entries of a push: what the opener reads.
  static func stringPayload(_ userInfo: [AnyHashable: Any]) -> [String: String] {
    E2eeExtensionSession.stringPayload(userInfo)
  }

  /// `userInfo` without `sinch.push.enc`, `fetch`, `kid` and `dec`: they never reach host code (S8).
  static func stripped(_ userInfo: [AnyHashable: Any]) -> [AnyHashable: Any] {
    var map = userInfo
    for key in E2eeKeys.stripped { map.removeValue(forKey: key) }
    return map
  }

  /// `userInfo` stripped, then the normalised map over it: keeps `aps`, the category and every non-string value. The
  /// sealed title and body ride in `aps.alert` (where the host reads them), not as data keys; `sinch.push.otp.code`
  /// is not in the map (K4).
  static func merged(_ userInfo: [AnyHashable: Any], with map: [String: String], opened: E2eeOpened) -> [AnyHashable: Any] {
    var merged = stripped(userInfo)
    for (key, value) in map where key != "title" && key != "body" && key != "imageUrl" && key != "aps" {
      merged[key] = value
    }
    merged.removeValue(forKey: E2eeDecryptor.otpCodeKey)
    // `dec` is the extension's informational mark on the notification it rewrote; it never leaves native code (S8).
    for key in E2eeKeys.stripped { merged.removeValue(forKey: key) }
    if E2eeKeys.isOtp(map) || E2eeKeys.isOtp(stringPayload(userInfo)) {
      merged["sinch.push.kind"] = "otp"
    } else if !opened.content.title.isEmpty || !opened.content.body.isEmpty {
      var aps = (merged["aps"] as? [AnyHashable: Any]) ?? [:]
      var alert = (aps["alert"] as? [AnyHashable: Any]) ?? [:]
      if let body = aps["alert"] as? String { alert["body"] = body }
      if !opened.content.title.isEmpty { alert["title"] = opened.content.title }
      if !opened.content.body.isEmpty { alert["body"] = opened.content.body }
      aps["alert"] = alert
      merged["aps"] = aps
    }
    return merged
  }

  /// The relay frame as the host sees it: the stripped metadata (S8), with the decrypted `title`, `body`, `imageUrl` and
  /// metadata when `opened` is given. The sealed frame itself is what the pending store keeps (S2).
  static func copy(metadata: [String: String], opened: E2eeOpened?) -> E2eeCopy {
    guard let opened else {
      return E2eeCopy(metadata: metadata.filter { !E2eeKeys.stripped.contains($0.key) }, title: nil, body: nil, imageUrl: nil)
    }
    // The frame has fields of its own for the three content keys; they are not metadata unless the frame had them.
    let contentKeys = ["title", "body", "imageUrl"].filter { metadata[$0] == nil }
    var map = E2eeDecryptor.normalise(payload: metadata, opened: opened, dropOtpCode: true)
    for key in contentKeys { map.removeValue(forKey: key) }
    map.removeValue(forKey: E2eeKeys.dec)
    if E2eeKeys.isOtp(map) || E2eeKeys.isOtp(metadata) {
      map["sinch.push.kind"] = "otp"
      for key in E2eeKeys.displayFields { map.removeValue(forKey: key) }
      return E2eeCopy(metadata: map, title: nil, body: nil, imageUrl: nil)
    }
    return E2eeCopy(
      metadata: map, title: opened.content.title.isEmpty ? nil : opened.content.title,
      body: opened.content.body.isEmpty ? nil : opened.content.body,
      imageUrl: opened.content.imageUrl.isEmpty ? nil : opened.content.imageUrl)
  }

  // MARK: Entry-point dedupe (K1)

  /// K1: at most one JS event per message: `true` for the first caller of a message id (or of an `enc`, when
  /// the push carries no id), `false` for every later one. A push with neither always emits.
  func claimEvent(_ strings: [String: String]) -> Bool {
    guard let key = [strings[E2eeKeys.messageId], strings[E2eeKeys.enc]].compactMap({ $0 }).first(where: { !$0.isEmpty })
    else { return true }
    lock.lock()
    defer { lock.unlock() }
    if emitted.contains(key) { return false }
    emitted.append(key)
    if emitted.count > Self.emittedCapacity { emitted.removeFirst(emitted.count - Self.emittedCapacity) }
    return true
  }

  // MARK: Replace on completion (I3)

  /// A hint fetch started for `messageId`. `replace`: the entry point that started it is `willPresent`, so the tray's
  /// notification is replaced when the fetch lands.
  func beginHintFetch(messageId: String, replace: Bool, generation: String? = nil) {
    lock.lock()
    defer { lock.unlock() }
    replaceOnCompletion[HintKey(messageId: messageId, generation: generation)] = replace
  }

  /// A second entry point (`willPresent` after `didReceiveRemoteNotification`) saw the same hint while its fetch is in
  /// flight: the replacement is now wanted when it lands. Returns whether a fetch was in flight (nothing is recorded
  /// for one that already ended).
  @discardableResult
  func requestReplaceOnCompletion(messageId: String, generation: String? = nil) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard replaceOnCompletion[HintKey(messageId: messageId, generation: generation)] != nil else { return false }
    replaceOnCompletion[HintKey(messageId: messageId, generation: generation)] = true
    return true
  }

  /// The fetch ended: whether the notification is to be replaced, and the record is gone.
  func finishHintFetch(messageId: String, generation: String? = nil) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return replaceOnCompletion.removeValue(forKey: HintKey(messageId: messageId, generation: generation)) ?? false
  }
}

/// Hands the decryptor the answer of a fetch that already ran.
private final class PrefetchedFetcher: SealedMessageFetcher {
  private let outcome: SealedFetchOutcome

  init(_ outcome: SealedFetchOutcome) {
    self.outcome = outcome
  }

  func fetchEnvelope(token: String) -> Data? {
    if case .envelope(let bytes) = outcome { return bytes }
    return nil
  }
}
