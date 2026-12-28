# End-to-end encrypted push notifications

Sinch Push can deliver sealed notification content to installations that register an encryption key. The SDK opens the content natively and passes the title, body and application metadata to the app through the usual notification and message handlers. Private keys and sealed payload fields stay in native code.

Enable E2EE for your Sinch Push app on a server that supports it before testing sealed delivery. Enablement is per app. The server needs `GetSealedMessage` support to deliver content via a fetch hint. A hint that cannot be opened leaves the generic fallback visible. Existing OTP flows use their own hint and request APIs.

## iOS

E2EE uses CryptoKit HPKE on iOS 17 and later. Both iOS options default to `false`. Each installation registers its key on a successful subscription with an authenticated identity and a current device token.

Expo apps: set `ios.appGroup` in the [config plugin](expo.md) and skip the manual extension setup and AppDelegate forwards described below. You still set the `initialize` options.

### With a Notification Service Extension

Use this mode to show decrypted notification text in the banner, on the lock screen and in Notification Centre, subject to the user's notification preview settings.

1. Follow the [Notification Service Extension setup](../README.md#notification-service-extension-optional-recommended) to install the extension pod and configure the same App Group in the app and extension targets.
2. Set `ios: { appGroup: 'group.com.example.app', e2eeExtension: true }` in `initialize`.
3. Use the content-handler overload in the extension and retain its `Session` until the handler runs. The SDK invokes the handler and supplies fallback content if the extension runs out of time.

```swift
import SinchPushNotificationExtension
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private var session: SinchPushNotificationExtension.Session?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        session = SinchPushNotificationExtension.didReceive(
            request,
            appGroup: "group.com.example.app",
            contentHandler: { content in contentHandler(content) }
        )
    }

    override func serviceExtensionTimeWillExpire() {
        session?.timeWillExpire()
    }
}
```

APNs alert pushes need `mutable-content: 1` to invoke the extension. Keep the AppDelegate forwards from the setup guide for background delivery and tapped messages. [iOS setup](../README.md#ios-setup)

### Without a Notification Service Extension

Set `ios: { e2eeWithoutExtension: true }` in `initialize`. The app stores the key in its own container. The banner initially displays the generic fallback. A notification tap, a background wake delivered by iOS or bringing the app to the foreground lets the SDK open the notification. It can then replace the fallback still in Notification Centre. Taps reach `onPushReceiveHandler` with `tapped: true`, including on a cold launch once the app attaches a listener.

With both flags and an App Group set, the extension mode takes precedence. Remove both flags to withdraw the registered key on the next successful subscription.

## Android

Android registers a key automatically on API 23 or later when Firebase Messaging is installed and the SDK's own `SinchPushFirebaseMessagingService` handles push delivery. If a custom service ties or outranks it, that installation skips key registration because decryption requires the SDK service in the background. The Sinch Push app still needs server-side E2EE enablement. Android E2EE works with the relay off. [Android setup](../README.md#android-setup)

The SDK uses Tink Android 1.18.0 by default. If your app overrides Tink, use a compatible version of at least 1.11.0 and verify decryption on your minimum supported API level. Newer Tink versions may lack HPKE primitive support on API 23.

## Handling content updates

When a fetch completes after the fallback was delivered, the SDK can emit the same message ID with `update: true`. Replace the existing message for that ID in your UI. The SDK handles any visible notification replacement natively where the platform supports it.

Signing out clears the keys and the mirrored credential on the device. If the server-side unsubscribe fails, the SDK queues a retry and reports `SinchUnsubscribeError`. [Signing out](../README.md#signing-out)
