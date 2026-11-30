import Foundation
import ImageIO

/// Uses its own ephemeral URLSession so host networking, cookies and credentials
/// are never involved. React Native receives only image bytes, never a remote URI.
@objc(SinchPushOtpMedia)
public final class SinchPushOtpMedia: NSObject {
  static let maxBytes = 1_048_576
  private static let timeout: TimeInterval = 5

  private let makeConfiguration: () -> URLSessionConfiguration
  private let lock = NSLock()
  private var tasks: [String: URLSessionDataTask] = [:]

  public override convenience init() {
    self.init(configuration: { .ephemeral })
  }

  init(configuration: @escaping () -> URLSessionConfiguration) {
    makeConfiguration = configuration
    super.init()
  }

  @objc(load:requestId:completion:)
  public func load(_ rawURL: String, requestId: String, completion: @escaping (String?) -> Void) {
    guard let url = Self.httpsURL(rawURL) else {
      completion(nil)
      return
    }
    let config = makeConfiguration()
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = Self.timeout
    config.timeoutIntervalForResource = Self.timeout
    let delegate = LoadDelegate { [weak self] task, result in
      let current = self?.removeTask(requestId, matching: task) != nil
      completion(current ? result : nil)
    }
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    let task = session.dataTask(with: url)
    lock.lock()
    let previous = tasks.updateValue(task, forKey: requestId)
    lock.unlock()
    previous?.cancel()
    task.resume()
    session.finishTasksAndInvalidate()
  }

  @objc(cancel:)
  public func cancel(_ requestId: String) {
    removeTask(requestId)?.cancel()
  }

  private func removeTask(_ requestId: String, matching task: URLSessionTask? = nil) -> URLSessionDataTask? {
    lock.lock()
    defer { lock.unlock() }
    if let task, tasks[requestId] !== task { return nil }
    return tasks.removeValue(forKey: requestId)
  }

  static func httpsURL(_ value: String) -> URL? {
    guard
      value.utf16.count <= 2048,
      value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
      !value.contains("\\"),
      let parts = URLComponents(string: value),
      parts.scheme?.lowercased() == "https",
      let host = parts.host, !host.isEmpty, host.contains(where: { $0 != "." }),
      parts.user == nil, parts.password == nil,
      (parts.port ?? 443) <= 65535
    else { return nil }
    return parts.url
  }

  static func redirectRequest(to url: URL?, hops: Int) -> URLRequest? {
    guard hops < 3, let url = url.flatMap({ httpsURL($0.absoluteString) }) else { return nil }
    // Use a fresh GET. The previous request's headers never travel to another origin.
    return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
  }

  static func dataURI(_ bytes: Data) -> String? {
    guard
      !bytes.isEmpty, bytes.count <= maxBytes,
      let source = CGImageSourceCreateWithData(bytes as CFData, nil),
      let type = CGImageSourceGetType(source) as String?
    else { return nil }
    let mime: String
    switch type {
    case "public.png": mime = "image/png"
    case "public.jpeg": mime = "image/jpeg"
    case "com.compuserve.gif": mime = "image/gif"
    case "org.webmproject.webp": mime = "image/webp"
    default: return nil
    }
    guard
      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
      let width = info[kCGImagePropertyPixelWidth as String] as? Int,
      let height = info[kCGImagePropertyPixelHeight as String] as? Int,
      (1...4096).contains(width), (1...4096).contains(height), width * height <= 4_194_304
    else { return nil }
    return "data:\(mime);base64,\(bytes.base64EncodedString())"
  }
}

private final class LoadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let completion: (URLSessionTask, String?) -> Void
  private var data = Data()
  private var redirects = 0

  init(completion: @escaping (URLSessionTask, String?) -> Void) {
    self.completion = completion
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(SinchPushOtpMedia.redirectRequest(to: request.url, hops: redirects))
    redirects += 1
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let disposition: URLSession.AuthChallengeDisposition =
      challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
      ? .performDefaultHandling : .cancelAuthenticationChallenge
    completionHandler(disposition, nil)
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard
      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
      http.expectedContentLength <= Int64(SinchPushOtpMedia.maxBytes)
    else {
      completionHandler(.cancel)
      return
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
    guard chunk.count <= SinchPushOtpMedia.maxBytes - data.count else {
      dataTask.cancel()
      return
    }
    data.append(chunk)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    completion(task, error == nil ? SinchPushOtpMedia.dataURI(data) : nil)
  }
}
