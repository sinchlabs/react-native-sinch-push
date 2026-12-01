//  ReportContainer.swift — where the E2EE files live, as the native SDK's `ReportContainer` sees it.
//
//  Ported from the native SDK (`SinchChatSDKNotificationExtension/ReportContainer.swift`) so the E2EE stores
//  (`EncSet`, `SharedSeenStore`, `PendingE2eeFailureStore`, `FetchedEnvelopeStore`, `E2eeFetchRetry`) are
//  the same code on both SDKs. RN-specific: the directory is resolved by `ReportDirectory` /
//  `ReportCenter.e2eeDirectory()` (the App Group's `sinch-push` directory, or the app's own), so this
//  type receives it instead of an App Group id, and the report credentials are not part of it
//  (`SharedReportSessionStore` owns those here).

import Foundation

final class ReportContainer {
  private let url: URL?
  /// Whether the files are in the App Group, so that the extension can see them.
  let isShared: Bool

  /// - Parameters:
  ///   - directory: the directory of the E2EE files, already created. `nil`: nothing is stored.
  ///   - isShared: `true` when it is the App Group's.
  init(directory: URL?, isShared: Bool) {
    url = directory
    self.isShared = isShared && directory != nil
  }

  /// The native shape, for tests: an App Group id and a directory standing for its container.
  convenience init(appGroup: String?, directory: URL?) {
    self.init(directory: directory, isShared: appGroup != nil)
  }

  /// The App Group's directory when `appGroup` is reachable (the extension's container).
  static func shared(appGroup: String) -> ReportContainer {
    let directory = ReportDirectory.shared(appGroup: appGroup)
    return ReportContainer(directory: directory, isShared: directory != nil)
  }

  var directory: URL? { url }

  /// How long `withFileLock` waits for a lock another process holds: 20 attempts, 10 ms apart.
  private static let lockAttempts = 20
  private static let lockRetryDelayMicroseconds: UInt32 = 10_000

  /// Runs `body` holding a lock on a file of the container, so the app and the extension do not interleave.
  ///
  /// The wait for the lock is short and bounded: a process suspended while it holds a lock on a file in the shared
  /// container would be killed by the system (0xdead10cc), and must not block another process forever. When the
  /// lock stays taken, `body` runs without it.
  func withFileLock<T>(named name: String, _ body: () -> T) -> T {
    guard let lockURL = url?.appendingPathComponent(name) else { return body() }
    let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
    guard descriptor >= 0 else { return body() }
    var locked = false
    for attempt in 0..<Self.lockAttempts {
      if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
        locked = true
        break
      }
      if attempt < Self.lockAttempts - 1 { usleep(Self.lockRetryDelayMicroseconds) }
    }
    defer {
      if locked { flock(descriptor, LOCK_UN) }
      close(descriptor)
    }
    return body()
  }

  /// Writes `data` atomically, readable after the first unlock so that a background wake can read it. The file is
  /// excluded from backup after every write (an atomic write replaces the file, and the flag with it).
  /// - Returns: Whether the data was written.
  @discardableResult
  func write(_ data: Data, to url: URL) -> Bool {
    let written: Bool
    do {
      try e2eeWriteProtected(data, to: url)
      written = true
    } catch {
      written = false
    }
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    var target = url
    try? target.setResourceValues(excluded)
    return written
  }
}

extension NSLock {
  /// `NSLock.withLock` is iOS 16+ in the SDK; the pods declare iOS 13.
  func e2eeLocked<T>(_ body: () throws -> T) rethrows -> T {
    lock()
    defer { unlock() }
    return try body()
  }
}

/// State behind one lock, readable and writable from any thread. The native SDK uses `OSAllocatedUnfairLock`
/// (iOS 16+); the pods declare iOS 13.
final class E2eeLockedState<State> {
  private let lock = NSLock()
  private var state: State

  init(_ initial: State) { state = initial }

  func withLock<T>(_ body: (inout State) -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body(&state)
  }
}
