# Sinch Push example (Expo)

A one-screen Expo SDK 58 app: initialize, show the status and device token, show the last push, set and remove an identity. It has no `ios/` or `android/` folders; `npx expo prebuild` generates them with the SDK's config plugin. See the [Expo guide](../../docs/expo.md).

It needs a development build. It does not work in Expo Go.

## Prerequisites

- Node.js, plus Xcode and CocoaPods (iOS) or Android Studio and a JDK (Android).
- A Sinch Push project with a client and a push config per platform; see [Dashboard setup](../../README.md#dashboard-setup).
- iOS: a paid Apple Developer account, a real device and an App Group.
- Android: a Firebase project with an Android app whose package name is your `APP_BUNDLE_ID`.
- A backend endpoint that signs user ids with your client secret; see [Identity signing](../../README.md#identity-signing):

  ```text
  POST <SINCH_SIGNED_USER_ID_URL>
  {"userId": "<user id>"}
  -> 200 {"signedUserId": "<hex HMAC-SHA512(userId, secret)>"}
  ```

## Setup

1. Install. The app uses the library from the repo root (`file:../..`), so install there first:

   ```sh
   npm install                              # in the repo root
   cd examples/SinchPushExpoExample
   npm install
   ```

2. Copy `.env.example` to `.env` and fill it in. Change `APP_BUNDLE_ID` and `APP_GROUP` to ids your team owns; the defaults are placeholders. `app.config.ts` passes the one `APP_GROUP` value to both the config plugin and `SinchPush.initialize`.

3. For Android, put your `google-services.json` in this folder. It is git-ignored.

4. Build and run on a device:

   ```sh
   npx expo run:ios --device
   npx expo run:android --device
   ```

   After changing `.env` or plugin options, run `npx expo prebuild --clean` and build again.

## EAS Build

This in-repo example is set up for local builds only. EAS Build of it has not been tested, because the library comes from the repo root. In your own app, install the package from npm and follow the [Expo guide](../../docs/expo.md#credentials).

## Send a test push

Accept the notification prompt, check that the app shows a device token, and set an identity. Then send with the script of the [bare example](../SinchPushExample/README.md#send-a-test-push), using the same user id. The script reads its own `.env` in `examples/SinchPushExample`, not this app's:

```sh
cd ../SinchPushExample
cp .env.example .env      # Conversation API credentials
npm run send-test-push -- <userId> "Hello"
```

The Conversation API app needs the Sinch Push channel enabled.

The Notification Service Extension runs only for pushes with `mutable-content: 1`; see [Backend requirements](../../README.md#backend-requirements).
