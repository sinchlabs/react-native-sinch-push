//  ReportOutbox.swift — persisted queue of provider-push DELIVERED reports, flushed by JS.
//  Separate from ``ReportTracker``: these go to the push API, not the relay.

import Foundation

/// A lock-protected, persisted queue of provider-push reports.
final class ReportOutbox {
  /// A full outbox drops its oldest entry.
  static let capacity = 500

  /// K6: keys remembered after they were acknowledged and removed (as on Android), so one message gives one
  /// report per type even when two entry points see the same push (`willPresent` and
  /// `didReceiveRemoteNotification` of one foreground push).
  static let handledCapacity = 1000

  private let store: SocketStateStore
  /// Wall-clock milliseconds since the Unix epoch, for `enqueuedAtMs`.
  private let now: () -> Int64
  private let lock = NSLock()
  private var entries: [ReportOutboxEntry] = []
  /// Read lazily so a store written after construction is not overwritten by a stale read.
  private var didLoad = false
  private var handled = SeenSet(limit: ReportOutbox.handledCapacity)

  init(store: SocketStateStore, now: @escaping () -> Int64) {
    self.store = store
    self.now = now
  }

  /// `false` when `(messageId, subscriberId, eventType)` is already queued; the original `enqueuedAtMs` is kept.
  /// The DELIVERED and the type-700 report of one message are two entries.
  @discardableResult
  func enqueue(
    messageId: String, subscriberId: String, eventType: UInt64 = ReportEventType.delivered
  ) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    guard !messageId.isEmpty, !subscriberId.isEmpty, ReportEventType.isReportable(eventType) else {
      return false
    }
    // Queued now, or queued earlier in this process / acknowledged since: a re-enqueue is a no-op.
    guard handled.insert(Self.handledKey(messageId, subscriberId, eventType)) else { return false }
    guard
      !entries.contains(where: {
        $0.messageId == messageId && $0.subscriberId == subscriberId && $0.eventType == eventType
      })
    else { return false }
    if entries.count >= Self.capacity { entries.removeFirst() }
    entries.append(
      ReportOutboxEntry(
        messageId: messageId, subscriberId: subscriberId, enqueuedAtMs: now(), eventType: eventType))
    store.saveReportOutbox(entries)
    return true
  }

  /// Whether this report was queued (and maybe acknowledged and removed since): the app's side of "the DELIVERED of a
  /// message is accounted for" (P9). K6's handled keys cover what was acknowledged.
  func hasHandled(messageId: String, subscriberId: String, eventType: UInt64 = ReportEventType.delivered) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    return handled.contains(Self.handledKey(messageId, subscriberId, eventType))
  }

  /// The queued reports, oldest first.
  func snapshot() -> [ReportOutboxEntry] {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    return entries
  }

  /// Drops the DELIVERED reports with the given ids (the form that predates E2EE).
  func remove(keys: [(messageId: String, subscriberId: String)]) {
    remove(keys: keys.map { ($0.messageId, $0.subscriberId, ReportEventType.delivered) })
  }

  /// Drops the reports with the given keys.
  func remove(keys: [(messageId: String, subscriberId: String, eventType: UInt64)]) {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    guard !keys.isEmpty else { return }
    entries.removeAll { entry in
      keys.contains {
        $0.messageId == entry.messageId && $0.subscriberId == entry.subscriberId
          && $0.eventType == entry.eventType
      }
    }
    store.saveReportOutbox(entries)
  }

  /// Drops every queued report.
  func clear() {
    lock.lock()
    defer { lock.unlock() }
    loadIfNeeded()
    entries.removeAll()
    store.saveReportOutbox(entries)
  }

  private func loadIfNeeded() {
    guard !didLoad else { return }
    didLoad = true
    entries = store.loadReportOutbox()
    if entries.count > Self.capacity {
      entries = Array(entries.suffix(Self.capacity))
    }
    for entry in entries { handled.insert(Self.handledKey(entry.messageId, entry.subscriberId, entry.eventType)) }
  }

  private static func handledKey(_ messageId: String, _ subscriberId: String, _ eventType: UInt64) -> String {
    "\(messageId)\u{1F}\(subscriberId)\u{1F}\(eventType)"
  }
}
