//  E2eeDecryptor.swift — the one place a sealed push is opened (CONTRACT E4-E7, E17).
//
//  Ported from the native SDK (`SinchChatSDKNotificationExtension/E2ee/E2eeDecryptor.swift`): the notification
//  service extension and the app run the same code, and replaces RN's own `E2eeOpener` / `E2eeNormalizer`.
//  Same flow, same order of E17 checks, same `normalise` map. What stays RN's, by dependency:
//   - the crypto primitives (`E2eeEnvelope`, `E2eeHpke`, `E2eeSealedContentReader`), which the key store and the
//     vector tests are written against, take `[UInt8]` where the native ones take `Data`;
//   - the key store (`E2eeKeyStore`, H9) and its "cannot be read right now" answer, which decides `transient`
//     (the re-subscribe flag never arms for it, E17);
//   - the installation filter of the app (N4): the extension has no installation id (K8).

import Foundation

/// The native name of the failure code enum (`E2eeFailureCode`).
typealias E2eeFailureCode = E2eeCode

/// Where a sealed push came from. Only logs read it.
enum E2eeSource: String {
  case apns, fcm, relay, nse
}

/// The seam to the key store (the App Group file store; a fake in tests). Returns every key the device holds:
/// `pending`, `current` and `previous` (E17 step 5, F5), or "not readable right now".
protocol E2eeKeyReader {
  func heldKeys() -> E2eeHeldKeys
}

extension E2eeKeyStore: E2eeKeyReader {}

/// The seam to the fetch RPC (`GetSealedMessage`, E13). Blocking: callers run the open off the scheduler (B1).
protocol SealedMessageFetcher: AnyObject {
  /// The binary envelope, or `nil` when the fetch failed.
  func fetchEnvelope(token: String) -> Data?
  /// The same fetch with its end told apart (R11). The default folds a `nil` into `retryable`.
  func fetchOutcome(token: String) -> SealedFetchOutcome
}

extension SealedMessageFetcher {
  func fetchOutcome(token: String) -> SealedFetchOutcome {
    fetchEnvelope(token: token).map { .envelope($0) } ?? .retryable
  }
}

/// What one fetch came to.
enum SealedFetchOutcome: Equatable {
  case envelope(Data)
  /// Do not try again: `NOT_FOUND` (expired, unknown or malformed token), an answer over the size cap and any
  /// other answer a second try cannot change.
  case terminal
  /// A transport error, a 5xx, `UNAVAILABLE`, `DEADLINE_EXCEEDED`, `RESOURCE_EXHAUSTED`, the budget, a cancel:
  /// another try may succeed (H15).
  case retryable
}

extension E2eeEnvelope {
  /// 72 h + 10 min of skew (E8, M1); hard-coded, not a server value.
  static let maxEnvelopeAgeSeconds: Int64 = 259_800
}

/// A successfully opened sealed push. Prints `kid` and `sid` only (S4): the content is plaintext.
struct E2eeOpened: CustomStringConvertible, CustomDebugStringConvertible {
  let content: E2eeSealedContent
  /// The HPKE encapsulated key: the dedupe key (E16).
  let enc: [UInt8]
  let sid: String
  let kid: String
  /// The `enc` was already in the shared set: a second copy of a message already shown (F8). Always `false` on a
  /// reopen and when the decryptor has no set. The caller decides what to suppress; the open itself succeeded.
  var duplicate: Bool

  var description: String { "E2eeOpened(kid=\(kid), sid=\(sid))" }
  var debugDescription: String { description }
}

struct E2eeDecryptor {
  static let encKey = E2eeKeys.enc
  static let fetchKey = E2eeKeys.fetch
  static let kidKey = E2eeKeys.kid
  static let sidKey = E2eeKeys.sid
  static let decKey = E2eeKeys.dec
  static let otpCodeKey = "sinch.push.otp.code"

  private let keys: E2eeKeyReader
  private let installationId: () -> String?
  private let fetcher: SealedMessageFetcher?
  private let encSet: EncSet?
  private let nowSeconds: () -> Int64
  private let log: (String) -> Void

  /// - Parameters:
  ///   - installationId: the installation id of this install when it is known (E15, N4): a held key of another
  ///     installation is never used. `nil` (the extension, K8) filters nothing.
  ///   - encSet: The shared `enc` set. Written after a successful open, never on a reopen. `nil`: no dedupe, and
  ///     nothing written (the extension records the `enc` itself, only when it wins the race: P8).
  ///   - log: Receives one line per open: the source, the outcome, the `sid`. Never a key id, an envelope, a fetch
  ///     token or content (E2, R3-10).
  init(
    keys: E2eeKeyReader, installationId: @escaping () -> String? = { nil }, fetcher: SealedMessageFetcher? = nil,
    encSet: EncSet? = nil, nowSeconds: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) },
    log: @escaping (String) -> Void = { _ in }
  ) {
    self.keys = keys
    self.installationId = installationId
    self.fetcher = fetcher
    self.encSet = encSet
    self.nowSeconds = nowSeconds
    self.log = log
  }

  /// Whether `payload` carries a sealed message: the envelope (`sinch.push.enc`) or a hint to fetch
  /// (`sinch.push.fetch`). A payload without either never touches the decryptor (an old server, E23, S7).
  static func isSealed(_ payload: [String: String]) -> Bool {
    payload[encKey] != nil || payload[fetchKey] != nil
  }

  /// Opens the sealed message of `payload`.
  ///
  /// An inline `enc` is opened as is; with `fetch` and no `enc` the fetcher gets the token and the envelope it
  /// returns goes through the same checks (E13). A payload with neither is `bad_envelope`: callers test `isSealed`.
  ///
  /// A hint is answered `no_key` before the fetch when the device holds no key (H6): nothing could open the result.
  /// A fetched envelope over `E2eeEnvelope.maxBinaryLength` is `bad_envelope` before it is parsed (H6).
  ///
  /// - Parameter reopen: The SDK re-reads an envelope it already accepted (R3-7): staleness is skipped, the `enc`
  ///   set is not written and `duplicate` is `false`. A reopen that fails is the caller's fallback copy.
  func open(source: E2eeSource, payload: [String: String], reopen: Bool = false) -> Result<E2eeOpened, E2eeError> {
    let parsed: Result<E2eeEnvelope, E2eeError>
    var visibleSid: String?
    if let text = payload[Self.encKey] {
      parsed = Self.parse { try E2eeEnvelope.parse(text) }
    } else if let token = payload[Self.fetchKey] {
      visibleSid = Self.loggableSid(payload[Self.sidKey])
      if let unusable = unusableKeys() {
        parsed = .failure(unusable)
      } else if !token.isEmpty, let fetcher, let bytes = fetcher.fetchEnvelope(token: token) {
        // An empty token is never sent; no fetcher or a failed fetch is `fetch_failed` (E13).
        parsed = Self.parseFetched(bytes)
      } else {
        parsed = .failure(E2eeError(.fetchFailed))
      }
    } else {
      parsed = .failure(E2eeError(.badEnvelope))
    }
    return finish(source: source, parsed: parsed, reopen: reopen, visibleSid: visibleSid)
  }

  /// Opens an envelope the caller already holds as bytes (a fetched envelope read back from the store, R3-8). The
  /// size bound of a fetched envelope applies.
  func open(source: E2eeSource, envelope bytes: Data, reopen: Bool = false) -> Result<E2eeOpened, E2eeError> {
    finish(source: source, parsed: Self.parseFetched(bytes), reopen: reopen, visibleSid: nil)
  }

  private static func parse(_ body: () throws -> E2eeEnvelope) -> Result<E2eeEnvelope, E2eeError> {
    do { return .success(try body()) } catch let error as E2eeError { return .failure(error) } catch {
      return .failure(E2eeError(.badEnvelope))
    }
  }

  private static func parseFetched(_ bytes: Data) -> Result<E2eeEnvelope, E2eeError> {
    guard bytes.count <= E2eeEnvelope.maxBinaryLength else { return .failure(E2eeError(.badEnvelope)) }
    return parse { try E2eeEnvelope.parse(bytes: [UInt8](bytes)) }
  }

  /// CryptoKit's HPKE needs iOS 17 / macOS 14; below that nothing can be opened.
  private static var hpkeAvailable: Bool {
    if #available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *) { return true }
    return false
  }

  /// The visible `sinch.push.sid` of a hint, for the log line of a failure that has no parsed envelope. It is not
  /// authenticated, so only a value of the sid alphabet and length is logged.
  private static func loggableSid(_ text: String?) -> String? {
    guard let text, (1...E2eeEnvelope.maxSidLength).contains(text.utf8.count),
      text.utf8.allSatisfy({ byte in
        switch byte {
        case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x5F, 0x2E, 0x7E, 0x2D: return true
        default: return false
        }
      })
    else { return nil }
    return text
  }

  /// The keys step 5 may use, or the reason there are none: `no_key` transient when the store cannot be read right
  /// now, `no_key` when it holds nothing for this installation.
  private func usableKeys() -> Result<[E2eeKeyRecord], E2eeError> {
    let held: [E2eeKeyRecord]
    switch keys.heldKeys() {
    case .unavailable: return .failure(E2eeError(.noKey, transient: true))
    case .keys(let records): held = records
    }
    let installation = installationId()
    let usable = installation.map { id in held.filter { $0.installationId == id } } ?? held
    return usable.isEmpty ? .failure(E2eeError(.noKey)) : .success(usable)
  }

  /// H6: a fetch hint is only worth following when a key could open what comes back; below iOS 17 there is no
  /// HPKE at all. `nil` when the device could open it.
  private func unusableKeys() -> E2eeError? {
    guard Self.hpkeAvailable else { return E2eeError(.noKey) }
    if case .failure(let error) = usableKeys() { return error }
    return nil
  }

  private func finish(
    source: E2eeSource, parsed: Result<E2eeEnvelope, E2eeError>, reopen: Bool, visibleSid: String?
  ) -> Result<E2eeOpened, E2eeError> {
    var sid: String? = visibleSid
    let result: Result<E2eeOpened, E2eeError>
    switch parsed {
    case .failure(let error):
      result = .failure(error)
    case .success(let envelope):
      sid = envelope.sid
      result = openParsed(envelope, reopen: reopen)
    }
    let label = (reopen ? "reopen " : "open ") + source.rawValue
    let sidText = sid.map { " sid=\($0)" } ?? ""
    switch result {
    case .success(let opened):
      log("e2ee \(label) ok\(sidText)\(opened.duplicate ? " duplicate" : "")")
    case .failure(let error):
      log("e2ee \(label) failed code=\(error.code.rawValue)\(sidText)")
    }
    return result
  }

  /// Steps 5 to 8 of E17.
  private func openParsed(_ envelope: E2eeEnvelope, reopen: Bool) -> Result<E2eeOpened, E2eeError> {
    // Below iOS 17 / macOS 14 there is no HPKE: no key can open anything, so `no_key`, before the store is read (H2).
    guard #available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *) else { return .failure(E2eeError(.noKey)) }

    // Step 5: the kid is one of the keys the device holds.
    let held: [E2eeKeyRecord]
    switch usableKeys() {
    case .failure(let error): return .failure(error)
    case .success(let records): held = records
    }
    guard let record = held.first(where: { $0.kid == envelope.kidText }) else {
      return .failure(E2eeError(.unknownKid))
    }

    // Step 6: HPKE open over `info` built from the stored ids and the header read from the envelope.
    let info = E2eeInfo.build(appId: record.appId, installationId: record.installationId, header: envelope.header)
    let plaintext: [UInt8]
    do {
      plaintext = try E2eeHpke.open(privateKey: record.sk, enc: envelope.enc, ciphertext: envelope.ciphertext, info: info)
    } catch {
      return .failure(E2eeError(.decryptFailed))
    }

    // Step 7: strict `SealedContent`.
    let content: E2eeSealedContent
    do { content = try E2eeSealedContentReader.read(plaintext) } catch {
      return .failure(E2eeError(.malformedContent))
    }

    // Step 8: staleness. A missing `sealed_at` is 0, which is stale. A reopen skips it (R3-7).
    if !reopen, content.sealedAtUnixSeconds < nowSeconds() - E2eeEnvelope.maxEnvelopeAgeSeconds {
      return .failure(E2eeError(.stale))
    }

    // Written only now, after a whole successful open (F8). `nil` (the lock file cannot be opened) counts as new.
    let duplicate = reopen ? false : !(encSet?.insert(envelope.enc) ?? true)
    return .success(
      E2eeOpened(content: content, enc: envelope.enc, sid: envelope.sid, kid: envelope.kidText, duplicate: duplicate))
  }

  // MARK: Normalise

  /// The key map every caller continues with after an open (CONTRACT E7, E12): the visible map without
  /// `sinch.push.enc`, `fetch` and `kid` (S8), plus `title`, `body` and `imageUrl` when the content has them, plus
  /// `SealedContent.metadata`, plus `sinch.push.dec = "1"` (informational, S7).
  ///
  /// The map is `[String: String]`, the string part of the push only. Callers merge it into the original `userInfo`
  /// (keeping `aps`, `category` and every non-string value) after removing `sinch.push.enc`, `fetch` and `kid` from
  /// that `userInfo`: keys absent from this map are not deleted by the merge itself.
  ///
  /// - An empty `title` or `body` is left out, so the fallback text of that field stays (K34); the same for an
  ///   empty `image_url`.
  /// - A metadata key replaces a visible key of the same name, except `owner`, `sinch.push.message_id`,
  ///   `sinch.push.subscriber_id` and the other keys of `E2eeKeys.notFromContent`, which always come from the
  ///   visible payload (or are ours), and the `sinch.push.env.` prefix (S3, RN's own rule).
  /// - Parameter dropOtpCode: Drops `sinch.push.otp.code` (n4, K4). The notification service extension always does
  ///   (the system persists `userInfo`); every RN path that leaves the OTP branch does too.
  static func normalise(payload: [String: String], opened: E2eeOpened, dropOtpCode: Bool = false) -> [String: String] {
    var map = payload
    for key in [encKey, fetchKey, kidKey, E2eeKeys.fetchReference, E2eeKeys.deliveryGeneration] { map.removeValue(forKey: key) }
    for (key, value) in opened.content.metadata where E2eeKeys.mergeable(key) { map[key] = value }
    if !opened.content.title.isEmpty { map["title"] = opened.content.title }
    if !opened.content.body.isEmpty { map["body"] = opened.content.body }
    if !opened.content.imageUrl.isEmpty { map["imageUrl"] = opened.content.imageUrl }
    map[decKey] = "1"
    if dropOtpCode { map.removeValue(forKey: otpCodeKey) }
    return map
  }
}
