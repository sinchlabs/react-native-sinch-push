import Foundation
import XCTest

@testable import SinchPushReportCore

/// `GRPCWebSealedMessageFetcher` (P12, H15), ported from the native SDK: a streamed body with a 40 000-byte cap, one
/// ephemeral session per fetch, a cancel that never touches an invalidated session, and the retryable / final split.
final class GRPCWebSealedMessageFetcherTests: XCTestCase {
  private let baseURL = URL(string: "https://push.test")!

  private func frame(envelope: Data, trailer: String = "grpc-status: 0\r\n") -> Data {
    var message = Data([0x0A])
    var rest = UInt64(envelope.count)
    while rest >= 0x80 {
      message.append(UInt8(rest & 0x7F) | 0x80)
      rest >>= 7
    }
    message.append(UInt8(rest))
    message.append(envelope)
    message.append(contentsOf: [0x10, 0x05])  // expires_at_unix_seconds = 5
    var body = Data([0x00])
    withUnsafeBytes(of: UInt32(message.count).bigEndian) { body.append(contentsOf: $0) }
    body.append(message)
    let trailerBytes = Data(trailer.utf8)
    body.append(0x80)
    withUnsafeBytes(of: UInt32(trailerBytes.count).bigEndian) { body.append(contentsOf: $0) }
    body.append(trailerBytes)
    return body
  }

  private func makeFetcher(attempts: Int = 3) -> GRPCWebSealedMessageFetcher {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubSealedMessageProtocol.self]
    return GRPCWebSealedMessageFetcher(
      baseURL: baseURL, configuration: configuration, attemptTimeout: 2, maxAttempts: attempts, totalBudget: 20)
  }

  func testTheRequestIsAGrpcWebPostWithTheTokenAndNoAuthorizationHeader() throws {
    StubSealedMessageProtocol.reset([.init(body: frame(envelope: Data([9, 9, 9])))])

    let envelope = makeFetcher().fetchEnvelope(token: "tok-1")

    XCTAssertEqual(envelope, Data([9, 9, 9]))
    let request = try XCTUnwrap(StubSealedMessageProtocol.requests.first)
    XCTAssertEqual(request.url?.absoluteString, "https://push.test/sinch.push.sdk.v1beta1.SdkService/GetSealedMessage")
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "the one RPC without a Chat JWT")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/grpc-web+proto")
    XCTAssertEqual(StubSealedMessageProtocol.bodies.first, GRPCWebGetSealedMessage.body(token: "tok-1"))
  }

  func testBearerTokenIsNeverDispatchedOverHttp() {
    StubSealedMessageProtocol.reset([])
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubSealedMessageProtocol.self]
    let fetcher = GRPCWebSealedMessageFetcher(baseURL: URL(string: "http://push.test")!, configuration: configuration)
    XCTAssertEqual(fetcher.fetchOutcome(token: "bearer"), .terminal)
    XCTAssertTrue(StubSealedMessageProtocol.requests.isEmpty)
  }

  func testRedirectDoesNotReceiveBearerToken() {
    StubSealedMessageProtocol.reset([.init(status: 307, headers: ["Location": "https://other.test/replayed"])])
    XCTAssertEqual(makeFetcher().fetchOutcome(token: "bearer"), .terminal)
    XCTAssertEqual(StubSealedMessageProtocol.requests.map { $0.url?.host }, ["push.test"])
  }

  func testTheBodyIsOneUncompressedFrameOfFieldOne() {
    XCTAssertEqual(
      GRPCWebGetSealedMessage.body(token: "tok-1"),
      Data([0x00, 0x00, 0x00, 0x00, 0x07, 0x0A, 0x05]) + Data("tok-1".utf8))
  }

  /// H15: NOT_FOUND and every other gRPC code that is not 4, 8, 14 is final.
  func testNotFoundAndOtherFinalCodesAreNotRetried() {
    for status in [5, 2, 13, 7, 3, 16] {
      StubSealedMessageProtocol.reset([
        .init(headers: ["grpc-status": "\(status)"]), .init(body: frame(envelope: Data([1]))),
      ])
      XCTAssertEqual(makeFetcher().fetchOutcome(token: "t"), .terminal, "status \(status)")
      XCTAssertEqual(StubSealedMessageProtocol.requests.count, 1, "status \(status)")
    }
  }

  /// H15 (amended): a 429 is a rate limit, like gRPC 8; every other 4xx is final.
  func testAnHttpRateLimitIsRetriedAndOtherClientErrorsAreFinal() {
    StubSealedMessageProtocol.reset([.init(status: 429), .init(body: frame(envelope: Data([2])))])
    XCTAssertEqual(makeFetcher().fetchEnvelope(token: "t"), Data([2]))
    XCTAssertEqual(StubSealedMessageProtocol.requests.count, 2)

    for status in [400, 401, 403, 404] {
      StubSealedMessageProtocol.reset([.init(status: status), .init(body: frame(envelope: Data([2])))])
      XCTAssertEqual(makeFetcher().fetchOutcome(token: "t"), .terminal, "HTTP \(status)")
      XCTAssertEqual(StubSealedMessageProtocol.requests.count, 1)
    }
  }

  /// H15: DEADLINE_EXCEEDED (4), RESOURCE_EXHAUSTED (8) and UNAVAILABLE (14) are retryable.
  func testARateLimitDeadlineOrUnavailableIsRetried() {
    for status in [4, 8, 14] {
      StubSealedMessageProtocol.reset([
        .init(headers: ["grpc-status": "\(status)"]), .init(body: frame(envelope: Data([1]))),
      ])
      XCTAssertEqual(makeFetcher().fetchEnvelope(token: "t"), Data([1]), "status \(status)")
      XCTAssertEqual(StubSealedMessageProtocol.requests.count, 2, "status \(status)")
    }
  }

  func testATransportErrorIsRetriedUpToThreeAttempts() {
    StubSealedMessageProtocol.reset([
      .init(error: URLError(.timedOut)), .init(status: 503), .init(body: frame(envelope: Data([7]))),
    ])
    XCTAssertEqual(makeFetcher().fetchEnvelope(token: "t"), Data([7]))
    XCTAssertEqual(StubSealedMessageProtocol.requests.count, 3)

    StubSealedMessageProtocol.reset([
      .init(error: URLError(.timedOut)), .init(error: URLError(.timedOut)), .init(error: URLError(.timedOut)),
      .init(body: frame(envelope: Data([7]))),
    ])
    XCTAssertNil(makeFetcher().fetchEnvelope(token: "t"))
    XCTAssertEqual(StubSealedMessageProtocol.requests.count, 3, "never a fourth attempt")
  }

  func testAMalformedAnswerIsRetryable() {
    // A 200 with no `grpc-status` at all (a captive portal, a proxy page) is not an answer.
    StubSealedMessageProtocol.reset([.init(body: Data("<html>".utf8)), .init(body: Data("<html>".utf8)), .init(body: Data("<html>".utf8))])
    XCTAssertEqual(makeFetcher().fetchOutcome(token: "t"), .retryable)
  }

  func testAnEmptyOrOversizedAnswerIsRefused() {
    StubSealedMessageProtocol.reset([.init(body: frame(envelope: Data()))])
    XCTAssertNil(makeFetcher().fetchEnvelope(token: "t"))

    StubSealedMessageProtocol.reset([.init(body: frame(envelope: Data(count: 45_000)))])
    XCTAssertNil(makeFetcher().fetchEnvelope(token: "t"))
  }

  func testAnAnnouncedOversizedBodyIsRefusedAtTheHeadersAndIsTerminal() {
    StubSealedMessageProtocol.reset([
      .init(headers: ["Content-Length": "1000000"], body: Data(count: 100)), .init(body: frame(envelope: Data([1]))),
    ])
    XCTAssertEqual(makeFetcher().fetchOutcome(token: "t"), .terminal)
    XCTAssertEqual(StubSealedMessageProtocol.requests.count, 1, "terminal: no second attempt")
  }

  func testABodyThatGrowsPastTheCapWhileStreamingIsCancelled() {
    StubSealedMessageProtocol.reset([
      .init(body: Data(count: 30_000), chunks: Array(repeating: Data(count: 10_000), count: 5))
    ])
    XCTAssertEqual(makeFetcher().fetchOutcome(token: "t"), .terminal)
  }

  func testTheOutcomeTellsTerminalFromRetryable() {
    StubSealedMessageProtocol.reset([.init(headers: ["grpc-status": "5"])])
    XCTAssertEqual(makeFetcher().fetchOutcome(token: "t"), .terminal, "NOT_FOUND")
    StubSealedMessageProtocol.reset([.init(status: 503), .init(status: 503), .init(status: 503)])
    XCTAssertEqual(makeFetcher().fetchOutcome(token: "t"), .retryable, "three 5xx")
    StubSealedMessageProtocol.reset([.init(body: frame(envelope: Data([4])))])
    XCTAssertEqual(makeFetcher().fetchOutcome(token: "t"), .envelope(Data([4])))
  }

  func testAnAttemptThatNeverAnswersIsCancelledAfterTheWaitTimesOut() {
    StubSealedMessageProtocol.reset([.init(hangs: true)])
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubSealedMessageProtocol.self]
    let fetcher = GRPCWebSealedMessageFetcher(
      baseURL: baseURL, configuration: configuration, attemptTimeout: 0.2, maxAttempts: 1, totalBudget: 20)

    XCTAssertEqual(fetcher.fetchOutcome(token: "t"), .retryable)
    let deadline = Date().addingTimeInterval(3)
    while StubSealedMessageProtocol.stops < 1, Date() < deadline { usleep(10_000) }
    XCTAssertGreaterThanOrEqual(
      StubSealedMessageProtocol.stops, 1, "R13: the request is ended (timed out or cancelled), not left running")
  }

  func testAFetcherCancelledBeforeTheFetchAnswersNilWithoutARequest() {
    StubSealedMessageProtocol.reset([.init(body: frame(envelope: Data([1])))])
    let fetcher = makeFetcher()
    fetcher.cancel()
    XCTAssertNil(fetcher.fetchEnvelope(token: "t"))
    XCTAssertTrue(StubSealedMessageProtocol.requests.isEmpty)
  }

  func testACancelDuringTheFirstAttemptEndsTheFetchWithoutALaterAttempt() {
    StubSealedMessageProtocol.reset([.init(status: 503), .init(body: frame(envelope: Data([1])))])
    let fetcher = makeFetcher()
    StubSealedMessageProtocol.onStart = { fetcher.cancel() }
    defer { StubSealedMessageProtocol.onStart = nil }

    XCTAssertEqual(fetcher.fetchOutcome(token: "t"), .retryable)
    XCTAssertEqual(StubSealedMessageProtocol.requests.count, 1, "no attempt after the cancel")
  }

  /// R5: a `cancel()` that lands between two attempts must not create the next task on an invalidated session, which
  /// raises an `NSGenericException`. The cancel comes at every point of a fetch that has three retryable attempts.
  func testACancelAtAnyPointBetweenAttemptsNeverTouchesAnInvalidatedSession() {
    for delay in stride(from: 0, to: 4_000, by: 40) {
      StubSealedMessageProtocol.reset([.init(status: 503), .init(status: 503), .init(status: 503)])
      let fetcher = makeFetcher()
      let canceller = Thread {
        usleep(UInt32(delay))
        fetcher.cancel()
      }
      canceller.start()

      let outcome = fetcher.fetchOutcome(token: "t")

      XCTAssertEqual(outcome, .retryable, "delay \(delay) us")
    }
    // Let a cancelled task's late start settle, so it does not count into the next test's requests.
    usleep(200_000)
    StubSealedMessageProtocol.reset([])
  }

  func testTheJsonRpcExampleOfTheVectorFileDecodesThroughTheSameParser() throws {
    let rpc = E2eeVectors.object("rpc_examples")
    let example = try XCTUnwrap(rpc["get_sealed_message"] as? [String: Any])
    let request = try XCTUnwrap(example["request"] as? [String: Any])
    let response = try XCTUnwrap(example["response"] as? [String: Any])
    let envelope = try XCTUnwrap(Data(base64Encoded: response.str("envelope")))
    let token = request.str("fetch_token")
    StubSealedMessageProtocol.reset([.init(body: frame(envelope: envelope))])
    XCTAssertEqual(makeFetcher().fetchEnvelope(token: token), envelope)
    XCTAssertEqual(StubSealedMessageProtocol.bodies.first, GRPCWebGetSealedMessage.body(token: token))
  }
}
