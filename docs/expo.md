# Expo

Use the SDK in an Expo app with its config plugin. The plugin makes the native changes during `npx expo prebuild`, so you do not edit `ios/` or `android/` yourself, and you skip the [iOS setup](../README.md#ios-setup) and [Android setup](../README.md#android-setup) steps in the README.

- Local iOS and Android builds were tested with Expo SDK 58 (React Native 0.88) on a simulator and an emulator. EAS Build, delivery from the Sinch server, the running Notification Service Extension and other SDK versions have not been tested yet.
- Needs a [development build](https://docs.expo.dev/develop/development-builds/introduction/) or an EAS build. It does not work in Expo Go.

A complete app is in [`examples/SinchPushExpoExample`](https://github.com/sinchlabs/react-native-sinch-push/tree/main/examples/SinchPushExpoExample).

## Install

```sh
npx expo install @sinch/react-native-sinch-push react-native-keychain
npx expo install expo-dev-client
```

`expo-dev-client` is for [development builds](https://docs.expo.dev/develop/development-builds/introduction/).

## Configure

Add the plugin to `app.json` (or `app.config.ts`). `npx expo install` may already have added it to a static `app.json`: replace that entry, do not add a second one. The second is silently ignored.

```json
{
  "expo": {
    "ios": { "bundleIdentifier": "com.example.app" },
    "android": {
      "package": "com.example.app",
      "googleServicesFile": "./google-services.json"
    },
    "plugins": [
      [
        "@sinch/react-native-sinch-push",
        {
          "ios": { "appGroup": "group.com.example.app" },
          "android": {
            "firebaseMessaging": "required",
            "defaultNotificationChannel": true,
            "relay": false
          }
        }
      ]
    ]
  }
}
```

All options are optional. `"plugins": ["@sinch/react-native-sinch-push"]` is enough if you need none of them.

| Option | Default | Description |
| --- | --- | --- |
| `ios.appGroup` | none | App Group for the Notification Service Extension, starting with `group.`. Needs `ios.bundleIdentifier`. Without it no extension is made. |
| `android.firebaseMessaging` | `required` | The Gradle property `SinchPush_firebaseMessaging`: `required`, `optional` or `none`. Outside Expo the default is `optional`. See [FCM integration mode](../README.md#2-fcm-integration-mode). |
| `android.defaultNotificationChannel` | `true` | Set `false` if your app declares its own default FCM channel. |
| `android.relay` | `false` | Build the [relay](../README.md#advanced-the-relay-persistent-websocket) into the Android app. It adds a foreground service, which Google Play requires you to declare. You still turn the relay on from JS. |

### What the plugin does

On iOS it always:

- adds the `aps-environment` entitlement (`development` if it is not set; distribution signing makes it `production`),
- adds `remote-notification` to `UIBackgroundModes`.

Plugins that change the same entitlement matter here. Config plugin mods run last-added first. So if `expo-notifications` with `mode: "production"` is listed before this plugin, the entitlement ends up `development`. List `expo-notifications` after this plugin, or set `aps-environment` in `ios.entitlements` explicitly.

The AppDelegate callbacks do not come from the plugin. The package autolinks them into any app that uses Expo Modules, with or without the plugin. **Do not add the manual forwards from the README.** If you added them before, remove the SinchPush calls and keep the calls to `super`; otherwise each callback reaches the SDK twice.

With `ios.appGroup` it also:

- adds the App Group to the app,
- creates a Notification Service Extension target, `SinchNotificationService` (bundle id `<bundleIdentifier>.SinchNotificationService`), and its Podfile target,
- adds the extension to `extra.eas.build.experimental.ios.appExtensions`, so EAS Build can create its credentials.

iOS runs only one Notification Service Extension per push. If your app already has one, do not set `ios.appGroup` in the plugin; [integrate the SDK into your extension manually](../README.md#notification-service-extension-optional-recommended). That needs your own config plugin or a committed `ios/` folder, because prebuild generates the native project.

## Use it

With `ios.appGroup` in the plugin, pass the same string to `initialize`.

```ts
import { Platform } from 'react-native';
import SinchPush from '@sinch/react-native-sinch-push';

// At app start, outside any screen or login gate. No top-level await: Metro/Hermes cannot bundle it.
const ready = SinchPush.initialize({
  projectID: 'YOUR_PROJECT_ID',
  clientID: 'YOUR_CLIENT_ID',
  configID: Platform.OS === 'ios' ? 'YOUR_IOS_CONFIG_ID' : 'YOUR_ANDROID_CONFIG_ID',
  env: 'eu1',
  ios: { appGroup: 'group.com.example.app' }, // only if the plugin has ios.appGroup
});

const pushSub = SinchPush.onPushReceiveHandler((m) => console.log(m.title, m.body));

// After login. signedUserID comes from YOUR backend.
async function login(userID: string, signedUserID: string) {
  await ready;
  await SinchPush.setIdentity({ userID, signedUserID });
}
```

The rest of the API is the same as in the [README](../README.md#quick-start). Never put the client secret in the app; see [Identity signing](../README.md#identity-signing).

**Permission prompts.** `initialize` asks for the iOS notification permission. Set `autoRegisterForToken: false` to ask later with `registerForToken()`. On Android 13+ the SDK also asks when its native module loads (or, if no activity is attached yet, on the first resume), which this setting does not delay (not with `firebaseMessaging: "none"`).

The extension runs only for pushes with `mutable-content: 1`. The released Sinch Push backend does not set it yet, so for now the extension is never invoked; see [Backend requirements](../README.md#backend-requirements).

### End-to-end encrypted push

To use [E2EE](e2ee.md) with the extension, you need all of these:

- `ios.appGroup` in the plugin and in `initialize`,
- `ios: { e2eeExtension: true }` in `initialize`,
- iOS 17 or later,
- E2EE enabled on the server for your Sinch Push app.

Without an App Group, use `ios: { e2eeWithoutExtension: true }` instead. It also needs iOS 17+ and server enablement.

## Credentials

Create the project, client and push configs as in [Dashboard setup](../README.md#dashboard-setup). The bundle id and package name must match your app config.

**Apple**

- A paid Apple Developer account and a real device.
- The app's App ID with **Push Notifications**.
- An APNs key (`.p8`), uploaded to the Sinch dashboard.
- Sandbox and production APNs need separate dashboard configs, each with its own `configID`. Pass the one that matches how the build is signed:

  | Build | APNs environment |
  | --- | --- |
  | `npx expo run:ios`, or Xcode with development signing | sandbox |
  | TestFlight, App Store, ad hoc and EAS internal distribution (including a `development` profile with internal distribution) | production |
- For a local build, set `ios.appleTeamId` in your app config, so the app and the extension are signed by your team.
- With `ios.appGroup`: an App Group, enabled on both App IDs (the app and `<bundleIdentifier>.SinchNotificationService`).

With EAS Build, run `eas build` and let EAS manage the credentials. It reads the `appExtensions` entry and sets up the extension too. Check in the Apple Developer portal that both App IDs have your App Group.

**Firebase**

- Add an Android app to your Firebase project with your `android.package`.
- Download `google-services.json` and point `android.googleServicesFile` at it. Expo applies the Google Services plugin; there is nothing else to edit.
- Upload the Firebase service-account JSON to the Sinch dashboard. Never add that file to the app.

If `google-services.json` is git-ignored, EAS does not upload it. Store it as an [EAS file environment variable](https://docs.expo.dev/eas/environment-variables/) and read its path in `app.config.ts`:

```ts
googleServicesFile: process.env.GOOGLE_SERVICES_JSON ?? './google-services.json',
```

## Build

Locally:

```sh
npx expo run:ios --device
npx expo run:android --device
```

Or with EAS, a development build:

```sh
eas build --profile development
```

The `development` profile comes from `eas.json`; `eas build:configure` creates it. For a release:

```sh
eas build --platform all
```

After changing plugin options, run `npx expo prebuild` again and rebuild. Use `npx expo prebuild --clean` when you remove an option, because a plain prebuild does not undo earlier changes. `--clean` deletes `ios/` and `android/`, including manual edits.

## Send a test push

1. Start the app and accept the notification prompt.
2. Check that `getDeviceToken()` returns a token.
3. Call `setIdentity` with your user id.
4. Send a message to that user id, for example with [`send-test-push.mjs`](https://github.com/sinchlabs/react-native-sinch-push/blob/main/examples/SinchPushExample/scripts/send-test-push.mjs). Its [instructions](https://github.com/sinchlabs/react-native-sinch-push/blob/main/examples/SinchPushExample/README.md#send-a-test-push) list the Conversation API credentials it needs. The examples are on GitHub, not in the npm package.

## expo-notifications

The combination has not been tested on either platform.

### iOS

From the code: the SDK passes the foreground presentation decision to the previous notification delegate. With `expo-notifications` installed, call its `setNotificationHandler` to show alerts; without it, foreground alerts may not show.

### Android

This follows from Android's rules and the two libraries' manifests.

Android delivers FCM messages to one service only. This SDK's service has a higher priority (0) than the one in `expo-notifications` (-1). So with both installed, you choose who receives FCM.

**The SDK receives (default).** Delivery reports, E2EE and `onPushReceiveHandler` work. The `expo-notifications` push receive listeners and push token listener stop firing on Android.

If you set the `defaultChannel` option of the `expo-notifications` plugin, also set `"defaultNotificationChannel": false` here.

**expo-notifications receives.** Set `"android": { "firebaseMessaging": "none" }`. The SDK then gets no token and no messages by itself:

- Pass the FCM token to the SDK with `setDeviceToken` on every app start, **before** `setIdentity` or `removeIdentity`. The SDK keeps this token in memory only.
- `setDeviceToken` does not subscribe the token, so call `setIdentity` again when the token changes.
- Handle pushes with the `expo-notifications` listeners. `onPushReceiveHandler` does not fire.
- There are no `DELIVERED` reports and no E2EE.

```ts
import * as Notifications from 'expo-notifications';
import { Platform } from 'react-native';
import SinchPush, { type SignedIdentity } from '@sinch/react-native-sinch-push';

// `ready` is the promise returned by initialize.
async function login(ready: Promise<void>, identity: SignedIdentity) {
  await ready;
  if (Platform.OS === 'android') {
    const { data } = await Notifications.getDevicePushTokenAsync();
    SinchPush.setDeviceToken(data);
  }
  await SinchPush.setIdentity(identity);
}
```

Call `setDeviceToken` on Android only. On iOS the SDK captures the APNs token itself.

## Troubleshooting

| Symptom | Likely cause and fix |
| --- | --- |
| `The package … doesn't seem to be linked` | You are in Expo Go, or the native app is older than the install. Make a new development build. |
| A plugin change has no effect | Run `npx expo prebuild --clean` and rebuild. |
| EAS or Xcode cannot sign `SinchNotificationService` | No team is set for a local build, or the extension's App ID or profile is missing the App Group. Check `ios.appleTeamId` and both App IDs, or `eas credentials`. |
| The extension never runs | The push has no `mutable-content: 1`; see [Backend requirements](../README.md#backend-requirements). Or `ios.appGroup` is not set in the plugin. |
| The extension runs but reports nothing | The App Group in the plugin and in `initialize` differ, or `setIdentity` has not succeeded yet. |
| No Android token | `android.googleServicesFile` is missing or is for another package, or `firebaseMessaging` is `none` or `optional` without Firebase in the app. |
| Manifest merge error on `default_notification_channel_id` | Your app or another library declares a default channel. Set `"defaultNotificationChannel": false`. |

More in the [README troubleshooting](../README.md#troubleshooting).
