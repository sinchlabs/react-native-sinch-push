//  E2eeDeliveredSweeper.swift — the foreground half of the mode without a notification service extension (H19).
//
//  Ported from the native SDK's `E2eeDeliveredSweeper` (`SinchChatSDK/E2ee/E2eeDeliveredSweeper.swift`). What stays RN's,
//  because the packaging is RN's:
//   - plain types at the seam (`E2eeDeliveredEntry`, `E2eeSweepReplacement`): this file is Foundation only (it is compiled
//     into the extension pod too and does nothing there), and the notification centre, the cross-channel decider and the
//     local post are RN glue (`SinchPushReports/SocketE2eeAdapter.swift`);
//   - completion handlers on one serial queue instead of async/await and `@MainActor`: the pod still targets iOS 13 (D15).
//
//  Without an extension a sealed push reaches the notification centre with its fallback text, and the envelope (or the
//  fetch token) stays in its `userInfo`. When the app comes to the foreground, and at launch, this opens every such
//  notification and replaces it, silently and under its own request identifier, with the decrypted content: the same
//  local request the fetch of a hint posts, which `willPresent` answers with the list only, so the replacement never shows
//  a second banner and never emits a second JS `message`. Category and thread stay.
//
//  - What it does not do: route the content to JS (the user has not opened anything; a tap does that), or touch a
//    notification that is not a sealed Sinch push.
//  - What the user sees: the lock screen and the banner show the fallback text until the app next opens. After that the
//    notification centre, the lock screen included, shows the real text (unless the user chose "Show Previews: When
//    Unlocked" or "Never" in the system settings). A replaced entry carries the time of the replacement.
//  - Order (CONTRACT M8): the decider reports DELIVERED first, then the open; a failure leaves the fallback text and is
//    reported once per message id by the ledger the other paths share. Oldest delivered first.
//  - H12: a decrypted copy replaces the entry even when its `enc` is in the shared set (another path routed it already, as a
//    background wake does). A silent update of the one entry is not the second banner H12 forbids.
//  - One listing of the notification centre opens the batch and one more closes it (what the user dismissed meanwhile is not
//    brought back, I5). The opens run off the main thread and the hints are fetched three at a time.
//  - What it leaves alone, before DELIVERED or any open: an entry addressed to another subscriber, one sealed to a key the
//    device does not hold, and one that failed for good already (a definitive failure, no retry waiting). A failure that
//    may pass (`no_key` from a key file not readable yet, a fetch that may succeed later) is looked at again; nothing is
//    swept at all while the protected data is unavailable (R6).
//  - The identity epoch is read at the start and after every wait: a logout or a user switch retires the rest.

import Foundation

/// A notification in the notification centre, as far as the sweep needs to know it.
struct E2eeDeliveredEntry {
  var identifier: String
  var userInfo: [AnyHashable: Any]
  var categoryIdentifier: String = ""
  var threadIdentifier: String = ""
  /// When the system delivered it; the time of the replacement for an entry that was replaced. `nil` when unknown.
  var date: Date?
  /// The relay's own local notification, or a replacement the SDK posted: never a sealed APNs push, never swept.
  var isOwnLocalPost: Bool = false
}

/// The notification centre, as the sweep sees it. The answer of `allDelivered` may arrive on any queue.
protocol E2eeDeliveredNotificationCentre: AnyObject {
  func allDelivered(completion: @escaping ([E2eeDeliveredEntry]) -> Void)
  /// Takes the notifications with these request identifiers out of the notification centre.
  func removeDelivered(identifiers: [String])
}

/// The decrypted content of a delivered notification, ready to be posted under the identifier of its fallback.
struct E2eeSweepReplacement {
  /// The request identifier of the notification it replaces (a system UUID, or the message id with `apns-collapse-id`).
  var identifier: String
  var messageId: String
  var categoryIdentifier: String
  var threadIdentifier: String
  /// The `userInfo` of the notification it replaces.
  var userInfo: [AnyHashable: Any]
  var copy: E2eeCopy
}

final class E2eeDeliveredSweeper {
  /// Hints fetched at the same time.
  static let fetchConcurrency = 3

  private let app: E2eeApp
  private let centre: () -> E2eeDeliveredNotificationCentre
  private let decide: (_ userInfo: [AnyHashable: Any], _ requestIdentifier: String) -> Bool
  private let routeOtp: (_ metadata: [String: String]) -> Bool
  private let currentSubscriberId: () -> String?
  private let post: (E2eeSweepReplacement) -> Void
  private let isProtectedDataAvailable: () -> Bool
  private let queue: DispatchQueue
  private let stateLock = NSLock()
  private var running = false

  /// - Parameters:
  ///   - centre: The notification centre. Made on first use, so a test that never sweeps does not touch it.
  ///   - decide: The cross-channel decider: it reports DELIVERED for a message nobody saw yet, and answers `false` for a
  ///     copy of a message another channel delivered (the one with the real text is that channel's).
  ///   - routeOtp: Hands an opened OTP push to the OTP path; `true` when it was one (it is then never rewritten).
  ///   - currentSubscriberId: The subscriber of the current identity; `nil` when it is not known (RN: JS owns the
  ///     identity, native has no subscriber id, so the kid check alone filters).
  ///   - post: Posts the silent replacement (a local notification request, `passive`, marked as swept).
  ///   - isProtectedDataAvailable: `false` while the device has not been unlocked since boot: the key file cannot be read
  ///     then, so every open would fail as `no_key` (R6). Nothing is swept; the next foreground does it.
  ///   - queue: Where the sweep runs. Never the main queue: the opens read files and run HPKE.
  init(
    app: E2eeApp,
    centre: @escaping () -> E2eeDeliveredNotificationCentre,
    decide: @escaping (_ userInfo: [AnyHashable: Any], _ requestIdentifier: String) -> Bool,
    routeOtp: @escaping (_ metadata: [String: String]) -> Bool,
    currentSubscriberId: @escaping () -> String? = { nil },
    post: @escaping (E2eeSweepReplacement) -> Void,
    isProtectedDataAvailable: @escaping () -> Bool,
    queue: DispatchQueue = DispatchQueue(label: "com.sinch.push.e2ee.sweep", qos: .userInitiated)
  ) {
    self.app = app
    self.centre = centre
    self.decide = decide
    self.routeOtp = routeOtp
    self.currentSubscriberId = currentSubscriberId
    self.post = post
    self.isProtectedDataAvailable = isProtectedDataAvailable
    self.queue = queue
  }

  /// Starts one sweep unless one runs. Only the mode without an extension sweeps: with the extension, the banner already
  /// shows the opened text. Nothing is swept while the protected data is unavailable (R6). `completion` runs when the sweep
  /// ends, or at once when none started.
  func sweep(completion: (() -> Void)? = nil) {
    guard isProtectedDataAvailable() else {
      completion?()
      return
    }
    let started = stateLock.e2eeLocked { () -> Bool in
      guard !running else { return false }
      running = true
      return true
    }
    guard started else {
      completion?()
      return
    }
    queue.async { [self] in
      if app.mode() == .appOnly { run() }
      stateLock.e2eeLocked { running = false }
      completion?()
    }
  }

  // MARK: One sweep

  /// One notification the sweep is to look at: the entry and the message id it is known by.
  private struct Candidate {
    var notification: E2eeDeliveredEntry
    var messageId: String
  }

  /// An opened push, ready to replace its entry.
  private struct Ready {
    var candidate: Candidate
    var copy: E2eeCopy
  }

  private func run() {
    let epoch = app.identityEpoch
    guard let generation = app.deliveryGeneration else { return }
    let centre = self.centre()
    let delivered = listAll(centre)
    guard app.identityEpoch == epoch else { return }

    // Oldest delivered first (a replaced entry shows the time of its replacement).
    let sealed = delivered.enumerated()
      .filter { isSealedSinchPush($0.element) }
      .sorted { lhs, rhs in
        let left = lhs.element.date ?? .distantPast, right = rhs.element.date ?? .distantPast
        return left == right ? lhs.offset < rhs.offset : left < right
      }
      .map { entry in
        Candidate(
          notification: entry.element,
          messageId: Self.messageId(of: entry.element) ?? entry.element.identifier)
      }
    guard !sealed.isEmpty else { return }

    // Before DELIVERED and before any open: not this user's, not a key we hold, already over (R6, R7).
    let eligible = eligibleCandidates(sealed, subscriber: currentSubscriberId())
    guard app.identityEpoch == epoch, !eligible.isEmpty else { return }

    // DELIVERED first, from the visible keys (M8). A message another channel delivered already is that channel's: its
    // copy is the one with the real text, so the fallback goes (R13).
    var survivors: [Candidate] = []
    var superseded: [String] = []
    for candidate in eligible {
      if decide(E2eeApp.stripped(candidate.notification.userInfo), candidate.notification.identifier) {
        survivors.append(candidate)
      } else {
        superseded.append(candidate.notification.identifier)
      }
    }
    if !superseded.isEmpty { centre.removeDelivered(identifiers: superseded) }
    guard !survivors.isEmpty else { return }

    // The opens of inline envelopes (HPKE).
    var ready: [Int: Ready] = [:]
    var hints: [(index: Int, candidate: Candidate)] = []
    for (index, candidate) in survivors.enumerated() {
      let info = candidate.notification.userInfo
      switch app.prepare(info, generation: generation) {
      case .plain:
        continue
      case .opened(_, _, let opened):
        ready[index] = Ready(
          candidate: candidate, copy: E2eeApp.copy(metadata: E2eeApp.stringPayload(info), opened: opened))
      case .failed:
        // The fallback stays; the ledger reports the failure once per message id, after the DELIVERED above.
        app.commitDelivery(generation: generation) { app.reportFailure(userInfo: info) }
      case .hint:
        hints.append((index, candidate))
      }
    }
    guard app.identityEpoch == epoch else { return }

    // Hints are fetched on the fetch executor, a few at a time (B1). `fetchHint` reports a failure itself and queues it.
    var fetchedIds: [String] = []
    if !hints.isEmpty {
      let fetched = fetchHints(hints.map { ($0.index, E2eeApp.stringPayload($0.candidate.notification.userInfo)) },
                               generation: generation)
      guard app.identityEpoch == epoch else { return }
      for (index, candidate) in hints {
        guard let result = fetched[index] else { continue }
        switch result {
        case .opened(let copy, _, _):
          ready[index] = Ready(candidate: candidate, copy: copy)
          fetchedIds.append(candidate.messageId)
        case .failed:
          continue
        case .cancelled:
          return
        }
      }
    }

    // In the order of the notification centre; the OTP branch only after the decrypt (K11): its screen is the UI, and a
    // code never stays in the notification centre. The delivered fallback of one is removed, so it is not hinted again
    // at every foreground (R11).
    var postable: [Ready] = []
    var handedToOtp: [String] = []
    for index in ready.keys.sorted() {
      guard let entry = ready[index] else { continue }
      var handled = false
      guard app.commitDelivery(generation: generation, { handled = routeOtp(entry.copy.metadata) }) else { return }
      if handled {
        handedToOtp.append(entry.candidate.notification.identifier)
      } else {
        postable.append(entry)
      }
    }
    if !handedToOtp.isEmpty { centre.removeDelivered(identifiers: handedToOtp) }

    // The hints that opened are done: their retry entry goes (R4). The retry file is sealed.
    for id in fetchedIds { app.hintFetchedBySweep(messageId: id, generation: generation) }
    guard app.identityEpoch == epoch, !postable.isEmpty else { return }

    // An entry may have been dismissed, or tapped (the system removes it), while the opens ran (I5): one listing for the
    // whole batch.
    let stillThere = Set(listAll(centre).map(\.identifier))
    guard app.identityEpoch == epoch else { return }
    for entry in postable where stillThere.contains(entry.candidate.notification.identifier) {
      var copy = entry.copy
      copy.metadata[E2eeKeys.deliveryGeneration] = generation
      app.commitDelivery(generation: generation) {
        post(
          E2eeSweepReplacement(
            identifier: entry.candidate.notification.identifier, messageId: entry.candidate.messageId,
            categoryIdentifier: entry.candidate.notification.categoryIdentifier,
            threadIdentifier: entry.candidate.notification.threadIdentifier,
            userInfo: entry.candidate.notification.userInfo, copy: copy))
      }
    }
  }

  private func isSealedSinchPush(_ notification: E2eeDeliveredEntry) -> Bool {
    guard !notification.isOwnLocalPost else { return false }
    return E2eeApp.isSealedApns(E2eeApp.stringPayload(notification.userInfo))
  }

  /// The message id a notification is known by: `sinch.push.message_id`, else its request identifier when that is not a
  /// system UUID (the `apns-collapse-id`), and only for a push that is recognisably Sinch's. `nil` otherwise.
  private static func messageId(of entry: E2eeDeliveredEntry) -> String? {
    if let id = entry.userInfo[E2eeKeys.messageId] as? String, !id.isEmpty { return id }
    guard !entry.identifier.isEmpty, UUID(uuidString: entry.identifier) == nil,
      entry.userInfo.keys.contains(where: { ($0 as? String)?.hasPrefix("sinch.push.") == true })
    else { return nil }
    return entry.identifier
  }

  /// Blocks this queue for the answer of the notification centre (it arrives on another one).
  private func listAll(_ centre: E2eeDeliveredNotificationCentre) -> [E2eeDeliveredEntry] {
    let semaphore = DispatchSemaphore(value: 0)
    let answer = E2eeLockedState<[E2eeDeliveredEntry]>([])
    centre.allDelivered { entries in
      answer.withLock { $0 = entries }
      semaphore.signal()
    }
    semaphore.wait()
    return answer.withLock { $0 }
  }

  /// Fetches the hints `jobs` carry, at most ``fetchConcurrency`` at a time, and answers by the index of the job. The fetch
  /// executor decides how many really run together.
  private func fetchHints(_ jobs: [(Int, [String: String])], generation: String) -> [Int: E2eeHintResult] {
    let results = E2eeLockedState<[Int: E2eeHintResult]>([:])
    let slots = DispatchSemaphore(value: Self.fetchConcurrency)
    let group = DispatchGroup()
    for job in jobs {
      slots.wait()
      group.enter()
      app.fetchHint(payload: job.1, generation: generation) { result in
        results.withLock { $0[job.0] = result }
        slots.signal()
        group.leave()
      }
    }
    group.wait()
    return results.withLock { $0 }
  }

  /// The entries the sweep opens: not addressed to another subscriber, sealed to a key the device holds (an inline envelope
  /// names it in `sinch.push.kid`; a hint does not), and not failed for good (R6, R7).
  private func eligibleCandidates(_ candidates: [Candidate], subscriber: String?) -> [Candidate] {
    let held = app.heldKeyIds()
    let terminal = app.terminalFailures(among: candidates.map(\.messageId))
    return candidates.filter { candidate in
      let info = candidate.notification.userInfo
      if let subscriber, let target = info[E2eeKeys.subscriberId] as? String, target != subscriber { return false }
      if let kid = info[E2eeKeys.kid] as? String, !held.contains(kid) { return false }
      return !terminal.contains(candidate.messageId)
    }
  }
}
