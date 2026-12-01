//  SinchPushNotificationExtension.swift — the Notification Service Extension entry point.
//
//  Compiled into the `SinchPushNotificationExtension` pod only (the library pod
//  takes ``Core/`` and leaves this file out). No React, and only
//  extension-safe APIs: Foundation and UserNotifications.

import Foundation
import UserNotifications

@objc public final class SinchPushNotificationExtension: NSObject {
  /// The background session this extension process's uploads run in
  /// (`com.sinch.push.reports.nse.<uuid>`, one per process: a session identifier belongs to one
  /// process). The system hands its results to the containing app
  /// (`handleEventsForBackgroundURLSession`), and the app finds the session again from the App
  /// Group even when it was force-quit.
  @objc public static let sessionIdentifier = ReportUploader.makeExtensionIdentifier()

  /// Call from `UNNotificationServiceExtension.didReceive(_:withContentHandler:)`.
  ///
  /// Queues the push's DELIVERED report and hands it to a background URLSession
  /// (`com.sinch.push.reports.nse.<uuid>`, shared container `appGroup`), then returns at
  /// once: the upload is the system's, so it outlives the extension. Returns `false`
  /// for a push that is not from Sinch, and when no upload could be started (no
  /// credential mirrored by the app yet, or the App Group is unreachable) - the app
  /// then sends the report itself when it next runs.
  ///
  /// It never alters the notification; call the content handler as you would anyway.
  @discardableResult
  @objc public static func didReceive(_ request: UNNotificationRequest, appGroup: String) -> Bool {
    let directory = ReportDirectory.shared(appGroup: appGroup)
    return ExtensionReportHandler.handle(
      userInfo: request.content.userInfo,
      directory: directory,
      uploader: directory.map {
        ReportUploader.shared(identifier: sessionIdentifier, appGroup: appGroup, directory: $0)
      })
  }

  /// How long the extension may work on one push before it hands back the fallback (the system allows ~30 s).
  static let hardStopSeconds: TimeInterval = 20

  /// E2EE: call from `UNNotificationServiceExtension.didReceive(_:withContentHandler:)` **instead of**
  /// `didReceive(_:appGroup:)` (this does that first). Keep the returned `Session` and call
  /// `session.timeWillExpire()` from `serviceExtensionTimeWillExpire`.
  ///
  ///  1. The DELIVERED report is queued and handed to the background upload first, on the visible
  ///     payload (`owner=sinch` and the ids are there), before anything is decrypted (M8).
  ///  2. A push without a Sinch envelope is delivered with its visible content and without the OTP code.
  ///  3. A sealed Sinch push is opened here. Fetch hints use the mirrored HTTPS endpoint. Successful
  ///     opens carry the current delivery generation and present the decrypted title and body, except
  ///     for OTP, which keeps the generic visible content.
  ///  4. A failure keeps the visible fallback. The extension records failures for the active generation
  ///     in the App Group for the app to report on its next run (type 700).
  ///
  /// Exactly one of the decrypt, the fetch, the 20 s hard stop and `timeWillExpire()` calls `contentHandler`,
  /// once, and only that one writes anything (the `enc` set, the shown-message mark, the failure file).
  /// Nothing is static: everything a request needs lives in its `Session`.
  @discardableResult
  @objc public static func didReceive(
    _ request: UNNotificationRequest, appGroup: String,
    contentHandler: @escaping @Sendable (UNNotificationContent) -> Void
  ) -> Session {
    didReceive(request, appGroup: appGroup)
    var environment = E2eeExtensionEnvironment.live
    environment.hardStop = hardStopSeconds
    let session = Session(
      core: E2eeExtensionSession(
        original: request.content, container: ReportContainer.shared(appGroup: appGroup), environment: environment,
        contentHandler: contentHandler))
    session.core.start()
    return session
  }

  /// One request's worth of E2EE work (R3-16). The host keeps it until the content handler has run. The work is
  /// `E2eeExtensionSession` (ported from the native SDK); this is its `@objc` face.
  @objc(SinchPushNotificationExtensionSession)
  public final class Session: NSObject, @unchecked Sendable {
    fileprivate let core: E2eeExtensionSession

    fileprivate init(core: E2eeExtensionSession) {
      self.core = core
    }

    /// Delivers the visible fallback and cancels the fetch in flight.
    @objc public func timeWillExpire() { core.timeWillExpire() }
  }
}
