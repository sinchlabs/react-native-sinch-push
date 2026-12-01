//  SinchPushLaunchTaps.swift — the handoff of a tapped sealed push to JS (H19, R1).
//
//  In the mode without a notification service extension a tap on a sealed fallback is the only moment its content can
//  reach JS (the app was not woken for an alert push). The system delivers a cold-start tap before JS runs, and a tap
//  while the module has no listener has nobody to receive it, so the message waits here. Same shape as
//  `SinchPushLaunchOtpHint` (S7): under one lock a message is either emitted to JS's ready `SinchPush:onPushReceived`
//  listener or kept for it, so none falls between an emit attempt and the ready signal.
//
//  The listener that was given at `markReady` is remembered (the sink), so a caller that has no module of its own (the early
//  notification delegate, the fetch of a tapped hint that ends later) hands a message over with `emit: nil` and still
//  reaches JS once it is ready. `jsGone` forgets it.

import Foundation

@objc(SinchPushLaunchTaps)
public final class SinchPushLaunchTaps: NSObject {
  @objc public static let shared = SinchPushLaunchTaps()

  /// Messages kept while JS is not ready, oldest dropped first. A user taps a handful of notifications before JS runs.
  static let capacity = 20

  private let lock = NSLock()
  private var pending: [(message: NSDictionary, generation: String?)] = []
  /// The ready listener's emit; `nil` while JS is not ready.
  private var sink: ((NSDictionary) -> Void)?
  /// Bumped by `jsGone`: a ready signal queued before it (`markReadyAfterMainQueueSetup`) is stale and must not set ready.
  private var generation = 0

  /// A tapped message: `emit` runs (under the lock) when JS's push listener is ready, else the message is kept for
  /// `markReady`. `emit == nil` (the early delegate, which has no module) uses the listener given to `markReady` when JS
  /// is ready, else keeps the message too.
  @objc public func handOff(_ message: NSDictionary, emit: (() -> Void)?) {
    handOff(message, generation: nil, emit: emit)
  }

  func handOff(_ message: NSDictionary, generation: String?, emit: (() -> Void)?) {
    lock.lock()
    defer { lock.unlock() }
    if let sink {
      if let emit { emit() } else { sink(message) }
      return
    }
    pending.append((message, generation))
    if pending.count > Self.capacity { pending.removeFirst(pending.count - Self.capacity) }
  }

  /// JS's push listener is ready: the kept messages go to `emitPending`, oldest first and under the lock (a tap that
  /// arrives meanwhile queues behind them), then taps are emitted straight away; `emitPending` stays the sink of a hand-off
  /// that has no emit of its own.
  @objc public func markReady(emitPending: @escaping (NSDictionary) -> Void) {
    lock.lock()
    defer { lock.unlock() }
    becomeReady(emitPending) { message, _ in emitPending(message) }
  }

  /// The ready signal as the module takes it: completed on the main queue, so after the module's main-queue setup queued in
  /// its `init` (which installs it as the notification delegate). Until then a tap is still kept, never emitted to nobody.
  /// A `jsGone` in between (the listener was added and removed before the main queue ran) cancels it.
  @objc public func markReadyAfterMainQueueSetup(emitPending: @escaping (NSDictionary) -> Void) {
    markReadyAfterMainQueueSetup(emitPending: emitPending, serialize: { $0() }) { message, _ in
      emitPending(message)
    }
  }

  func markReadyAfterMainQueueSetup(
    emitPending: @escaping (NSDictionary) -> Void,
    serialize: @escaping (() -> Void) -> Void,
    publish: @escaping (NSDictionary, String?) -> Void
  ) {
    lock.lock()
    let asked = generation
    lock.unlock()
    DispatchQueue.main.async {
      serialize {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.generation == asked else { return }
        self.becomeReady(emitPending, publish: publish)
      }
    }
  }

  /// The JS that was ready is gone (its last listener was removed, or the bridge is invalidated).
  @objc public func jsGone() {
    lock.lock()
    defer { lock.unlock() }
    sink = nil
    generation += 1
  }

  /// Another user, a withdraw or a logout: the kept taps carry the previous user's decrypted content. Readiness is kept.
  @objc public func clear() {
    lock.lock()
    defer { lock.unlock() }
    pending.removeAll()
  }

  /// Under the lock.
  private func becomeReady(
    _ emitPending: @escaping (NSDictionary) -> Void, publish: (NSDictionary, String?) -> Void
  ) {
    sink = emitPending
    let kept = pending
    pending.removeAll()
    for item in kept { publish(item.message, item.generation) }
  }
}

/// What a tapped hint's fetch produced (H19, R1): the content goes to JS as an `update` that carries `tapped: true`, or, for
/// an OTP, to the OTP hint path (S7), whichever of them is ready, else it is kept for the first one. The fetch ends after
/// the tap, possibly before JS has a listener (a cold start) or after the module lost it, and a plain notification post
/// would be dropped there.
public enum SinchPushTappedContent {
  /// - Parameters:
  ///   - message: the JS message (`data`, `source`, `update`, title, body, identity).
  ///   - data: the opened content's metadata, which tells an OTP.
  ///   - emitOtpHint: the module's OTP hint emit for `{kind, message_id}` user info (the facade's `emitOtpHint`).
  public static func deliver(
    message: [String: Any], data: [String: String],
    taps: SinchPushLaunchTaps = .shared, otpHints: SinchPushLaunchOtpHint = .shared, generation: String? = nil,
    emitOtpHint: @escaping (NSDictionary) -> Void
  ) {
    if SinchPushOtpPolicy.isOtp(data) {
      // K4: an OTP takes the OTP path only, with the message id of a verified one, never the code or the generic event.
      guard SinchPushOtpPolicy.isVerifiedOtp(data), let messageId = SinchPushOtpPolicy.messageId(of: data) else { return }
      otpHints.handOff(messageId, generation: generation) {
        emitOtpHint(["sinch.push.kind": "otp", "sinch.push.message_id": messageId] as NSDictionary)
      }
      return
    }
    var tapped = message
    tapped["tapped"] = true
    taps.handOff(tapped as NSDictionary, generation: generation, emit: nil)
  }
}
