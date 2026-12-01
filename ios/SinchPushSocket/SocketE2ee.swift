//  SocketE2ee.swift — what the socket client needs from E2EE, as a seam (R2).
//
//  The decrypt cores live in `ios/NotificationExtension/Core/E2ee`, which this module cannot see under
//  SwiftPM (internal access across targets); in the pod everything is one module. So the client talks to
//  this protocol with plain types, `SinchPushReports/SocketE2eeAdapter.swift` implements it over
//  `E2eeApp` (ported from the native SDK's `E2eeRuntime`), and the tests implement it with a fake.
//
//  The operations are the ones the native relay client calls on its runtime (`openRelay`, `fetchRelayHint`,
//  `forStorage`, `reading`), in the shapes of `SocketMessageEvent`'s own fields.

import Foundation

/// The fields a relay frame has of its own, as an opened or stripped copy of it. A `nil` content field keeps the
/// frame's own (the fallback text stays, K34). `metadata` never holds `sinch.push.enc`, `fetch`, `kid` or `dec` (S8).
struct SocketE2eeCopy: Equatable {
  var metadata: [String: String]
  var title: String?
  var body: String?
  var imageUrl: String?
}

/// What the relay client does with a pooled message that may be sealed (CONTRACT 3.3).
enum SocketE2eeOpen: Equatable {
  /// Not sealed: the event goes on as it is (minus a wire `kid` / `dec`, N3).
  case plain
  /// An inline envelope opened. `duplicate`: the `enc` was in the shared set, so only the local post is skipped (F8).
  case opened(copy: SocketE2eeCopy, duplicate: Bool)
  /// The open failed: `copy` is the stripped fallback. `code` is the wire code (`e2ee:<code>` in a report).
  case failed(copy: SocketE2eeCopy, code: String)
  /// A hint: `copy` is the stripped fallback, posted at once; the fetch of `token` follows (R3-2). The token is a
  /// bearer secret: never logged.
  case hint(copy: SocketE2eeCopy, token: String)
}

/// The result of the fetch of a relay hint.
enum SocketE2eeFetchResult: Equatable {
  case opened(copy: SocketE2eeCopy, duplicate: Bool)
  case failed(code: String)
  /// The identity changed while the fetch ran (R2): nothing was written and the result is to be dropped.
  case cancelled
}

protocol SocketE2ee: AnyObject {
  /// S7: only the presence of `sinch.push.enc` or `sinch.push.fetch` makes a push sealed.
  func isSealed(_ metadata: [String: String]) -> Bool

  /// Opens an inline envelope, or recognises a hint (the client starts its fetch).
  func openRelay(messageId: String, metadata: [String: String], generation: String?) -> SocketE2eeOpen

  /// Fetches a hint off the client scheduler. A success keeps the envelope for reopening at launch.
  func fetchRelayHint(
    messageId: String, metadata: [String: String], generation: String?,
    completion: @escaping (SocketE2eeFetchResult) -> Void
  )

  /// A hint's token leaves the frame for a protected file, outside the pending list.
  func forStorage(messageId: String, metadata: [String: String], generation: String?) -> [String: String]

  /// An opened or stripped copy of each sealed entry, and `nil` for an ordinary entry.
  func reading(_ items: [(id: String, metadata: [String: String])]) -> [SocketE2eeCopy?]

  /// Bumped on every wipe of the keys (another user, withdraw, logout). A late result captures it at
  /// start and is dropped silently when it moved (S6).
  var identityEpoch: Int { get }
  var deliveryGeneration: String? { get }
  func commitDelivery(generation: String?, _ publish: () -> Void)

  /// Pending entries left the store: only their fetched envelopes and tokens stay.
  func retainFetched(only ids: Set<String>)

  /// K1: the Notification Service Extension showed this message (channel `apns` of the shared seen set).
  func apnsMarked(messageId: String) -> Bool
}

extension SocketE2ee {
  var deliveryGeneration: String? { nil }
  func commitDelivery(generation: String?, _ publish: () -> Void) { publish() }
}
