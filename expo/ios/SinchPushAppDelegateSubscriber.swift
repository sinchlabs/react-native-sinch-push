import ExpoModulesCore
import UIKit
import react_native_sinch_push

/// The AppDelegate forwards of the SDK for Expo apps, registered through
/// `expo-module.config.json`. Expo combines the completion handlers of all
/// subscribers, so each one here is called exactly once.
public class SinchPushAppDelegateSubscriber: ExpoAppDelegateSubscriber {
  public func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    SinchPush.didRegisterForRemoteNotifications(withDeviceToken: deviceToken)
  }

  public func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    SinchPush.didFailToRegisterForRemoteNotificationsWithError(error)
  }

  public func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) {
    // The SDK calls completionHandler.
    SinchPush.didReceiveRemoteNotification(userInfo, fetchCompletionHandler: completionHandler)
  }

  public func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    // false: not a session of the SDK, so this subscriber is done with it.
    if !SinchPush.handleEvents(forBackgroundURLSession: identifier, completionHandler: completionHandler) {
      completionHandler()
    }
  }
}
