//  E2eeExtensionSession.swift — the once-only life of one extension request.
//
//  Ported from the native SDK (`SinchPushNotificationExtension+Session.swift`), replacing RN's `E2eeNseSession` /
//  `E2eeNseProcessor` (P8, N2, K7). `SinchPushNotificationExtension.Session` (the @objc entry of the extension
//  pod) wraps this and hands the delivery report to the background upload first. It lives in `Core` so
//  `swift test` covers it with fakes.
//
//  The content handler runs exactly once: the decrypt completion, the fetch completion, the 20 s hard stop and
//  `timeWillExpire()` race, one wins and the others do nothing. **Only the winner writes** (the `enc` set, the
//  `apns` mark of the seen set, the failure file): a late open that lost the race records nothing, so the app
//  still treats the push as unseen and shows the content itself.

import Foundation
import UserNotifications

/// A fetcher that can be told to stop: the extension's `timeWillExpire` and its 20 s hard stop end a fetch in flight.
protocol CancellableSealedMessageFetcher: SealedMessageFetcher {
  func cancel()
}

extension GRPCWebSealedMessageFetcher: CancellableSealedMessageFetcher {}

/// What the extension did with a push, for the host's own log (`E2eeExtensionSession.outcome`).
enum E2eeExtensionOutcome: Equatable {
  /// Not a sealed push: handed back untouched.
  case notSealed
  /// Opened: the content shows the decrypted title and body, and `userInfo["sinch.push.dec"]` is `"1"`.
  case opened
  /// Not opened: the content is the original (the fallback text). `code` is the lowercase code of CONTRACT E17
  /// (`no_key`, `decrypt_failed`, `fetch_failed`, ...), never a key, plaintext or envelope text.
  case failed(code: String)
}

/// The seams of a session, replaced by tests.
struct E2eeExtensionEnvironment {
  var makeFetcher: (URL) -> CancellableSealedMessageFetcher
  /// Runs the work of a push off the calling thread.
  var run: (@escaping () -> Void) -> Void
  /// Calls the work after the delay; returns a closure that cancels it.
  var after: (TimeInterval, @escaping () -> Void) -> (() -> Void)
  var nowSeconds: () -> Int64
  var log: (String) -> Void
  /// The hard stop: the fallback content is handed back this long after the push arrived (E13, 30 s budget).
  var hardStop: TimeInterval = 20

  static let live = E2eeExtensionEnvironment(
    makeFetcher: { GRPCWebSealedMessageFetcher(baseURL: $0) },
    run: { work in DispatchQueue.global(qos: .userInitiated).async(execute: work) },
    after: { delay, work in
      let item = DispatchWorkItem(block: work)
      DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: item)
      return { item.cancel() }
    },
    nowSeconds: { Int64(Date().timeIntervalSince1970) },
    log: { line in NSLog("[SinchPush] %@", line) })
}

/// One delivered request. The service extension keeps it for `serviceExtensionTimeWillExpire`; everything a
/// request needs lives here, so a reused extension process, or two requests alive at once, never share a handler
/// or a task.
final class E2eeExtensionSession {
  private struct State {
    var finished = false
    var outcome: E2eeExtensionOutcome?
    var cancelFetch: (() -> Void)?
    var cancelHardStop: (() -> Void)?
    /// A fetch is running now (set while the decryptor waits for the fetcher).
    var fetchInProgress = false
  }

  private let state = E2eeLockedState(State())
  private let original: UNNotificationContent
  private let contentHandler: (UNNotificationContent) -> Void
  private let container: ReportContainer
  private let environment: E2eeExtensionEnvironment
  private let keys: E2eeKeyStore?
  private let generation: String?
  private let fallbackGeneration: String?

  init(
    original: UNNotificationContent, container: ReportContainer, environment: E2eeExtensionEnvironment = .live,
    contentHandler: @escaping (UNNotificationContent) -> Void
  ) {
    self.original = original
    self.container = container
    self.environment = environment
    self.contentHandler = contentHandler
    let keys = container.isShared ? container.directory.map { E2eeKeyStore(directory: $0, installationId: { nil }) } : nil
    self.keys = keys
    fallbackGeneration = keys?.deliveryGeneration
    generation = keys?.extensionGeneration
  }

  /// What was done with the push, set before the content handler runs; `nil` until then. For the host's log.
  var outcome: E2eeExtensionOutcome? { state.withLock { $0.outcome } }

  /// Hands back the best content so far, the fallback (the original content), and cancels the fetch. Does nothing
  /// when the content handler already ran.
  ///
  /// The failure it records is `fetch_failed` when a fetch was in progress, and `decrypt_failed` otherwise (the open
  /// itself did not finish in time): R12.
  func timeWillExpire() {
    expire()
  }

  /// The code of an open the clock ended: the fetch when one was running, the decrypt otherwise.
  private func expire() {
    let fetching = state.withLock { $0.fetchInProgress }
    finishFailed(code: (fetching ? E2eeCode.fetchFailed : E2eeCode.decryptFailed).rawValue)
  }

  // MARK: Flow

  func start() {
    let payload = Self.stringPayload(original.userInfo)
    guard payload[E2eeKeys.owner] == "sinch", E2eeDecryptor.isSealed(payload) else {
      finish(fallback, outcome: .notSealed)
      return
    }
    guard generation != nil, generation == fallbackGeneration else {
      finishFailed(code: E2eeCode.noKey.rawValue)
      return
    }
    let cancelHardStop = environment.after(environment.hardStop) { [self] in
      expire()
    }
    let alreadyDone = state.withLock { state -> Bool in
      state.cancelHardStop = cancelHardStop
      return state.finished
    }
    if alreadyDone { cancelHardStop() }
    environment.run { [self] in open(payload: payload) }
  }

  private func open(payload: [String: String]) {
    guard let directory = container.directory, let keys, keys.extensionGeneration == generation else {
      // No container at all (the App Group is unreachable): nothing can be opened or recorded.
      finishFailed(code: E2eeCode.noKey.rawValue)
      return
    }
    // K8: no installation id here is deliberate. The extension cannot read the app's Keychain item, and it does not
    // need to: each key record binds its own `installation_id` into the HPKE `info` (E15), so a record of another
    // installation fails to open instead of opening wrongly, and the keys live in the App Group, which an
    // uninstall removes with the app.
    var fetcher: SealedMessageFetcher?
    if payload[E2eeDecryptor.encKey] == nil, payload[E2eeDecryptor.fetchKey] != nil, container.isShared,
      let session = SharedReportSessionStore(directory: directory).load(),
      let baseURL = Self.baseURL(session.reportBaseURL)
    {
      // Only the base URL of the mirror is needed: the token of the hint is the credential, so an expired access
      // token no longer matters. A missing or cleared mirror leaves no fetcher: `fetch_failed` at once.
      let made = environment.makeFetcher(baseURL)
      fetcher = FetchProgressFetcher(wrapping: made) { [state] running in
        state.withLock { $0.fetchInProgress = running }
      }
      let cancel: () -> Void = { made.cancel() }
      let finished = state.withLock { state -> Bool in
        state.cancelFetch = cancel
        return state.finished
      }
      if finished { made.cancel() }
    }
    // No `encSet`: the winner of the race records the `enc` itself, after the content handler was claimed (P8).
    let decryptor = E2eeDecryptor(
      keys: keys, fetcher: fetcher, encSet: nil, nowSeconds: environment.nowSeconds, log: environment.log)
    switch decryptor.open(source: .nse, payload: payload) {
    case .success(let opened):
      finishOpened(opened, payload: payload)
    case .failure(let error):
      finishFailed(code: error.code.rawValue, transient: error.transient)
    }
  }

  private var fallback: UNNotificationContent {
    var keys = [E2eeDecryptor.otpCodeKey, E2eeKeys.dec, E2eeKeys.deliveryGeneration, E2eeKeys.fetchReference]
    if (original.userInfo[E2eeKeys.owner] as? String) == "sinch" || original.userInfo[E2eeKeys.enc] != nil {
      keys.append(E2eeKeys.fetch)
    }
    guard keys.contains(where: { original.userInfo[$0] != nil }),
      let content = original.mutableCopy() as? UNMutableNotificationContent
    else { return original }
    for key in keys { content.userInfo.removeValue(forKey: key) }
    return content
  }

  private func fallbackForHandoff(_ content: UNNotificationContent) -> UNNotificationContent {
    let payload = Self.stringPayload(original.userInfo)
    guard payload[E2eeKeys.owner] == "sinch", payload[E2eeKeys.enc] == nil,
      let fallbackGeneration, let copy = content.mutableCopy() as? UNMutableNotificationContent
    else { return content }
    var reference: String?
    keys?.commitDelivery(generation: fallbackGeneration) {
      reference = NseFetchReferences(container: container).save(
        payload: payload, generation: fallbackGeneration, now: environment.nowSeconds())
    }
    if let reference { copy.userInfo[E2eeKeys.fetchReference] = reference }
    return copy
  }

  private func finishOpened(_ opened: E2eeOpened, payload: [String: String]) {
    let content = (original.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
    var userInfo = E2eeApp.stripped(original.userInfo)
    let map = E2eeDecryptor.normalise(payload: payload, opened: opened, dropOtpCode: true)
    let isOtp = E2eeKeys.isOtp(map) || E2eeKeys.isOtp(payload)
    if !isOtp {
      if !opened.content.title.isEmpty { content.title = opened.content.title }
      if !opened.content.body.isEmpty { content.body = opened.content.body }
      userInfo = E2eeApp.merged(original.userInfo, with: map, opened: opened)
    } else {
      for (key, value) in map where !E2eeKeys.displayFields.contains(key) && key != "aps" {
        userInfo[key] = value
      }
      userInfo["sinch.push.kind"] = "otp"
    }
    userInfo[E2eeKeys.dec] = "1"
    userInfo[E2eeKeys.deliveryGeneration] = generation
    content.userInfo = userInfo
    let delivered = finish(content, outcome: .opened) { [container] in
      // Only the winner records (P8): the `enc` of the shown content, and, after the successful open (F8), the
      // message id with the `apns` channel: the app's own handlers for this push stay `.present`, the relay
      // drops its copy of the message.
      EncSet(container: container).insert(opened.enc)
      if let id = payload[E2eeKeys.messageId], !id.isEmpty {
        SharedSeenStore(container: container).markSeen(id, channel: .apns)
      }
    }
    if !delivered { environment.log("e2ee nse opened after the content was handed back") }
  }

  private func finishFailed(code: String, transient: Bool = false) {
    let payload = Self.stringPayload(original.userInfo)
    finish(fallback, outcome: .failed(code: code)) { [container] in
      // Written after DELIVERED (whose hand-off ran first); the app reports it as event 700 (K13). Only the
      // winner writes it: a failure of a push the clock already ended is the clock's to record, once.
      if let message = payload[E2eeKeys.messageId], let subscriber = payload[E2eeKeys.subscriberId],
        !message.isEmpty, !subscriber.isEmpty
      {
        PendingE2eeFailureStore(container: container)
          .append(messageId: message, subscriberId: subscriber, code: code, transient: transient)
      }
    }
  }

  /// Hands `content` to the content handler once. `beforeHandler` runs only for the winner, before the handler.
  @discardableResult
  private func finish(
    _ content: UNNotificationContent, outcome: E2eeExtensionOutcome, beforeHandler: (() -> Void)? = nil
  ) -> Bool {
    let cancels = state.withLock { state -> [(() -> Void)?]? in
      guard !state.finished else { return nil }
      state.finished = true
      state.outcome = outcome
      return [state.cancelFetch, state.cancelHardStop]
    }
    guard let cancels else { return false }
    for cancel in cancels { cancel?() }
    if outcome == .opened {
      // The app retires the generation under this same lock before it deletes any keys or clears shared state.
      if keys?.commitDelivery(generation: generation, requiresExtension: true, {
        beforeHandler?()
        contentHandler(content)
      }) != true {
        state.withLock { $0.outcome = .failed(code: E2eeCode.noKey.rawValue) }
        contentHandler(fallbackForHandoff(fallback))
      }
    } else {
      if let beforeHandler { keys?.commitDelivery(generation: generation, requiresExtension: true, beforeHandler) }
      contentHandler(fallbackForHandoff(content))
    }
    return true
  }

  /// Fetch tokens travel only to a validated HTTPS origin.
  private static func baseURL(_ text: String) -> URL? {
    var base = text.trimmingCharacters(in: .whitespacesAndNewlines)
    while base.hasSuffix("/") { base.removeLast() }
    guard let url = URL(string: base), GRPCWebSealedMessageFetcher.canFetch(from: url)
    else { return nil }
    return url
  }

  /// The string-valued top-level entries of a push: what the opener and the report keys read.
  static func stringPayload(_ userInfo: [AnyHashable: Any]) -> [String: String] {
    var payload: [String: String] = [:]
    for (key, value) in userInfo {
      if let key = key as? String, let value = value as? String { payload[key] = value }
    }
    return payload
  }
}

/// Tells the session when a fetch starts and ends, so an expiry knows whether it interrupted one (R12).
private final class FetchProgressFetcher: SealedMessageFetcher {
  private let inner: CancellableSealedMessageFetcher
  private let progress: (Bool) -> Void

  init(wrapping inner: CancellableSealedMessageFetcher, progress: @escaping (Bool) -> Void) {
    self.inner = inner
    self.progress = progress
  }

  func fetchEnvelope(token: String) -> Data? {
    progress(true)
    defer { progress(false) }
    return inner.fetchEnvelope(token: token)
  }
}

/// The notification carries only an opaque reference. The bearer stays in the App Group under iOS Data
/// Protection and is excluded from backup. The key store's delivery lock serializes writes and revocation.
struct NseFetchReferences {
  private struct Entry: Codable {
    let reference: String
    let generation: String
    let messageId: String
    let subscriberId: String
    let sid: String?
    let token: String
    let expires: Int64
  }

  let container: ReportContainer
  private var file: URL? { container.directory?.appendingPathComponent("e2ee-nse-fetch-references.json") }

  func save(payload: [String: String], generation: String, now: Int64) -> String? {
    guard container.isShared, let file,
      let token = payload[E2eeKeys.fetch], !token.isEmpty,
      let messageId = payload[E2eeKeys.messageId], !messageId.isEmpty,
      let subscriberId = payload[E2eeKeys.subscriberId], !subscriberId.isEmpty
    else { return nil }
    var entries = load(file).filter { $0.generation == generation && $0.expires > now }
    let reference = UUID().uuidString
    entries.append(Entry(
      reference: reference, generation: generation, messageId: messageId, subscriberId: subscriberId,
      sid: payload[E2eeKeys.sid], token: token, expires: now + E2eeEnvelope.maxEnvelopeAgeSeconds))
    guard let data = try? JSONEncoder().encode(Array(entries.suffix(128))), container.write(data, to: file)
    else { return nil }
    return reference
  }

  func token(for payload: [String: String], generation: String, now: Int64) -> String? {
    guard container.isShared, let file, let reference = payload[E2eeKeys.fetchReference],
      payload[E2eeKeys.owner] == "sinch"
    else { return nil }
    return load(file).first {
      $0.reference == reference && $0.generation == generation && $0.expires > now
        && $0.messageId == payload[E2eeKeys.messageId] && $0.subscriberId == payload[E2eeKeys.subscriberId]
        && $0.sid == payload[E2eeKeys.sid]
    }?.token
  }

  func removeAll() {
    if let file { try? FileManager.default.removeItem(at: file) }
  }

  private func load(_ file: URL) -> [Entry] {
    guard let data = try? Data(contentsOf: file) else { return [] }
    return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
  }
}
