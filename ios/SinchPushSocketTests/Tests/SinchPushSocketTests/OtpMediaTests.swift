import XCTest

@testable import SinchPushSocket

final class OtpMediaTests: XCTestCase {
  func testOnlyAbsoluteHTTPSWithoutCredentialsIsAccepted() {
    XCTAssertNotNil(SinchPushOtpMedia.httpsURL("https://images.example.test/logo.png"))
    for candidate in [
      "http://images.example.test/logo.png", "//images.example.test/logo.png",
      "https:///logo.png", "https://user:secret@images.example.test/logo.png",
      "https://@images.example.test/logo.png", "https://images.example.test:99999/logo.png",
      "https://images.example.test\\logo.png",
      " https://images.example.test/logo.png ",
      "https://images.example.test/" + String(repeating: "a", count: 2048),
    ] {
      XCTAssertNil(SinchPushOtpMedia.httpsURL(candidate))
    }
  }

  func testRedirectPolicyCreatesFreshHTTPSRequestsAndBoundsTheChain() throws {
    let destination = try XCTUnwrap(URL(string: "https://cdn.example.test/logo.png"))
    let redirect = try XCTUnwrap(SinchPushOtpMedia.redirectRequest(to: destination, hops: 2))
    XCTAssertEqual(redirect.url, destination)
    XCTAssertEqual(redirect.httpMethod, "GET")
    XCTAssertNil(redirect.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(redirect.value(forHTTPHeaderField: "Cookie"))
    XCTAssertNil(SinchPushOtpMedia.redirectRequest(to: destination, hops: 3))
    for target in [
      "http://cdn.example.test/logo.png", "https://user:secret@cdn.example.test/logo.png",
      "file:///logo.png",
    ] {
      XCTAssertNil(SinchPushOtpMedia.redirectRequest(to: URL(string: target), hops: 0))
    }
  }

  func testOnlyBoundedRasterDataBecomesALocalURI() throws {
    let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a/csAAAAASUVORK5CYII="
    XCTAssertEqual(
      SinchPushOtpMedia.dataURI(try XCTUnwrap(Data(base64Encoded: pixel))),
      "data:image/png;base64," + pixel
    )
    XCTAssertNil(SinchPushOtpMedia.dataURI(Data("<svg></svg>".utf8)))
    XCTAssertNil(SinchPushOtpMedia.dataURI(Data(repeating: 0, count: SinchPushOtpMedia.maxBytes + 1)))
  }

  func testCancellationStopsOnlyTheMatchingTaskAndSettlesItWithNil() {
    let started = expectation(description: "both requests started")
    started.expectedFulfillmentCount = 2
    let logoStopped = expectation(description: "logo request stopped")
    let imageStopped = expectation(description: "illustration request stopped")
    PendingMediaProtocol.started = { started.fulfill() }
    let imageCanStop = NSLock()
    imageCanStop.lock()
    PendingMediaProtocol.stopped = { url in
      if url.path == "/logo.png" {
        logoStopped.fulfill()
      } else {
        if imageCanStop.try() {
          imageCanStop.unlock()
        } else {
          XCTFail("canceling the logo must not stop the illustration")
        }
        imageStopped.fulfill()
      }
    }
    defer {
      PendingMediaProtocol.started = nil
      PendingMediaProtocol.stopped = nil
    }

    let logoCompleted = expectation(description: "logo completed")
    let imageCompleted = expectation(description: "illustration completed")
    let loader = SinchPushOtpMedia(configuration: {
      let config = URLSessionConfiguration.ephemeral
      config.protocolClasses = [PendingMediaProtocol.self]
      return config
    })
    loader.load("https://media.example.test/logo.png", requestId: "logo") { result in
      XCTAssertNil(result)
      logoCompleted.fulfill()
    }
    loader.load("https://media.example.test/image.png", requestId: "image") { result in
      XCTAssertNil(result)
      imageCompleted.fulfill()
    }
    wait(for: [started], timeout: 2)

    loader.cancel("logo")
    loader.cancel("logo")
    wait(for: [logoStopped, logoCompleted], timeout: 2)

    imageCanStop.unlock()
    loader.cancel("image")
    wait(for: [imageStopped, imageCompleted], timeout: 2)
  }
}

private final class PendingMediaProtocol: URLProtocol, @unchecked Sendable {
  static var started: (() -> Void)?
  static var stopped: ((URL) -> Void)?

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    Self.started?()
  }

  override func stopLoading() {
    if let url = request.url { Self.stopped?(url) }
  }
}
