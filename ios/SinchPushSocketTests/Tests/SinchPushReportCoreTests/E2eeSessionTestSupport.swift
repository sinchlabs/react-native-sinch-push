import CryptoKit
import Foundation
import UserNotifications
import XCTest

@testable import SinchPushReportCore

// Doubles and a fixture for the ported native flow: the extension session, the fetcher, the stores and `E2eeApp`.
// Ported from the native SDK's `E2eeNotificationExtensionTests` / `E2eeAppTestSupport`; the keys are RN's key store
// (registered the way the bridge does), the sealing is `TestSealer`.

/// A cancellable fetcher double: answers with fixed bytes, or blocks until released.
final class FakeCancellableFetcher: CancellableSealedMessageFetcher {
  private let lock = NSLock()
  private let response: Data?
  private(set) var tokens: [String] = []
  private(set) var cancelled = false
  private let gate: DispatchSemaphore?

  init(returning response: Data?, gated: Bool = false) {
    self.response = response
    gate = gated ? DispatchSemaphore(value: 0) : nil
  }

  func release() { gate?.signal() }

  func fetchEnvelope(token: String) -> Data? {
    lock.e2eeLocked { tokens.append(token) }
    gate?.wait()
    return lock.e2eeLocked { cancelled ? nil : response }
  }

  func cancel() {
    lock.e2eeLocked { cancelled = true }
    gate?.signal()
  }
}

/// Counts content-handler calls and keeps what they got.
final class HandlerRecorder {
  private let lock = NSLock()
  private var _contents: [UNNotificationContent] = []
  var contents: [UNNotificationContent] { lock.e2eeLocked { _contents } }
  var handler: (UNNotificationContent) -> Void { { [self] in record($0) } }
  private func record(_ content: UNNotificationContent) { lock.e2eeLocked { _contents.append(content) } }
}

/// Keeps the session's work without running it: the open is "in progress" forever.
final class HeldWork {
  private let lock = NSLock()
  private var works: [() -> Void] = []
  func hold(_ work: @escaping () -> Void) { lock.e2eeLocked { works.append(work) } }
  func runAll() { lock.e2eeLocked { works }.forEach { $0() } }
}

final class LogBox {
  private let lock = NSLock()
  private var _lines: [String] = []
  var lines: [String] { lock.e2eeLocked { _lines } }
  func add(_ line: String) { lock.e2eeLocked { _lines.append(line) } }
}

/// The hard-stop timers a session scheduled; the test fires them.
final class HardStopRecorder {
  private let lock = NSLock()
  private var works: [() -> Void] = []

  func schedule(_ work: @escaping () -> Void) -> (() -> Void) {
    lock.e2eeLocked { works.append(work) }
    return {}
  }

  func fire() {
    lock.e2eeLocked { works }.forEach { $0() }
  }
}

/// Runs the session's work on another thread, so the test can race `timeWillExpire` against it.
final class BlockingRunner {
  private let started: XCTestExpectation
  private let group = DispatchGroup()

  init(started: XCTestExpectation) { self.started = started }

  func run(_ work: @escaping () -> Void) {
    group.enter()
    let started = started
    DispatchQueue.global().async { [group] in
      started.fulfill()
      work()
      group.leave()
    }
  }

  func waitUntilDone() { _ = group.wait(timeout: .now() + 5) }
}

/// Runs the E2EE fetch executor's work inline, or holds it for the test.
final class InlineExecutor: E2eeFetchExecuting {
  private let lock = NSLock()
  private var held: [() -> Void] = []
  var holds = false

  func submit(_ work: @escaping () -> Void) {
    if lock.e2eeLocked({ holds }) {
      lock.e2eeLocked { held.append(work) }
    } else {
      work()
    }
  }

  func runHeld() {
    let works = lock.e2eeLocked { () -> [() -> Void] in
      defer { held = [] }
      return held
    }
    works.forEach { $0() }
  }
}

/// A fixed key for the retry file.
final class FixedSecretKey: E2eeSecretKeyProviding {
  private var current: SymmetricKey? = SymmetricKey(data: Data(repeating: 7, count: 32))
  private(set) var deletes = 0
  func key() -> SymmetricKey? { current }
  func delete() {
    deletes += 1
    current = nil
  }
  /// Before the first unlock: no key can be read.
  func makeUnavailable() { current = nil }
}

/// A fetcher double for the app: answers per token, counts the calls, and can block.
final class ScriptedFetcher: SealedMessageFetcher {
  private let lock = NSLock()
  private var scripted: [String: [SealedFetchOutcome]] = [:]
  private(set) var tokens: [String] = []
  var defaultOutcome: SealedFetchOutcome = .retryable
  var onFetch: (String) -> Void = { _ in }

  func script(_ token: String, _ outcomes: SealedFetchOutcome...) { lock.e2eeLocked { scripted[token] = outcomes } }

  func fetchEnvelope(token: String) -> Data? {
    if case .envelope(let bytes) = fetchOutcome(token: token) { return bytes }
    return nil
  }

  func fetchOutcome(token: String) -> SealedFetchOutcome {
    onFetch(token)
    return lock.e2eeLocked {
      tokens.append(token)
      guard var queue = scripted[token], !queue.isEmpty else { return defaultOutcome }
      let next = queue.removeFirst()
      scripted[token] = queue.isEmpty ? [next] : queue
      return next
    }
  }
}

/// A key registered the way the bridge does, and the sealing that goes with it.
@available(iOS 17.0, macOS 14.0, *)
final class E2eeSealFixture {
  let appId = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
  let installationId = "8f1a2b3c-4d5e-6f70-8192-a3b4c5d6e7f8"
  var now: Int64 = 1_790_000_000
  let directory: URL
  let container: ReportContainer
  let publicKey: [UInt8]
  let kid: String
  private var privateKeys = 0

  init(directory: URL, keySeed: Int = 1) throws {
    self.directory = directory
    container = ReportContainer(appGroup: "group.test", directory: directory)
    var counter = keySeed
    let store = E2eeKeyStore(
      directory: directory, nowSeconds: { 1_790_000_000 }, installationId: { "8f1a2b3c-4d5e-6f70-8192-a3b4c5d6e7f8" },
      capable: { true },
      generatePrivateKey: {
        counter += 1
        return (0..<32).map { UInt8(($0 + counter * 7) % 251 + 1) }
      })
    store.bindIdentity(appId: "01ARZ3NDEKTSV4RRFFQ69G5FAV", userId: "user-1")
    guard case .key(let pk, let kid, _) = store.getKey(appId: "01ARZ3NDEKTSV4RRFFQ69G5FAV") else {
      throw XCTSkip("no key was offered")
    }
    store.confirmKey(kid)
    publicKey = pk
    self.kid = kid
    XCTAssertTrue(
      SharedReportSessionStore(directory: directory).save(
        SharedReportSession(accessToken: "jwt", reportBaseURL: "https://push.test")))
  }

  func seal(
    title: String = "Sealed", body: String = "Secret body", metadata: [String: String] = [:], sid: String = "sid-1",
    sealedAt: Int64? = nil
  ) throws -> String {
    try TestSealer.seal(
      publicKey: publicKey, appId: appId, installationId: installationId, sid: sid,
      plaintext: Proto.content(title: title, body: body, metadata: metadata, sealedAt: sealedAt ?? now))
  }

  /// The binary envelope a fetch returns for `text`.
  func envelope(_ text: String) -> Data { Data(E2eeBase64Url.decode(text)!) }

  func visible(_ extra: [String: String] = [:], messageId: String = "m-1") -> [String: String] {
    [E2eeKeys.owner: "sinch", E2eeKeys.messageId: messageId, E2eeKeys.subscriberId: "s-1"].merging(extra) { $1 }
  }

  func inline(
    title: String = "Sealed", body: String = "Secret body", metadata: [String: String] = [:], messageId: String = "m-1"
  ) throws -> [String: String] {
    visible([E2eeKeys.enc: try seal(title: title, body: body, metadata: metadata)], messageId: messageId)
  }

  func hint(token: String = "tok-1", sid: String = "sid-1", messageId: String = "m-1") -> [String: String] {
    visible([E2eeKeys.fetch: token, E2eeKeys.sid: sid], messageId: messageId)
  }
}

/// A `URLProtocol` that answers every request with what the test sets.
final class StubSealedMessageProtocol: URLProtocol {
  struct Answer {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    var error: Error?
    /// Sent as separate chunks after `body`: a body that grows while it streams.
    var chunks: [Data] = []
    /// Never answers: the request stays open until it is cancelled.
    var hangs = false
  }

  private static let lock = NSLock()
  private static var _stops = 0
  private static var answers: [Answer] = []
  private static var _requests: [URLRequest] = []
  private static var _bodies: [Data] = []
  private static var _onStart: (() -> Void)?

  static func reset(_ answers: [Answer]) {
    lock.e2eeLocked {
      self.answers = answers
      _stops = 0
      _requests = []
      _bodies = []
      _onStart = nil
    }
  }

  /// Runs when a request starts loading, before it is answered: a test acts in the middle of an attempt.
  static var onStart: (() -> Void)? {
    get { lock.e2eeLocked { _onStart } }
    set { lock.e2eeLocked { _onStart = newValue } }
  }

  /// How many loads ended early or were cancelled.
  static var stops: Int { lock.e2eeLocked { _stops } }
  static var requests: [URLRequest] { lock.e2eeLocked { _requests } }
  static var bodies: [Data] { lock.e2eeLocked { _bodies } }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let body = Self.readBody(request)
    let answer = Self.lock.e2eeLocked { () -> Answer in
      Self._requests.append(request)
      Self._bodies.append(body)
      return Self.answers.isEmpty ? Answer(error: URLError(.notConnectedToInternet)) : Self.answers.removeFirst()
    }
    Self.onStart?()
    if let error = answer.error {
      client?.urlProtocol(self, didFailWithError: error)
      return
    }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: answer.status, httpVersion: "HTTP/2", headerFields: answer.headers)!
    if (300..<400).contains(answer.status),
      let location = answer.headers["Location"], let destination = URL(string: location) {
      var redirected = request
      redirected.url = destination
      client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if answer.hangs { return }
    client?.urlProtocol(self, didLoad: answer.body)
    for chunk in answer.chunks { client?.urlProtocol(self, didLoad: chunk) }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {
    Self.lock.e2eeLocked { Self._stops += 1 }
  }

  private static func readBody(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count <= 0 { break }
      data.append(buffer, count: count)
    }
    return data
  }
}
